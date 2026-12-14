# Triptych Native iOS App — Implementation Plan

## Goals & Non-Negotiables

1. **100% Offline-First:** Every trip, reservation, shared trip, destination photo, inbox item, and alert is cached on-device in a background-actor SQLite (WAL) database owned exclusively by the main app. Edits (add/edit/delete reservations, rename/merge/delete trips, accept/decline invites, dismiss notifications, and queued plans/uploads from the app or Share Extension) apply optimistically to local SQLite immediately and sync automatically when online without silent data loss.
2. **~Instant Startup & Zero Main-Thread Blocking:** Cold launch renders cached data in milliseconds. SQLite I/O, JSON coding, `TimelineEngine` grouping, and image decoding/downsampling all run off `@MainActor`, enforced with runtime `dispatchPrecondition` guards and measured by `OSSignposter` instrumentation, rolling in-app timing metrics, and `XCTest` performance benchmarks.
3. **Website Feature Parity + Native iOS Polish (iOS 26.0+):** SwiftUI with iOS 26 Liquid Glass chrome styled with Triptych's warm-neutral/coral design system (`docs/design-system.md`), including Trips List, rich day-by-day Timeline (connecting journeys, layover/airport-change warnings, hotel check-in/check-out pairs), Trip/Reservation editors, Add Plans + Inbox + Alerts, Trip Sharing, Ask Gemma (online), Account settings (Passkeys & Sending Addresses), and an iOS Share Extension.
4. **Smart Ongoing-Trip Resume:** Record `last_viewed_trip_id` whenever a trip detail view is open, and clear it when the user navigates back to the Trips list (or deletes/merges the trip away). On app restart, if `last_viewed_trip_id` is set **and** that trip is still ongoing (`start_date <= today <= end_date`), automatically reopen that trip and scroll immediately to the current day (or next upcoming day in that trip if today has no entries).

## Apple Identifiers & Entitlements

| Setting | Value |
| --- | --- |
| Apple Development Team ID | `7B2GP77Y4A` |
| Main App Bundle ID | `com.davidsansome.triptych` |
| Share Extension Bundle ID | `com.davidsansome.triptych.share` |
| App Group (staged uploads & caches) | `group.com.davidsansome.triptych` |
| Keychain Access Group | `7B2GP77Y4A.com.davidsansome.triptych` |
| AASA WebCredentials App ID | `7B2GP77Y4A.com.davidsansome.triptych` |
| Associated Domains (Release) | `webcredentials:purplehatstands.com` |
| Associated Domains (Debug) | `webcredentials:purplehatstands.com?mode=developer` |
| Minimum Deployment Target | iOS 26.0 |

> **Critical AASA Deployment Requirement (`WEBAUTHN_RP_ID=purplehatstands.com`):**
> Production sets `WEBAUTHN_RP_ID=purplehatstands.com` (`deploy/README.md`), **not** `triptych.purplehatstands.com`. iOS only authorizes `ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: "purplehatstands.com")` if:
> 1. The app's Associated Domains entitlement includes `webcredentials:purplehatstands.com` (and `?mode=developer` in Debug builds for local testing bypassing Apple's CDN).
> 2. `https://purplehatstands.com/.well-known/apple-app-site-association` serves `{"webcredentials": {"apps": ["7B2GP77Y4A.com.davidsansome.triptych"]}}` with `Content-Type: application/json`.
>
> Because the Triptych FastAPI container serves `triptych.purplehatstands.com` and **not** the apex `purplehatstands.com` (which currently handles mail only), we include **`cloudflare/aasa-worker/`** as a required deliverable: a minimal Cloudflare Worker routed on `purplehatstands.com/.well-known/apple-app-site-association` (with setup instructions in `deploy/README.md` including the proxied apex DNS record and post-deploy verification via `curl https://purplehatstands.com/.well-known/apple-app-site-association` and Apple's CDN `https://app-site-association.cdn-apple.com/a/v1/purplehatstands.com`). We also serve `GET /.well-known/apple-app-site-association` from FastAPI (when `APPLE_APP_IDS` is set) for self-hosted deployments where `WEBAUTHN_RP_ID` equals the UI host.

---

## Architecture Overview

```mermaid
flowchart LR
  subgraph AppGroup["App Group: group.com.davidsansome.triptych"]
    Staged["PendingUploads/ (atomic manifest + files)"]
    PhotoDisk["Caches/Photos/"]
  end

  subgraph SE["TriptychShareExtension"]
    ShareUI["Share Sheet"]
    BGUpload["Background URLSession (sharedContainerIdentifier)"]
    ShareUI --> Staged
    ShareUI --> BGUpload
  end

  subgraph App["TriptychApp (iOS 26, Single SQLite Owner)"]
    UI["SwiftUI Views (@MainActor)"]
    Store["SQLiteStore actor (libsqlite3 WAL, app sandbox)"]
    Photos["ImagePipeline (Disk + NSCache + BG Decode)"]
    Engine["TimelineEngine (Swift port of journeys.py)"]
    Sync["SyncEngine (NWPathMonitor + Mutation Queue)"]
    Auth["PasskeyAuthService (ASAuthorization + Keychain)"]
    Perf["PerfMonitor (OSSignposter + Hitch + MetricKit)"]

    UI --> Store
    UI --> Photos
    UI --> Engine
    UI --> Sync
    UI --> Perf
    Sync --> Store
    Sync --> Staged
    Sync --> Auth
    Photos --> PhotoDisk
  end

  subgraph Backend["Triptych FastAPI Backend"]
    AASA["/.well-known/apple-app-site-association (self-host)"]
    API["/api/v1/* (Bearer + JSON + ETag + SSE)"]
    Web["Existing HTML UI (unchanged)"]
    DB[(Postgres 18)]
    Restate["Restate User / Ingest / Assistant"]

    API --> DB
    API --> Restate
  end

  Sync -->|HTTPS + Bearer + Idempotency-Key| API
  BGUpload -->|HTTPS + Bearer + upload_id| API
  Auth -->|Native Passkey (rpId from server)| API
  Photos -->|Immutable v= URL + Bearer| API
```

---

## Part 1: Backend Additions (Python / FastAPI)

Existing HTML routes, cookies, templates, and tests remain untouched. We add Bearer auth support, scoped native WebAuthn verification, AASA serving, and a clean `/api/v1/*` JSON API module.

### 1.1 Configuration (`src/triptych/config.py`)
- Add `apple_app_ids: tuple[str, ...]` populated from optional `APPLE_APP_IDS` env var (comma-separated `<TeamID>.<BundleID>`, e.g. `7B2GP77Y4A.com.davidsansome.triptych`).

### 1.2 AASA Serving (`src/triptych/web/api.py`, `cloudflare/aasa-worker/`)
- **Apex production worker (`cloudflare/aasa-worker/`):** Minimal Cloudflare Worker + `wrangler.jsonc` serving `{"webcredentials": {"apps": ["7B2GP77Y4A.com.davidsansome.triptych"]}}` at `https://purplehatstands.com/.well-known/apple-app-site-association` with `Content-Type: application/json` and `Cache-Control: public, max-age=3600`, plus `deploy/README.md` setup (proxied apex DNS record + `curl` checks against the apex and `app-site-association.cdn-apple.com/a/v1/purplehatstands.com`).
- **FastAPI fallback route (`GET /.well-known/apple-app-site-association`):** Serves `{"webcredentials": {"apps": list(settings.apple_app_ids)}}` when `APPLE_APP_IDS` is configured (or `404` when empty) for self-hosted deployments where `WEBAUTHN_RP_ID` matches the UI host.

### 1.3 Bearer Token Auth & Native Passkey Ceremonies (`src/triptych/web/deps.py`, `src/triptych/web/api.py`, `src/triptych/auth.py`)
- **Bearer token support & sliding renewal:**
  - Leave `deps.signed_in(request)` strictly cookie-only so existing HTML routes remain completely untouched.
  - Add a separate Bearer-only `api_signed_in(request)` reading `Authorization: Bearer <token>` against `web_session` (hashed SHA-256). When `expires_at` is within 15 days (half of `SESSION_TTL = 30 days`), slide `web_session.expires_at` forward to `now() + SESSION_TTL` (`UPDATE web_session SET expires_at = now() + %s WHERE token_hash = %s AND expires_at < now() + %s`), keeping active devices signed in without per-request writes.
  - Add API-specific auth & rate-limit dependencies (`ApiUser`, `ApiUserAllowWaitlisted`, `ApiCanView`, `ApiCanEdit`, `ApiOwns`, and **`api_per_user(rate, scope)`** depending on `ApiUser` — **never** reusing `deps.per_user` which depends on HTML `User` and emits `303 /login` before `ApiUser` runs!). All API dependencies return JSON `401 Unauthorized`, `403 Forbidden` (`{"error": "waitlisted"}`), `404 Not Found`, or `429 Too Many Requests` (with `Retry-After`).
  - Ensure `same_origin_writes` middleware continues allowing native requests without an `Origin` header while keeping CSRF protection for browsers.
- **Scoped native WebAuthn verification (`src/triptych/auth.py`):**
  - Add `extra_origins: tuple[str, ...] = ()` to `auth.finish_login(...)` and `auth.finish_registration(...)`. Browser routes pass nothing (keeping `allowed_origins` strictly unchanged); only `/api/v1/auth/*` passes `extra_origins=(f"https://{settings.webauthn_rp_id}",)`, because iOS `ASAuthorizationPlatformPublicKeyCredentialProvider` always sets `clientDataJSON.origin` to `https://<rp_id>`.
  - Add `expected_user_id: str | None = None` to `auth.finish_registration(...)`. Immediately after `unseal(state, "register")` and **before any DB write**, if `expected_user_id is not None`, reject unless `c.user_id == expected_user_id and c.signup_hash is None`.
- **Native Passkey endpoints (`src/triptych/web/api.py`):**
  - `POST /api/v1/auth/login/options` (`dependencies=[per_client(ratelimit.LOGIN, "login")]`) → `{"ceremony_state": "...", "options": { ...PublicKeyCredentialRequestOptions including rpId... }}`
  - `POST /api/v1/auth/login/verify` (`dependencies=[per_client(ratelimit.LOGIN, "login")]`, body: `{"ceremony_state": "...", "credential": { ... }}`) → verifies assertion with `extra_origins=(f"https://{settings.webauthn_rp_id}",)`, creates session, returns `{"token": "...", "expires_at": "...", "user": {"id": "...", "email": "...", "waitlisted": false}}`.
  - `POST /api/v1/auth/register/options` (`ApiUser`, `dependencies=[per_client(ratelimit.REGISTER, "register")]`) → `{"ceremony_state": "...", "options": { ...PublicKeyCredentialCreationOptions... }}`
  - `POST /api/v1/auth/register/verify` (`ApiUser`, `dependencies=[per_client(ratelimit.REGISTER, "register")]`, body: `{"ceremony_state": "...", "credential": { ... }, "name": "..."}`) → calls `auth.finish_registration(..., expected_user_id=me.id, extra_origins=(f"https://{settings.webauthn_rp_id}",))`, returns `201` with the created `Passkey`.
  - `POST /api/v1/auth/logout` (`ApiUserAllowWaitlisted`) → revokes Bearer session token.
  - `GET /api/v1/auth/me` (`ApiUserAllowWaitlisted`) → `{"id", "email", "waitlisted", "inbound_address", "eval_sharing_available"}`.
- **Exact iOS → Backend WebAuthn JSON Payload Contract:**
  - All binary fields encoded as unpadded base64url (`+` → `-`, `/` → `_`, strip `=`).
  - Login assertion built from `ASAuthorizationPlatformPublicKeyCredentialAssertion`:
    ```json
    {
      "id": "<b64url(credentialID)>",
      "rawId": "<b64url(credentialID)>",
      "type": "public-key",
      "response": {
        "clientDataJSON": "<b64url(rawClientDataJSON)>",
        "authenticatorData": "<b64url(rawAuthenticatorData)>",
        "signature": "<b64url(signature)>",
        "userHandle": "<b64url(userID) or null if empty>"
      }
    }
    ```
  - Registration attestation built from `ASAuthorizationPlatformPublicKeyCredentialRegistration`:
    ```json
    {
      "id": "<b64url(credentialID)>",
      "rawId": "<b64url(credentialID)>",
      "type": "public-key",
      "response": {
        "clientDataJSON": "<b64url(rawClientDataJSON)>",
        "attestationObject": "<b64url(rawAttestationObject)>",
        "transports": ["internal"]
      }
    }
    ```

### 1.4 Mobile JSON API (`src/triptych/web/api.py`, `src/triptych/db.py`, `src/triptych/services/user.py`)

- **Full Sync Snapshot with `ETag` / `304 Not Modified`:**
  - `GET /api/v1/sync`: Returns `{ user, inbound_address, eval_sharing_available, server_time, trips, invites, inbox, notifications }` where each trip envelope contains `{ trip, summary, role, shared_by, in_feed, added_by, sources, members, links }`.
  - Computes a weak `ETag` from the canonical payload (excluding `server_time` so unchanged snapshots yield identical ETags); if `If-None-Match` matches, returns `304 Not Modified` with empty body.
  - Viewer trips pass through `sharing.viewer_view(t)` so confirmation codes are never sent to view-only members. `sources`, `members`, and `links` are populated only when `role == "owner"`.

- **Restate-Serialized Trip & Reservation Writes (Idempotency-Key protected):**
  - Every trip/reservation write accepts an `Idempotency-Key` header (`mutation_id` UUID from iOS) and passes `idempotency_key=mutation_id` to `client.object_call(...)` on the Restate `User` virtual object. Restate `HttpError` exceptions are mapped directly by `e.status_code` (`400` / `404` / `409`) to JSON error responses (no brittle message-string matching):
    - `GET /api/v1/trips/{trip_id}` (`ApiCanView`) → single enriched trip envelope.
    - `POST /api/v1/trips/{trip_id}/rename` (`ApiCanEdit`, `{"name": "..."}`) → returns updated trip envelope.
    - `POST /api/v1/trips/{trip_id}/merge` (`ApiOwns`, `{"into": "<target_trip_id>"}`):
      - Pre-checks `target = await db.trip_access(me.id, into)` has `Role.OWNER` (returning `404` before calling Restate, matching `trips.py:176-178`).
      - Calls `user_svc.merge_trips` with `idempotency_key` and returns target trip envelope.
    - `DELETE /api/v1/trips/{trip_id}` (`ApiOwns`) → returns `204`.
    - `POST /api/v1/trips/{trip_id}/reservations` (`ApiCanEdit`, body: `ReservationFields` + optional `reservation_id: uuid.UUID` + optional `ingest_id: str | None`):
      - Validates `reservation_id` as a strict `uuid.UUID` (`422` if malformed).
      - Forces `ingest_id = None` and sets `added_by = me.id` whenever `access.role != Role.OWNER` (matching `web/trips.py:237-239`).
      - Maps Restate `409` (`TerminalError(status_code=409)`) directly to HTTP `409 Conflict` JSON; otherwise returns updated trip envelope.
    - `PATCH /api/v1/trips/{trip_id}/reservations/{reservation_id}` (`ApiCanEdit`, body: `ReservationPatch` with optional editable fields tracked via Pydantic `model_fields_set`):
      - **Partial field merge (prevents clobbering `edited_fields`):** Sends only the explicitly set fields (preserving explicit `null` clears) into a `user_svc.patch_reservation` Restate handler (`db.patch_reservation`), which merges *only* those fields onto the current DB row inside the single-writer transaction, validates `end >= start` and IANA timezones against the merged row, and adds *only* actually changed fields from the patch to `edited_fields`.
      - Returns updated trip envelope (or `404` if trip/reservation no longer exists).
    - `DELETE /api/v1/trips/{trip_id}/reservations/{reservation_id}` (`ApiCanEdit`) → returns `{"trip_still_exists": bool, "trip": TripEnvelope | null}`.

- **Non-Restate Writes (direct Postgres via `sharing.py` / `db.py` / `senders.py` / `auth.py`, and Assistant / Ingest workflows):**
  - `POST /api/v1/trips/{trip_id}/ask` (`ApiCanView`, `api_per_user(ratelimit.ASK, "ask")`, `{"question": "..."}`):
    - Constructs `AskTrip(owner=access.owner, trip_id=trip_id, question=question, asker=None if access.role is Role.OWNER else me.id, viewer=access.role is Role.VIEW)` (exact parity with `web/trips.py:95-101` so confirmation codes are **never** exposed to view-only members), calls `assistant_svc.ask`, returns `{"answer": "..."}`.
  - **Sharing** (uses `POST .../remove` instead of `DELETE` with JSON bodies for proxy compatibility, and preserves `SHARE_MANAGE` rate limiting):
    - `POST /api/v1/trips/{trip_id}/members` (`ApiOwns`, `api_per_user(ratelimit.SHARE_MANAGE, "share")`, `{"email", "role"}`) → updated members list.
    - `POST /api/v1/trips/{trip_id}/members/remove` (`ApiOwns`, `{"email"}`) → updated members list.
    - `POST /api/v1/trips/{trip_id}/links` (`ApiOwns`, `api_per_user(ratelimit.SHARE_MANAGE, "share")`, `{"label", "expire"}`) → updated links list.
    - `DELETE /api/v1/trips/{trip_id}/links/{link_id}` (`ApiOwns`) → updated links list.
    - `POST /api/v1/trips/{trip_id}/accept`, `POST /api/v1/trips/{trip_id}/decline`, `POST /api/v1/trips/{trip_id}/leave`, `PUT /api/v1/trips/{trip_id}/feed` (`{"shown": bool}`).
  - **Plans, Inbox, Alerts & Live Updates:**
    - `POST /api/v1/plans` (`ApiUser`, `api_per_user(ratelimit.ADD_PLANS, "plans")`, supports multipart files up to `MAX_UPLOAD` 15 MB or JSON `{"text": "...", "upload_id": "<uuid>"}`):
      - Accepts client-generated `upload_id: uuid.UUID` (form field or JSON field; generated server-side if omitted).
      - Scopes each ingest's workflow key by full user ID **and** file index: `key = f"ios-{me.id}-{upload_id}-{idx}"` (for single text paste or single file, `idx = 0`), avoiding both multi-file collisions and cross-user key collisions.
      - Calls `client.workflow_send(ingest_svc.run, key, req)` **without** `idempotency_key` (the workflow key itself deduplicates), treating Restate's "previously accepted" duplicate-workflow response as success, inserting into `inbox_item` with `ON CONFLICT DO NOTHING`, and fetching the returned `InboxItem` rows scoped strictly by `WHERE ingest_id = ANY(%s) AND owner = %s` (so retries always receive the caller's existing items, never `[]` and never another user's rows).
      - Returns `202 Accepted` with the created/existing `InboxItem` list.
    - `POST /api/v1/inbox/{ingest_id}/booking` (`ApiUser`) → reclassifies `"no_travel"` ingest as a booking.
    - `POST /api/v1/notifications/dismiss` (`ApiUser`, body: `{"up_to": "<ISO8601 datetime>"}` optional) → deletes only notifications with `at <= up_to` (or all if omitted), so offline-queued dismissals never wipe alerts that arrived afterwards.
    - `GET /api/v1/events` (`ApiUser`) → JSON SSE stream powered by `live.Hub`. Keeps `Hub.subscribe`'s initial event so changes during disconnect/reconnect are never missed; the client handles pings via conditional `GET /api/v1/sync` (`If-None-Match` → `304 Not Modified`), making no-op pings virtually free.
  - **Account:**
    - `GET /api/v1/account` (`ApiUser`) → `{"email", "inbound_address", "passkeys", "senders", "pending_senders", "eval_sharing", "eval_sharing_available"}`.
    - `DELETE /api/v1/account/passkeys/{passkey_id}` (`ApiUser`) → refuses deleting last passkey (`400` JSON error).
    - `POST /api/v1/account/senders` (`ApiUser`, `{"email"}`) → `{"email", "code", "inbound_address"}`.
    - `POST /api/v1/account/senders/remove` (`ApiUser`, `{"email"}`).
    - `PUT /api/v1/account/eval-sharing` (`ApiUser`, `{"share": bool}`).
  - **Photos:**
    - `GET /api/v1/trips/{trip_id}/photo?size=thumb|card&v=<version>` (`ApiCanView`) → same immutable WebP/image response as `/trips/{trip_id}/photo`, returning JSON `401`/`404` instead of `303 /login`.

- **Shared Golden Fixtures for Timeline Parity (`scripts/export_journeys_golden.py`):**
  - Export golden test cases (`tests/fixtures/journeys_golden.json`) from `src/triptych/journeys.py` covering connecting flights, LHR→LGW airport change warnings, hotel stopovers breaking connections, overnight arrivals, multi-timezone ordering, and check-in/check-out sorting. Both `pytest` and `TriptychCoreTests` assert exact parity against this shared fixture file so Python and Swift never drift.

- **Backend Tests (`tests/test_api_v1.py`):**
  - Full `pytest` coverage of Bearer auth (`api_signed_in` isolated from cookie-only `deps.signed_in`) + sliding renewal, 401/403 JSON responses (including expired token on rate-limited routes like `/api/v1/plans` returning `401`, NOT `303`), `429` per-client rate limiting on `/api/v1/auth/login/verify`, AASA, native passkey ceremony options/verify (including `expected_user_id` mismatch rejection and scoped `extra_origins`), `/api/v1/sync` + `ETag`/`304` + viewer code-stripping, `AskTrip.viewer=True` stripping confirmation codes from the prompt for view-only members, `PATCH` partial reservation edits preserving untouched fields & `edited_fields`, `merge` owner pre-check, idempotent `Idempotency-Key` & multi-file full-user-id `upload_id` replay, `non-owner` `ingest_id`/`added_by` enforcement, `up_to` notification dismissal, sharing permissions + `SHARE_MANAGE` rate limit, and account routes.

---

## Part 2: Native iOS 26 App (`ios/`)

Generated and maintained with **XcodeGen** (`ios/project.yml`) for reproducible builds and clean git diffs.

### Targets & Directory Layout (Consistent Across Project & Swarm)
| Target | Path | Purpose |
| --- | --- | --- |
| `TriptychCore` | `ios/TriptychCore/**` | Static framework linked by `TriptychApp` & `TriptychShareExtension` (models, SQLite store, timeline engine, sync, image pipeline, auth, perf monitor) |
| `TriptychApp` | `ios/TriptychApp/**` | iOS 26.0+ SwiftUI app (`com.davidsansome.triptych`) |
| `TriptychShareExtension` | `ios/TriptychShareExtension/**` | iOS Share Extension (`com.davidsansome.triptych.share`) |
| `TriptychCoreTests` | `ios/TriptychCoreTests/**` | Unit tests + `XCTest` performance benchmark suite |
| `TriptychUITests` | `ios/TriptychUITests/**` | XCUITests + launch/scroll performance metrics |

### 2.1 Core Architecture (`ios/TriptychCore/`)

1. **Models (`Models/`):**
   - Pure `Sendable`, `Codable`, `Equatable`, `Identifiable` value types mirroring `src/triptych/models.py`: `TripEnvelope`, `Trip`, `TripSummary`, `Reservation`, `ReservationFields`, `ReservationPatch` (explicit tri-state/changed-field map so omitted ≠ cleared), `ReservationKind` (all 8 kinds), `TripRole`, `TripPhoto`, `InboxItem`, `AppNotification`, `TripInvite`, `TripMember`, `ShareLink`, `TripSource`, `AccountInfo`, `SyncSnapshot`.
   - Local datetimes (`start_local`, `end_local`) preserved as timezone-naive `LocalDateTime` (year/month/day/hour/minute) so wall-clock times never shift unexpectedly across device time zones.

2. **Single-Process Background-Actor SQLite Store (`Storage/SQLiteStore.swift`):**
   - Owned **exclusively by `TriptychApp`** in the app's Application Support directory (`triptych.sqlite`) — **never opened from `TriptychShareExtension`**, completely eliminating `0xdead10cc` shared-container lock terminations and cross-process migration races.
   - Swift `actor` wrapping Apple's system `libsqlite3` (zero third-party dependencies):
     - `PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA busy_timeout = 5000; PRAGMA foreign_keys = ON;`
     - Schema migrations run under `BEGIN EXCLUSIVE` keyed by `PRAGMA user_version`.
     - Write transactions guard suspension via a `beginBackgroundTask` helper hook so iOS never suspends the app mid-commit.
   - Tables: `trips`, `reservations` (indexed on `(trip_id, start_local)`), `invites`, `inbox_items`, `notifications`, `mutation_queue` (`seq`, `mutation_id`, `kind`, `trip_id`, `entity_id`, `payload_json`, `status` [`pending` | `failed`], `created_at`, `attempt_count`, `last_error`), `pending_uploads` (`upload_id`, `source`, `text_body`, `file_rel_path`, `filename`, `content_type`, `status`, `created_at`, `attempt_count`, `last_error`), and `app_state` (`last_viewed_trip_id`, `last_sync_etag`, `last_sync_at`, `last_acked_seq`, `user_json`, `inbound_address`, `eval_sharing_available`).
   - Every read/write method asserts `dispatchPrecondition(condition: .notOnQueue(.main))` in `DEBUG` builds and logs timings to `PerfMonitor`.

3. **Timeline Engine (`Timeline/TimelineEngine.swift`):**
   - Swift port of `src/triptych/journeys.py`, verified against `tests/fixtures/journeys_golden.json`:
     - Connecting transport journeys (`flight`, `rail`, `ferry`), `< 24h` layover, same airport/station or same city via bundled compact `iata_cities.tsv` extracted from `src/triptych/data/places.tsv` (lazy-loaded once off `@MainActor`), broken by a hotel check-in in the layover city.
     - `Connection` layover duration, `changes` flag, and airport/station/port change warnings.
     - `Stay` hotel check-in/check-out pairing & timezone-aware instant sorting.
   - Runs off `@MainActor`, returning immutable `[TimelineDay]` structs ready for SwiftUI.

4. **Offline Sync, Optimistic Mutations & Atomic Rebase (`Sync/SyncEngine.swift`):**
   - **API `URLSession` caching:** Uses `URLSessionConfiguration.default` with `urlCache = nil` and `requestCachePolicy = .reloadIgnoringLocalCacheData` so `URLCache` never intercepts `304 Not Modified` responses behind `SyncEngine`'s back.
   - **Optimistic local writes:** Every edit executes in one SQLite transaction (updating domain rows + inserting into `mutation_queue` with client UUID `mutation_id`). Local optimistic rules mirror server side effects:
     - Deleting the last reservation in a trip also removes the trip locally (and clears `last_viewed_trip_id` if open).
     - Queueing `mergeTrips(trip_id -> into)` records a local redirect `(trip_id -> into)` so only mutations queued **after** the merge's `seq` target `into`; mutations already queued **before** the merge keep their original `trip_id` and execute first in FIFO order before the merge runs.
     - Reservation edits queue a minimal `ReservationPatch` containing *only* changed fields.
     - Auto-retitling (`_retitle`) and inferred timezones (`_fill_timezones`) are treated as server-authoritative and updated cleanly on reconcile.
   - **Atomic snapshot + pending-mutation rebase (no races, no clobbering, no livelock):**
     - Before issuing `GET /api/v1/sync` (with `If-None-Match: <last_sync_etag>`), capture `start_acked_seq = last_acked_seq`.
     - On `304 Not Modified`: done (zero DB write).
     - On `200 OK`: if `last_acked_seq != start_acked_seq` (meaning a queued mutation was acknowledged and popped *while* this snapshot request was in flight, so the snapshot might predate that ack), **discard this stale snapshot and immediately issue a fresh sync**.
     - Otherwise, inside **one atomic SQLite write transaction**, apply the server snapshot and immediately **rebase (re-apply)** every still-pending `mutation_queue` row on top in FIFO `seq` order, so edits made before or during the network round-trip are never lost.
   - **Strict HTTP error classification during FIFO queue flush:**
     - `2xx`: Pop mutation from queue and bump `last_acked_seq = seq`.
     - `401 Unauthorized`: **Pause queue without discarding anything**, transition auth state to `.reauthRequired`, prompt Passkey sign-in, and resume flushing once re-authenticated.
     - `403 Waitlisted`: Pause sync and show Waitlist screen without discarding queued edits.
     - `409 Conflict` on `addReservation`: Treat as resolved duplicate, pop from queue, and **discard/quarantine any later queued `PATCH`/`DELETE` mutations targeting that discarded client `reservation_id`** so they don't needlessly 404.
     - `429 Too Many Requests`: Pause flushing using `Retry-After` header (with jittered fallback) without counting toward permanent failure.
     - `404 Not Found`:
       - For `deleteTrip`, `leaveTrip`, `declineInvite`: treat as already resolved and pop.
       - For `deleteReservation`: re-sync first and check if the reservation itself still exists under a *different* `trip_id` (e.g. another device merged the trip). If it moved, rewrite `trip_id` and retry the delete there; only pop as resolved if the reservation itself is gone.
       - For `addReservation` or `patchReservation`: re-sync and check if the reservation now lives under another `trip_id` (reservation IDs survive merges). If found, rewrite `trip_id` and retry once; otherwise quarantine (`status = 'failed'`) into a user-visible **"Couldn't sync"** tray with full details and Discard / Retry actions — never silently drop user edits.
       - For `renameTrip`: re-sync; if the trip is gone (deleted or merged away), quarantine to the **"Couldn't sync"** tray so the user can see what happened — **never** retarget a rename onto a merged target trip.
     - Other `4xx` validation errors: Quarantine into the **"Couldn't sync"** tray so unrelated queued mutations on other trips can continue syncing.
     - `5xx` / timeouts / offline: Exponential backoff (`2s → 4s → 8s → ... → 60s`), triggered immediately upon `NWPathMonitor` reconnection.
   - **Share Extension ingestion:** Imports staged manifest files (one manifest per attachment/paste) from App Group `PendingUploads/` into `pending_uploads` (triggered on app launch, foreground, and Darwin notification `com.davidsansome.triptych.pendingUpload`), and flushes them to `POST /api/v1/plans` with their stable `upload_id`.
   - **Live updates:** While foregrounded and online, listens to `/api/v1/events` SSE and triggers a debounced conditional `GET /api/v1/sync` (`If-None-Match`).

5. **Photo Cache & Off-Main-Thread Image Pipeline (`Media/ImagePipeline.swift`):**
   - Two-tier cache: disk files in App Group `Caches/Photos/<tripId>_<version>_<size>` + in-memory `NSCache<NSString, CGImage>` bounded by decoded pixel cost.
   - Off-main-thread decoding & downsampling via `CGImageSourceCreateThumbnailAtIndex` (`kCGImageSourceShouldCacheImmediately = true`, `kCGImageSourceCreateThumbnailFromImageAlways = true`).
   - Exact Swift port of `Photo.position(frame:)` (`models.py`) for subject-aware cropping (`frame = 1.0` square thumbs, `2.5` trip hero banner), plus background prefetching of upcoming trip thumbnails after sync.

6. **Auth & Keychain (`Auth/`):**
   - `KeychainStore`: Stores Bearer token **keyed by server origin** (`scheme://host[:port]`) in shared Keychain Access Group (`7B2GP77Y4A.com.davidsansome.triptych`) with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`. Changing the server URL automatically switches/clears the active session and requires signing in to the new origin so a token is never sent to a different host.
   - `PasskeyAuthService`: Native `ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: options.rpId)` wired to `/api/v1/auth/*` using the exact base64url credential JSON contract above.
   - Protocol abstraction (`AuthProviding`) so unit tests and `#if DEBUG` Simulator UI tests can inject a test session without iCloud Keychain enrollment; Release builds ship only the native Passkey flow.

7. **Performance Instrumentation (`Perf/PerfMonitor.swift`):**
   - **`OSSignposter`** (`subsystem: "com.davidsansome.triptych"`): Signpost intervals for `AppLaunch`, `SQLiteQuery`, `SQLiteTransaction`, `TimelineBuild`, `ImageDecode`, `SyncCycle`, and `OngoingTripAutoOpen`.
   - **`ContinuousClock` rolling metrics store:** Lock-protected ring buffer recording per-category count, min, p50, p95, max, and recent spans, surfaced in the in-app Performance Diagnostics view.
   - **Main-thread hitch detector:** Lightweight `CADisplayLink` frame-delta tracker + `MXMetricManagerSubscriber` (`MetricKit`) collector.
   - **Launch timeline milestones:** Records exact monotonic deltas from `TriptychApp.init()` → `firstFrame` → `dbReady` → `tripsRendered` → `ongoingTripRestoredAndScrolled`.

---

### 2.2 SwiftUI App & Design System (`ios/TriptychApp/`)

- **Design System (`Theme/TriptychTheme.swift`):**
  - Exact Light & Dark tokens from `docs/design-system.md` (`bg`, `card`, `ink`, `muted`, `line`, `accent` `#f55f55`, `link`, `tint`, `danger`, all 8 reservation kind colors).
  - Bundled Triptych brand mark (`frontend/src/brand/mark.svg` rendered to AppIcon PNGs + vector asset) and crisp kind/connection icons.
  - Native iOS 26 Liquid Glass navigation bars, floating toolbars, sheets, and status pills.

- **Instant Launch & Ongoing-Trip Auto-Resume (`App/AppModel.swift`, `App/RootView.swift`):**
  - `TriptychApp.init()` performs **zero** synchronous I/O. It starts launch timing and renders `RootView` immediately.
  - On `.task(priority: .userInitiated)`, `SQLiteStore` loads `app_state` + cached trips (~1–3 ms off main thread).
  - **Auto-reopen rule:** If `last_viewed_trip_id` is stored, exists in cache, and is **still ongoing** (`start_date <= today <= end_date`, evaluated using the trip's active local timezone when available, else device local calendar date), `NavigationPath` opens that trip immediately with `scrollToCurrentDay = true`. Navigating back to Trips clears `last_viewed_trip_id`.
  - **Accurate scroll-to-today on variable-height timelines:** `TripDetailView` uses iOS 26 SwiftUI `.scrollPosition(id: $scrolledDayID, anchor: .top)` with `.scrollTargetLayout()` seeded with today's day ID (or the first day `>= today` if today is a gap day), highlighting today's day badge cleanly even on 20+ day trips.

- **Screens & Flows:**
  1. **`SignInView`**: Editable server URL (default `https://triptych.purplehatstands.com`, editing clears/switches origin-bound token), brand mark, native **"Sign in with Passkey"** button, a **"Create an account"** link opening `https://<server>/signup` in Safari (new-account signup stays on the web; native passkeys handle existing-account login and adding passkeys while signed in), Re-auth banner mode (when `401` paused pending edits), and a **Waitlist** screen.
  2. **`TripsListView`**:
     - Sync/offline pill in toolbar (Offline / N pending edits / Syncing / Couldn't sync tray + Retry).
     - Alerts banner card (amber 4pt left border, timestamped notifications, "Dismiss all" passing `up_to` latest visible notification timestamp).
     - **Upcoming trips**: Featured hero card for ongoing/next trip + compact cards for remaining upcoming trips.
     - **Shared with you**: Pending invite cards (Accept/Decline) + accepted shared trips.
     - **Past trips**: Reverse-chronological list.
     - Add Plans (`+`), Inbox (with active-processing badge), Account, pull-to-refresh, search filter.
  3. **`TripDetailView`**:
     - Subject-cropped hero destination photo (5:2 aspect) + clickable Wikimedia Commons attribution caption.
     - Header: Trip name, date range, destination, shared-by/view-only subtitle, and kind-count pills.
     - Day-by-day chronological **Timeline**: 3-column clock/rail/card layout, collapsible **Journeys** with layover/transfer warnings, **Hotel Stay** check-in/check-out cards, tap-to-copy confirmation codes.
     - Toolbar actions: Add Reservation (`+`, `edit`/`owner`), Trip Menu (**Rename** for `edit`/`owner` matching `trips.py:166`; Merge & Delete for `owner`; Show/Hide in Calendar Feed & Leave for shared members), Share (`owner`), Ask Gemma (clearly showing offline state when disconnected).
  4. **`ReservationEditorSheet`** (Add & Edit):
     - All 16 fields (`kind`, `title`, `start_local`, `start_tz`, `end_local`, `end_tz`, `start_location`, `end_location`, `city`, `provider`, `address`, `confirmation_code`, `service_number`, `seat`, `travelers`, `notes`), searchable IANA timezone picker, `· edited` badges, client-side `end >= start` validation, optional "Which email was it in?" picker for owners adding a reservation, and destructive Remove Item button. On Save (edit), computes and queues only the changed `ReservationPatch`.
  5. **`ShareTripSheet`** (`owner`): Invite people (`Can view` / `Can edit`), toggle role, remove member; create/copy/share/revoke read-only share links (optional 7-day post-trip expiry).
  6. **`AskTripSheet`**: Question input + Gemma answer box (online-only with clear offline state).
  7. **`AddPlansSheet` & `InboxSheet`**: Copy forwarding address, paste text, pick files (`.eml`, `.pdf`, `.html`, `.txt`) or photos/screenshots (staged with `upload_id` for offline queueing), live Inbox status badges + `"This is a booking"` reclassify + tap-to-open trip links.
  8. **`AccountView` & `PerformanceDiagnosticsView`**:
     - Passkeys (list, Add native passkey, Delete passkey refusing last one), Sending addresses (list verified & pending, Add with verification code + `mailto:` helper, Remove), Eval-set toggle (when available).
     - **Performance Diagnostics**: Live launch breakdown (ms), SQLite p50/p95, `TimelineEngine` build time, image cache hit rate & decode ms, main-thread hitch count, and pending/failed sync queue inspector.
     - **Sign Out**: Checks `mutation_queue` and `pending_uploads`; if non-empty, warns the user and offers **"Sync now"** before signing out or **"Sign out & discard unsynced changes"**.

### 2.3 iOS Share Extension (`ios/TriptychShareExtension/`)
- Supports shared text, URLs, PDFs, `.eml`, HTML, and images.
- **Zero SQLite access (no `0xdead10cc` risk):** Stages **one atomic JSON manifest + attachment file per shared item** (`PendingUploads/<upload_id>.json` / `.bin`, each with its own unique `upload_id`), then posts Darwin notification `com.davidsansome.triptych.pendingUpload`.
- If online and an origin-bound Bearer token exists in the shared Keychain, optionally initiates a background `URLSession` upload (`URLSessionConfiguration.background(withIdentifier:)` with `sharedContainerIdentifier = "group.com.davidsansome.triptych"`) sending `upload_id`; `TriptychApp` re-attaches to that background session identifier via `handleEventsForBackgroundURLSession` and removes the matching `pending_uploads` row when the upload succeeds. Because Restate deduplicates on `ios-{me.id}-{upload_id}-0`, even if both the background session and main app reconcile the same `upload_id`, only one ingest is ever created. Completes `extensionContext.completeRequest` immediately without blocking the host app.

---

## Part 3: Testing, Performance Instrumentation & Verification

### Enforcement vs Reported Benchmarks
- **Hard test gates (must pass in CI & Simulator):**
  - Zero main-thread DB / `TimelineEngine` / JSON / image-decode calls (`dispatchPrecondition(.notOnQueue(.main))`).
  - All backend `pytest`, `ty`, and `ruff` checks.
  - All `TriptychCoreTests` unit tests (including `journeys_golden.json` parity, SQLite WAL & migrations, offline PATCH/rebase/in-flight-ack-discard/merge-ordering/delete-after-merge-404/409-cascade/error-classification tests, ongoing-trip reopen & gap-day scroll target tests, `Photo.subjectFocus` parity, origin-scoped Keychain tests, WebAuthn credential payload serialization).
  - All `TriptychUITests` functional flows (offline trips list, timeline detail, offline edit + pending sync badge, force-restart inside ongoing trip → auto-reopen & scrolled to today on a long multi-day trip).
- **Measured performance benchmarks (reported, non-flaky on Simulator; baselines recorded for physical device regression tracking):**
  - Target budgets logged & inspected in `TriptychCoreTests` (`XCTClockMetric`, `XCTMemoryMetric`, `XCTCPUMetric`) and `TriptychUITests` (`XCTApplicationLaunchMetric`, `XCTOSSignpostMetric.scrollDecelerationMetric`):
    - Cold DB open + load 100 trips / 500 reservations (target `< 15 ms` on device)
    - `TimelineEngine.build` on 200-reservation trip (target `< 5 ms`)
    - Off-main-thread image downsample decode (target `< 15 ms`)
    - Cold launch to first cached frame & scroll hitch ratio on 50-item timeline

---

## Part 4: `/swarm` Execution Plan

| Worker | Ownership | Deliverable |
| --- | --- | --- |
| `backend` | `src/triptych/config.py`, `src/triptych/auth.py`, `src/triptych/db.py`, `src/triptych/services/user.py`, `src/triptych/web/deps.py`, `src/triptych/web/app.py`, `src/triptych/web/api.py`, `cloudflare/aasa-worker/**`, `scripts/export_journeys_golden.py`, `tests/fixtures/journeys_golden.json`, `tests/test_api_v1.py`, `deploy/README.md` | Bearer auth + sliding renewal, `api_per_user` JSON rate limits, scoped `extra_origins` + `expected_user_id` WebAuthn hardening, `cloudflare/aasa-worker/` + apex deployment docs, full `/api/v1/*` JSON + ETag + SSE + Restate `idempotency_key` + `PATCH` reservation API + viewer-safe `AskTrip`, golden timeline fixtures, passing `pytest`/`ty`/`ruff` |
| `ios-core` | `ios/project.yml`, `ios/TriptychCore/**`, `ios/TriptychCoreTests/**` | Models, single-process SQLite WAL store, `TimelineEngine` + IATA dataset + golden fixture parity, `SyncEngine` (`urlCache=nil`, atomic rebase + in-flight-ack guard, PATCH diffs, post-merge-only rewrite, delete-after-merge 404 recovery, 409 cascade cleanup, error classification, `Couldn't sync` tray, Share Extension manifest importer), `ImagePipeline`, origin-scoped `KeychainStore` + `PasskeyAuthService`, `PerfMonitor`, unit & perf tests |
| `ios-ui` | `ios/TriptychApp/**`, `ios/TriptychShareExtension/**`, `ios/TriptychUITests/**` | iOS 26 SwiftUI app, design system, all views/sheets, ongoing-trip auto-resume + `.scrollPosition` scroll-to-today, Sign-out unsynced warning, Share Extension (zero-SQLite per-item atomic staging + background `URLSession`), Performance Diagnostics, UI tests |
| `verifier` | Read-only across backend + iOS | Runs `pytest`/`ty`/`ruff`, `xcodebuild test` (`TriptychCoreTests` + `TriptychUITests`), boots iOS 26 Simulator via `MobileBuildMCP`, verifies visual design (light/dark), offline edits/sync, ongoing-trip reopen + scroll-to-today, and reports measured perf metrics |
| `monitor` | Stall monitor (`swarm_monitor` skill) | Keeps the swarm moving if it goes quiet |

After all tests and Simulator checks pass, we run a final `claude-review` across the full diff and report all measured performance benchmarks.
