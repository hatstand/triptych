"""Comprehensive tests for the /api/v1/* mobile JSON API, Bearer auth, AASA, and partial patches."""

from __future__ import annotations

import asyncio
import hashlib
import json
import secrets
import struct
import uuid
from collections.abc import AsyncGenerator, Iterator
from contextlib import asynccontextmanager
from dataclasses import replace
from datetime import UTC, datetime, timedelta
from io import BytesIO
from typing import Any

import pytest
import restate
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec
from fastapi.testclient import TestClient
from PIL import Image
from webauthn.helpers import bytes_to_base64url, encode_cbor

from triptych import auth, config, db, senders, sharing
from triptych.auth import Me, Passkey
from triptych.models import (
    AddReservation,
    Answer,
    AskTrip,
    InboxItem,
    Kind,
    MergeTrips,
    PatchReservation,
    RemoveReservation,
    RenameTrip,
    Reservation,
    Role,
    Trip,
    TripAccess,
    TripRef,
)
from triptych.services import assistant as assistant_svc
from triptych.services import user as user_svc
from triptych.web import api, deps, live, ratelimit
from triptych.web import app as web

ME = Me(id="11111111-1111-1111-1111-111111111111", email="me@example.com", waitlisted=False)
OTHER = Me(id="22222222-2222-2222-2222-222222222222", email="other@example.com", waitlisted=False)
WAITLISTED = Me(id="33333333-3333-3333-3333-333333333333", email="wait@example.com", waitlisted=True)
TRIP_ID = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
TARGET_TRIP_ID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
RES_ID = "cccccccc-cccc-cccc-cccc-cccccccccccc"


def make_flight(
    res_id: str = RES_ID,
    *,
    code: str | None = "SECRET99",
    ingest_id: str | None = "mail-1",
    added_by: str | None = None,
) -> Reservation:
    return Reservation(
        id=res_id,
        kind=Kind.FLIGHT,
        title="BA 286 SFO→LHR",
        provider="British Airways",
        confirmation_code=code,
        start_local=datetime(2026, 11, 14, 18, 0),
        start_tz="America/Los_Angeles",
        end_local=datetime(2026, 11, 15, 12, 30),
        end_tz="Europe/London",
        start_location="San Francisco (SFO)",
        end_location="London (LHR)",
        city="London",
        service_number="BA 286",
        seat="12A",
        travelers=["Alice"],
        notes="Window seat",
        source_ingest_id=ingest_id,
        source_run_id="run-1" if ingest_id else None,
        added_by=added_by,
    )


def make_trip(
    trip_id: str = TRIP_ID,
    owner: str = ME.id,
    name: str = "London",
    reservations: list[Reservation] | None = None,
) -> Trip:
    return Trip(
        id=trip_id,
        owner=owner,
        name=name,
        destination="London",
        reservations=reservations if reservations is not None else [make_flight()],
    )


class FakeRestate:
    def __init__(self) -> None:
        self.object_calls: list[tuple[Any, str, Any, str | None]] = []
        self.object_sends: list[tuple[Any, str, Any]] = []
        self.service_calls: list[tuple[Any, Any]] = []
        self.workflow_sends: list[tuple[Any, str, Any, dict[str, Any]]] = []
        self.next_object_result: Any = None
        self.next_object_error: Exception | None = None
        self.next_service_result: Any = Answer(text="Terminal 5.")
        self.next_workflow_error: Exception | None = None

    async def object_call(
        self, handler: Any, key: str, arg: Any, *, idempotency_key: str | None = None
    ) -> Any:
        self.object_calls.append((handler, key, arg, idempotency_key))
        if self.next_object_error is not None:
            raise self.next_object_error
        return self.next_object_result

    async def object_send(self, handler: Any, key: str, arg: Any) -> None:
        self.object_sends.append((handler, key, arg))

    async def service_call(self, handler: Any, arg: Any) -> Any:
        self.service_calls.append((handler, arg))
        return self.next_service_result

    async def workflow_send(self, handler: Any, key: str, arg: Any, **kwargs: Any) -> None:
        self.workflow_sends.append((handler, key, arg, kwargs))
        if self.next_workflow_error is not None:
            raise self.next_workflow_error


class NativeAuthenticator:
    """Minimal P-256 platform authenticator issuing assertions/attestations for a chosen origin."""

    def __init__(self, rp_id: str, origin: str) -> None:
        self.rp_id = rp_id
        self.origin = origin
        self.key = ec.generate_private_key(ec.SECP256R1())
        self.cred_id = secrets.token_bytes(16)
        self.counter = 0

    def _auth_data(self, flags: int, attested: bytes = b"") -> bytes:
        self.counter += 1
        rp_hash = hashlib.sha256(self.rp_id.encode()).digest()
        return rp_hash + bytes([flags]) + struct.pack(">I", self.counter) + attested

    def _client_data(self, kind: str, challenge: str) -> bytes:
        return json.dumps({"type": kind, "challenge": challenge, "origin": self.origin}).encode()

    def cose_public_key(self) -> bytes:
        nums = self.key.public_key().public_numbers()
        return encode_cbor({1: 2, 3: -7, -1: 1, -2: nums.x.to_bytes(32), -3: nums.y.to_bytes(32)})

    def create(self, options: dict[str, Any]) -> dict[str, Any]:
        cose = self.cose_public_key()
        attested = bytes(16) + struct.pack(">H", len(self.cred_id)) + self.cred_id + cose
        auth_data = self._auth_data(0x01 | 0x04 | 0x40, attested)
        return {
            "id": bytes_to_base64url(self.cred_id),
            "rawId": bytes_to_base64url(self.cred_id),
            "type": "public-key",
            "response": {
                "clientDataJSON": bytes_to_base64url(
                    self._client_data("webauthn.create", options["challenge"])
                ),
                "attestationObject": bytes_to_base64url(
                    encode_cbor({"fmt": "none", "attStmt": {}, "authData": auth_data})
                ),
                "transports": ["internal"],
            },
        }

    def get(self, options: dict[str, Any], user_id: str) -> dict[str, Any]:
        auth_data = self._auth_data(0x01 | 0x04)
        client_data = self._client_data("webauthn.get", options["challenge"])
        sig = self.key.sign(auth_data + hashlib.sha256(client_data).digest(), ec.ECDSA(hashes.SHA256()))
        return {
            "id": bytes_to_base64url(self.cred_id),
            "rawId": bytes_to_base64url(self.cred_id),
            "type": "public-key",
            "response": {
                "clientDataJSON": bytes_to_base64url(client_data),
                "authenticatorData": bytes_to_base64url(auth_data),
                "signature": bytes_to_base64url(sig),
                "userHandle": bytes_to_base64url(uuid.UUID(user_id).bytes),
            },
        }


@pytest.fixture
def fake_restate() -> FakeRestate:
    return FakeRestate()


@pytest.fixture
def client(fake_restate: FakeRestate) -> Iterator[TestClient]:
    lim = ratelimit.limiter()
    web.app.dependency_overrides[deps.limiter] = lambda: lim
    web.app.dependency_overrides[deps.rs] = lambda: fake_restate
    yield TestClient(web.app, follow_redirects=False)
    web.app.dependency_overrides.clear()


def _install_bearer_sessions(
    monkeypatch: pytest.MonkeyPatch, tokens: dict[str, Me]
) -> list[tuple[str, bool]]:
    seen: list[tuple[str, bool]] = []

    async def fake_session_user(token: str, *, renew: bool = False) -> Me | None:
        seen.append((token, renew))
        return tokens.get(token)

    monkeypatch.setattr(auth, "session_user", fake_session_user)
    return seen


# --- Bearer isolation, 401/403 JSON, and sliding renewal -------------------------------------


def test_bearer_auth_isolated_from_cookie_auth(client: TestClient, monkeypatch: pytest.MonkeyPatch) -> None:
    calls = _install_bearer_sessions(monkeypatch, {"tok-valid": ME})

    # Cookie alone NEVER authenticates /api/v1/* -> 401 JSON (never 303).
    client.cookies.set(deps.SESSION_COOKIE, "tok-valid")
    resp = client.get("/api/v1/auth/me")
    client.cookies.clear()
    assert resp.status_code == 401
    assert resp.json() == {"error": "unauthorized"}
    assert resp.headers["www-authenticate"] == "Bearer"

    # Bearer alone NEVER authenticates HTML / -> 303 /login (deps.signed_in stays cookie-only).
    resp = client.get("/", headers={"Authorization": "Bearer tok-valid"})
    assert resp.status_code == 303
    assert resp.headers["location"] == "/login"

    # Bearer authenticates /api/v1/auth/me with renew=True.
    resp = client.get("/api/v1/auth/me", headers={"Authorization": "Bearer tok-valid"})
    assert resp.status_code == 200
    assert resp.json()["id"] == ME.id
    assert calls == [("tok-valid", True)]


def test_expired_token_on_rate_limited_api_routes_returns_401_not_303(
    client: TestClient, monkeypatch: pytest.MonkeyPatch
) -> None:
    _install_bearer_sessions(monkeypatch, {})
    headers = {"Authorization": "Bearer expired-token"}

    for method, path, body in [
        ("POST", "/api/v1/plans", {"text": "PNR ABC123"}),
        ("POST", f"/api/v1/trips/{TRIP_ID}/ask", {"question": "What gate?"}),
        ("POST", f"/api/v1/trips/{TRIP_ID}/members", {"email": "a@b.com", "role": "view"}),
        ("POST", f"/api/v1/trips/{TRIP_ID}/links", {"label": "Mom", "expire": False}),
        ("GET", f"/api/v1/trips/{TRIP_ID}/photo", None),
    ]:
        resp = client.request(method, path, headers=headers, json=body)
        assert resp.status_code == 401, f"{method} {path} returned {resp.status_code}: {resp.text}"
        assert resp.json() == {"error": "unauthorized"}


def test_waitlisted_user_gets_403_json_but_can_read_me_and_logout(
    client: TestClient, monkeypatch: pytest.MonkeyPatch
) -> None:
    _install_bearer_sessions(monkeypatch, {"tok-wait": WAITLISTED})
    ended: list[str] = []

    async def fake_end_session(token: str) -> None:
        ended.append(token)

    monkeypatch.setattr(auth, "end_session", fake_end_session)
    headers = {"Authorization": "Bearer tok-wait"}

    # Waitlisted blocked on normal API routes with exact JSON {"error": "waitlisted"}.
    resp = client.get("/api/v1/sync", headers=headers)
    assert resp.status_code == 403
    assert resp.json() == {"error": "waitlisted"}

    resp = client.post("/api/v1/plans", headers=headers, json={"text": "PNR 123"})
    assert resp.status_code == 403
    assert resp.json() == {"error": "waitlisted"}

    # Waitlisted allowed on /auth/me and /auth/logout.
    me_resp = client.get("/api/v1/auth/me", headers=headers)
    assert me_resp.status_code == 200
    assert me_resp.json()["waitlisted"] is True

    out_resp = client.post("/api/v1/auth/logout", headers=headers)
    assert out_resp.status_code == 204
    assert ended == ["tok-wait"]


@pytest.mark.anyio
async def test_session_user_sliding_renewal_only_updates_within_half_ttl(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    executed: list[tuple[str, tuple[Any, ...]]] = []
    should_renew = True

    class FakeCursor:
        def __init__(self, row: tuple[Any, ...] | None) -> None:
            self._row = row

        async def fetchone(self) -> tuple[Any, ...] | None:
            return self._row

    class FakeConn:
        async def execute(self, sql: str, params: tuple[Any, ...] = ()) -> FakeCursor:
            executed.append((sql, params))
            if sql.lstrip().startswith("SELECT"):
                return FakeCursor((ME.id, ME.email, False, should_renew))
            return FakeCursor(None)

    @asynccontextmanager
    async def fake_conn() -> AsyncGenerator[FakeConn]:
        yield FakeConn()

    monkeypatch.setattr(db, "connection", fake_conn)

    # Within 15-day window -> executes UPDATE sliding expires_at forward by 30d.
    me = await auth.session_user("tok-1", renew=True)
    assert me == ME
    assert len(executed) == 2
    assert "UPDATE web_session SET expires_at = now() + %s" in executed[1][0]
    assert executed[1][1][0] == auth.SESSION_TTL
    assert executed[1][1][2] == auth.SESSION_RENEW_WINDOW

    # Outside 15-day window -> SELECT only, zero UPDATE writes.
    executed.clear()
    should_renew = False
    me2 = await auth.session_user("tok-1", renew=True)
    assert me2 == ME
    assert len(executed) == 1


# --- AASA & Config ---------------------------------------------------------------------------


def test_aasa_route_and_config_env_parsing(client: TestClient, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(api, "settings", replace(api.settings, apple_app_ids=()))
    resp = client.get("/.well-known/apple-app-site-association")
    assert resp.status_code == 404
    assert resp.json() == {"error": "not configured"}

    monkeypatch.setattr(
        api,
        "settings",
        replace(api.settings, apple_app_ids=("7B2GP77Y4A.com.davidsansome.triptych",)),
    )
    resp = client.get("/.well-known/apple-app-site-association")
    assert resp.status_code == 200
    assert resp.headers["content-type"].startswith("application/json")
    assert resp.headers["cache-control"] == "public, max-age=3600"
    assert resp.json() == {"webcredentials": {"apps": ["7B2GP77Y4A.com.davidsansome.triptych"]}}

    monkeypatch.setenv(
        "APPLE_APP_IDS",
        " 7B2GP77Y4A.com.davidsansome.triptych , 7B2GP77Y4A.com.davidsansome.triptych.dev ",
    )
    loaded = config.load()
    assert loaded.apple_app_ids == (
        "7B2GP77Y4A.com.davidsansome.triptych",
        "7B2GP77Y4A.com.davidsansome.triptych.dev",
    )


# --- Native Passkey Ceremonies, Scoped Origins, expected_user_id, Rate Limit -----------------


def test_login_verify_rate_limited_per_client(client: TestClient) -> None:
    for _ in range(ratelimit.LOGIN.amount):
        resp = client.post("/api/v1/auth/login/verify", json={"ceremony_state": "bad", "credential": {}})
        assert resp.status_code == 400
    blocked = client.post("/api/v1/auth/login/verify", json={"ceremony_state": "bad", "credential": {}})
    assert blocked.status_code == 429
    assert int(blocked.headers["retry-after"]) > 0


@pytest.mark.anyio
async def test_native_webauthn_scoped_extra_origins_and_expected_user_id(
    client: TestClient, monkeypatch: pytest.MonkeyPatch
) -> None:
    rp_id = "purplehatstands.com"
    web_origin = "https://triptych.purplehatstands.com"
    native_origin = f"https://{rp_id}"
    patched = replace(
        config.settings,
        webauthn_rp_id=rp_id,
        allowed_origins=(web_origin,),
    )
    monkeypatch.setattr(auth, "settings", patched)
    monkeypatch.setattr(api, "settings", patched)

    device = NativeAuthenticator(rp_id=rp_id, origin=native_origin)
    _install_bearer_sessions(monkeypatch, {"tok-me": ME})

    stored_keys: list[Passkey] = []
    db_writes = 0

    class FakeConn:
        @asynccontextmanager
        async def transaction(self) -> AsyncGenerator[None]:
            yield

        async def execute(self, sql: str, params: tuple[Any, ...] = ()) -> Any:
            nonlocal db_writes
            s = sql.lstrip()
            if s.startswith("SELECT credential_id, transports"):
                return _Rows([])
            if s.startswith("INSERT INTO passkey"):
                db_writes += 1
                stored_keys.append(
                    Passkey(
                        id=bytes_to_base64url(params[0]),
                        name=params[6],
                        backed_up=bool(params[5]),
                        created_at=datetime(2026, 12, 1, tzinfo=UTC),
                        last_used_at=None,
                    )
                )
                return _Rows([])
            if s.startswith("SELECT user_id::text, public_key, sign_count"):
                return _Rows([(ME.id, device.cose_public_key(), 0)])
            if s.startswith("UPDATE passkey"):
                db_writes += 1
                return _Rows([])
            return _Rows([])

    @asynccontextmanager
    async def fake_conn() -> AsyncGenerator[FakeConn]:
        yield FakeConn()

    monkeypatch.setattr(db, "connection", fake_conn)
    monkeypatch.setattr(auth, "passkeys", _async_return(stored_keys))

    async def fake_create_api_session(uid: str) -> tuple[str, datetime]:
        assert uid == ME.id
        return "bearer-new-token", datetime(2027, 1, 1, tzinfo=UTC)

    monkeypatch.setattr(auth, "create_api_session", fake_create_api_session)
    monkeypatch.setattr(auth, "user_info", _async_return(ME))

    # 1. Native registration ceremony via /api/v1/auth/register/{options,verify}.
    reg_opts_resp = client.post("/api/v1/auth/register/options", headers={"Authorization": "Bearer tok-me"})
    assert reg_opts_resp.status_code == 200
    reg_payload = reg_opts_resp.json()
    assert reg_payload["options"]["rp"]["id"] == rp_id

    attestation = device.create(reg_payload["options"])

    # Browser finish_registration (no extra_origins) MUST reject the apex native origin.
    with pytest.raises(auth.AuthError):
        await auth.finish_registration(reg_payload["ceremony_state"], attestation, "iPhone")
    assert db_writes == 0

    # expected_user_id mismatch MUST reject immediately after unseal before any DB write.
    other_state = auth.seal(
        auth.Ceremony(
            purpose="register",
            challenge=reg_payload["options"]["challenge"],
            expires=9_999_999_999.0,
            user_id=OTHER.id,
        )
    )
    with pytest.raises(auth.AuthError):
        await auth.finish_registration(
            other_state,
            attestation,
            "iPhone",
            expected_user_id=ME.id,
            extra_origins=(native_origin,),
        )
    assert db_writes == 0

    # A signup ceremony state (signup_hash != None) MUST also be rejected when expected_user_id is set.
    signup_state = auth.seal(
        auth.Ceremony(
            purpose="register",
            challenge=reg_payload["options"]["challenge"],
            expires=9_999_999_999.0,
            user_id=ME.id,
            signup_hash="deadbeef",
        )
    )
    with pytest.raises(auth.AuthError):
        await auth.finish_registration(
            signup_state,
            attestation,
            "iPhone",
            expected_user_id=ME.id,
            extra_origins=(native_origin,),
        )
    assert db_writes == 0

    # Valid native /api/v1/auth/register/verify succeeds and returns 201 with Passkey.
    reg_verify_resp = client.post(
        "/api/v1/auth/register/verify",
        headers={"Authorization": "Bearer tok-me"},
        json={
            "ceremony_state": reg_payload["ceremony_state"],
            "credential": attestation,
            "name": "iPhone 17 Pro",
        },
    )
    assert reg_verify_resp.status_code == 201, reg_verify_resp.text
    assert reg_verify_resp.json()["id"] == bytes_to_base64url(device.cred_id)
    assert reg_verify_resp.json()["name"] == "iPhone 17 Pro"

    # 2. Native login ceremony via /api/v1/auth/login/{options,verify}.
    login_opts_resp = client.post("/api/v1/auth/login/options")
    assert login_opts_resp.status_code == 200
    login_payload = login_opts_resp.json()
    assert login_payload["options"]["rpId"] == rp_id
    assertion = device.get(login_payload["options"], ME.id)

    # Browser finish_login (no extra_origins) MUST reject the apex native origin.
    with pytest.raises(auth.AuthError):
        await auth.finish_login(login_payload["ceremony_state"], assertion)

    # Native /api/v1/auth/login/verify succeeds with extra_origins=("https://<rp_id>",).
    login_verify_resp = client.post(
        "/api/v1/auth/login/verify",
        json={"ceremony_state": login_payload["ceremony_state"], "credential": assertion},
    )
    assert login_verify_resp.status_code == 200, login_verify_resp.text
    body = login_verify_resp.json()
    assert body["token"] == "bearer-new-token"
    assert body["user"] == {"id": ME.id, "email": ME.email, "waitlisted": False}
    assert "expires_at" in body


# --- /api/v1/sync + Weak ETag / 304 + Viewer Code-Stripping ----------------------------------


def test_sync_etag_304_excludes_server_time_and_strips_viewer_codes(
    client: TestClient, monkeypatch: pytest.MonkeyPatch
) -> None:
    _install_bearer_sessions(monkeypatch, {"tok-me": ME})
    owned_trip = make_trip(TRIP_ID, ME.id, "Owned London", [make_flight(code="OWN123")])
    shared_trip_id = "dddddddd-dddd-dddd-dddd-dddddddddddd"
    shared_trip = make_trip(shared_trip_id, OTHER.id, "Shared Paris", [make_flight(code="HIDE456")])

    monkeypatch.setattr(
        db,
        "sync_trips_bundle",
        _async_return(
            [
                db.SyncTripRecord(
                    trip=owned_trip,
                    role=Role.OWNER,
                    sources=[db.TripSource(ingest_id="mail-1", label="Flight")],
                    members=[db.SyncMemberRow(email="x@y.com", role=Role.VIEW, accepted=False)],
                    links=[
                        db.SyncLinkRow(
                            id="eeeeeee1-eeee-eeee-eeee-eeeeeeeeeeee",
                            label="Family",
                            created_at=datetime(2026, 11, 1, tzinfo=UTC),
                            expires_at=None,
                            last_used_at=None,
                        )
                    ],
                ),
                db.SyncTripRecord(
                    trip=shared_trip,
                    role=Role.VIEW,
                    shared_by=OTHER.email,
                    in_feed=True,
                ),
            ]
        ),
    )
    monkeypatch.setattr(db, "inbox", _async_return([]))
    monkeypatch.setattr(db, "notifications", _async_return([]))
    monkeypatch.setattr(sharing, "pending_invites", _async_return([]))

    headers = {"Authorization": "Bearer tok-me"}
    r1 = client.get("/api/v1/sync", headers=headers)
    assert r1.status_code == 200
    etag = r1.headers["etag"]
    assert etag.startswith('W/"')
    data = r1.json()
    assert len(data["trips"]) == 2

    by_id = {e["trip"]["id"]: e for e in data["trips"]}
    # Owner sees confirmation code, sources, members, and tokenised share links.
    assert by_id[TRIP_ID]["trip"]["reservations"][0]["confirmation_code"] == "OWN123"
    assert len(by_id[TRIP_ID]["sources"]) == 1
    assert len(by_id[TRIP_ID]["members"]) == 1
    assert len(by_id[TRIP_ID]["links"]) == 1
    assert by_id[TRIP_ID]["links"][0]["token"] == sharing.token_for("eeeeeee1-eeee-eeee-eeee-eeeeeeeeeeee")

    # Viewer has confirmation code & ingest IDs stripped, and empty owner-only arrays.
    viewer_env = by_id[shared_trip_id]
    assert viewer_env["role"] == "view"
    assert viewer_env["shared_by"] == OTHER.email
    assert viewer_env["in_feed"] is True
    assert viewer_env["sources"] == []
    assert viewer_env["members"] == []
    assert viewer_env["links"] == []
    assert viewer_env["trip"]["reservations"][0]["confirmation_code"] is None
    assert viewer_env["trip"]["reservations"][0]["source_ingest_id"] is None
    assert viewer_env["trip"]["reservations"][0]["source_run_id"] is None

    # Repeat request with If-None-Match -> 304 Not Modified even though server_time advances.
    r2 = client.get("/api/v1/sync", headers={**headers, "If-None-Match": etag})
    assert r2.status_code == 304
    assert r2.headers["etag"] == etag
    assert r2.content == b""


@pytest.mark.anyio
async def test_sync_trips_bundle_uses_single_connection_and_o1_queries(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Loading 10 trips (owned + shared) executes O(1) batched queries on 1 DB connection."""
    conn_checkouts = 0
    executed_sql: list[str] = []

    trip_ids = [f"00000000-0000-0000-0000-{i:012d}" for i in range(1, 11)]
    trip_rows = [
        {
            "id": tid,
            "owner": ME.id if idx < 8 else OTHER.id,
            "name": f"Trip {idx}",
            "destination": "London",
            "role": "owner" if idx < 8 else "view",
            "in_feed": None if idx < 8 else True,
            "photo_version": None,
            "photo_file": None,
            "photo_page_url": None,
            "photo_article_url": None,
            "photo_artist": None,
            "photo_licence": None,
            "photo_licence_url": None,
            "photo_aspect": None,
            "photo_subject": None,
        }
        for idx, tid in enumerate(trip_ids)
    ]

    col_names = [
        "trip_id",
        "id",
        "kind",
        "title",
        "provider",
        "confirmation_code",
        "start_local",
        "start_tz",
        "end_local",
        "end_tz",
        "start_location",
        "end_location",
        "address",
        "city",
        "service_number",
        "seat",
        "travelers",
        "notes",
        "source_ingest_id",
        "source_run_id",
        "edited_fields",
        "country_code",
        "added_by",
    ]
    res_rows = [
        (
            tid,
            f"10000000-0000-0000-0000-{idx:012d}",
            "flight",
            f"Flight {idx}",
            None,
            "CODE",
            datetime(2026, 11, 1 + idx, 10, 0),
            None,
            None,
            None,
            None,
            None,
            None,
            "London",
            None,
            None,
            [],
            None,
            "mail-1",
            None,
            [],
            None,
            None,
        )
        for idx, tid in enumerate(trip_ids)
    ]

    class _Col:
        def __init__(self, name: str) -> None:
            self.name = name

    class FakeDictCursor:
        async def execute(self, sql: str, _params: Any = None) -> None:
            executed_sql.append(sql)

        async def fetchall(self) -> list[dict[str, Any]]:
            return [dict(r) for r in trip_rows]

    class FakeResCursor:
        def __init__(self, rows: list[tuple[Any, ...]], cols: list[str] | None = None) -> None:
            self._rows = rows
            self.description = [_Col(c) for c in cols] if cols else None

        async def fetchall(self) -> list[tuple[Any, ...]]:
            return self._rows

    class FakeConn:
        @asynccontextmanager
        async def cursor(self, row_factory: Any = None) -> AsyncGenerator[FakeDictCursor]:
            yield FakeDictCursor()

        async def execute(self, sql: str, _params: Any = None) -> FakeResCursor:
            executed_sql.append(sql)
            if "FROM reservation r" in sql:
                return FakeResCursor(res_rows, col_names)
            if "FROM inbox_item i" in sql:
                return FakeResCursor([(trip_ids[0], "mail-1", "Flight")])
            if "FROM trip_member m" in sql:
                return FakeResCursor([(trip_ids[0], "friend@example.com", "view", False)])
            if "FROM share_link l" in sql:
                return FakeResCursor(
                    [(trip_ids[0], "link-1", "Family", datetime(2026, 11, 1, tzinfo=UTC), None, None)]
                )
            if "FROM user_email" in sql:
                return FakeResCursor([(OTHER.id, OTHER.email)])
            return FakeResCursor([])

    @asynccontextmanager
    async def fake_conn() -> AsyncGenerator[FakeConn]:
        nonlocal conn_checkouts
        conn_checkouts += 1
        yield FakeConn()

    monkeypatch.setattr(db, "connection", fake_conn)
    records = await db.sync_trips_bundle(ME.id)

    assert conn_checkouts == 1
    assert len(executed_sql) == 6  # O(1): 1 trips + 1 res + 1 sources + 1 members + 1 links + 1 emails
    assert len(records) == 10
    assert [r.role for r in records[:8]] == [Role.OWNER] * 8
    assert [r.role for r in records[8:]] == [Role.VIEW] * 2
    assert records[8].shared_by == OTHER.email
    assert records[0].sources == [db.TripSource(ingest_id="mail-1", label="Flight")]
    assert records[0].members[0].email == "friend@example.com"
    assert records[0].links[0].id == "link-1"


# --- AskTrip viewer=True code stripping ------------------------------------------------------


@pytest.mark.anyio
async def test_ask_sets_viewer_flag_and_itinerary_strips_codes(
    client: TestClient, fake_restate: FakeRestate, monkeypatch: pytest.MonkeyPatch
) -> None:
    _install_bearer_sessions(monkeypatch, {"tok-me": ME})
    role_box = [Role.VIEW]

    async def fake_access(uid: str, tid: str) -> TripAccess | None:
        return TripAccess(
            trip_id=tid, owner=OTHER.id if role_box[0] is not Role.OWNER else ME.id, role=role_box[0]
        )

    monkeypatch.setattr(db, "trip_access", fake_access)
    headers = {"Authorization": "Bearer tok-me"}

    resp = client.post(f"/api/v1/trips/{TRIP_ID}/ask", headers=headers, json={"question": "What's my PNR?"})
    assert resp.status_code == 200
    assert resp.json() == {"answer": "Terminal 5."}
    _, ask_req = fake_restate.service_calls[-1]
    assert isinstance(ask_req, AskTrip)
    assert ask_req == AskTrip(
        owner=OTHER.id, trip_id=TRIP_ID, question="What's my PNR?", asker=ME.id, viewer=True
    )

    role_box[0] = Role.EDIT
    resp = client.post(f"/api/v1/trips/{TRIP_ID}/ask", headers=headers, json={"question": "Seat?"})
    assert resp.status_code == 200
    _, ask_edit = fake_restate.service_calls[-1]
    assert ask_edit.viewer is False and ask_edit.asker == ME.id

    # Verify Assistant._itinerary actually strips confirmation codes when viewer=True.
    t = make_trip(TRIP_ID, OTHER.id, "London", [make_flight(code="TOPSECRET")])
    monkeypatch.setattr(db, "get_trip", _async_return(t))
    viewer_prompt = await assistant_svc._itinerary(OTHER.id, TRIP_ID, viewer=True)
    editor_prompt = await assistant_svc._itinerary(OTHER.id, TRIP_ID, viewer=False)
    assert "TOPSECRET" not in viewer_prompt
    assert "TOPSECRET" in editor_prompt


# --- PATCH partial reservation edit, validation, and edited_fields ---------------------------


def test_apply_reservation_patch_preserves_untouched_fields_and_edited_fields() -> None:
    original = make_flight()
    # Patch only seat and clear notes explicitly -> untouched fields unchanged, only seat+notes in changed.
    merged, changed = db._apply_reservation_patch(original, {"seat": "14F", "notes": None})
    assert merged.seat == "14F"
    assert merged.notes is None
    assert merged.title == original.title
    assert merged.confirmation_code == original.confirmation_code
    assert merged.travelers == ["Alice"]
    assert changed == ["seat", "notes"]

    # Setting a field to its current value records nothing as changed.
    _, changed_same = db._apply_reservation_patch(original, {"seat": "12A"})
    assert changed_same == []

    # Invalid end < start against existing start_local raises TerminalError(400).
    with pytest.raises(restate.TerminalError) as exc:
        db._apply_reservation_patch(
            original, {"end_local": "2026-11-14T10:00:00", "end_tz": "America/Los_Angeles"}
        )
    assert exc.value.status_code == 400

    # Invalid timezone raises TerminalError(400).
    with pytest.raises(restate.TerminalError) as exc_tz:
        db._apply_reservation_patch(original, {"start_tz": "Mars/Olympus"})
    assert exc_tz.value.status_code == 400

    # Blank title raises TerminalError(400).
    with pytest.raises(restate.TerminalError) as exc_title:
        db._apply_reservation_patch(original, {"title": "   "})
    assert exc_title.value.status_code == 400


def test_patch_reservation_endpoint_forwards_only_set_fields_and_idempotency_key(
    client: TestClient, fake_restate: FakeRestate, monkeypatch: pytest.MonkeyPatch
) -> None:
    _install_bearer_sessions(monkeypatch, {"tok-me": ME})
    t = make_trip()
    monkeypatch.setattr(
        db, "trip_access", _async_return(TripAccess(trip_id=TRIP_ID, owner=ME.id, role=Role.OWNER))
    )
    monkeypatch.setattr(db, "get_trip", _async_return(t))
    monkeypatch.setattr(db, "trip_sources", _async_return([]))
    monkeypatch.setattr(sharing, "members", _async_return([]))
    monkeypatch.setattr(sharing, "links", _async_return([]))

    idem = str(uuid.uuid4())
    resp = client.patch(
        f"/api/v1/trips/{TRIP_ID}/reservations/{RES_ID}",
        headers={"Authorization": "Bearer tok-me", "Idempotency-Key": idem},
        json={"seat": "22C", "notes": None},
    )
    assert resp.status_code == 200, resp.text
    handler, key, arg, passed_idem = fake_restate.object_calls[-1]
    assert handler is user_svc.patch_reservation
    assert key == ME.id
    assert passed_idem == idem
    assert isinstance(arg, PatchReservation)
    assert arg.patch == {"seat": "22C", "notes": None}

    # Restate HttpError 404/400/409 mapped directly by status_code.
    for code in (400, 404, 409):
        fake_restate.next_object_error = restate.HttpError(code, "fail", body='{"message":"boom"}')
        err_resp = client.patch(
            f"/api/v1/trips/{TRIP_ID}/reservations/{RES_ID}",
            headers={"Authorization": "Bearer tok-me"},
            json={"seat": "1A"},
        )
        assert err_resp.status_code == code
        assert err_resp.json() == {"error": "boom"}


# --- POST reservation: strict UUID, non-owner ingest_id/added_by, 409 ------------------------


def test_add_reservation_uuid_validation_non_owner_enforcement_and_409(
    client: TestClient, fake_restate: FakeRestate, monkeypatch: pytest.MonkeyPatch
) -> None:
    _install_bearer_sessions(monkeypatch, {"tok-me": ME})
    t = make_trip(owner=OTHER.id)
    monkeypatch.setattr(
        db, "trip_access", _async_return(TripAccess(trip_id=TRIP_ID, owner=OTHER.id, role=Role.EDIT))
    )
    monkeypatch.setattr(db, "get_trip", _async_return(t))
    monkeypatch.setattr(db, "primary_email", _async_return(OTHER.email))
    monkeypatch.setattr(sharing, "in_feed", _async_return(False))
    headers = {"Authorization": "Bearer tok-me", "Idempotency-Key": "mut-1"}

    base_payload = {
        "kind": "restaurant",
        "title": "Dinner",
        "start_local": "2026-11-15T19:30:00",
        "ingest_id": "owners-secret-ingest",
    }

    # Malformed UUID -> 422.
    bad = client.post(
        f"/api/v1/trips/{TRIP_ID}/reservations",
        headers=headers,
        json={**base_payload, "reservation_id": "not-a-uuid"},
    )
    assert bad.status_code == 422
    assert fake_restate.object_calls == []

    # Empty string UUID -> 422.
    bad_empty = client.post(
        f"/api/v1/trips/{TRIP_ID}/reservations",
        headers=headers,
        json={**base_payload, "reservation_id": ""},
    )
    assert bad_empty.status_code == 422

    # Valid UUID by non-owner editor -> forces ingest_id=None and added_by=ME.id.
    res_uuid = str(uuid.uuid4())
    ok = client.post(
        f"/api/v1/trips/{TRIP_ID}/reservations",
        headers=headers,
        json={**base_payload, "reservation_id": res_uuid},
    )
    assert ok.status_code == 201, ok.text
    handler, key, arg, passed_idem = fake_restate.object_calls[-1]
    assert handler is user_svc.add_reservation
    assert key == OTHER.id
    assert passed_idem == "mut-1"
    assert isinstance(arg, AddReservation)
    assert arg.reservation_id == res_uuid
    assert arg.ingest_id is None
    assert arg.added_by == ME.id

    # Duplicate booking -> Restate HttpError(409) maps directly to HTTP 409.
    fake_restate.next_object_error = restate.HttpError(409, "conflict", body="that's already in this trip")
    dup = client.post(
        f"/api/v1/trips/{TRIP_ID}/reservations",
        headers=headers,
        json={**base_payload, "reservation_id": str(uuid.uuid4())},
    )
    assert dup.status_code == 409
    assert "already in this trip" in dup.json()["error"]


# --- Merge owner pre-check, Rename, Delete trip & reservation, Photo -------------------------


def test_merge_prechecks_target_owner_before_calling_restate(
    client: TestClient, fake_restate: FakeRestate, monkeypatch: pytest.MonkeyPatch
) -> None:
    _install_bearer_sessions(monkeypatch, {"tok-me": ME})
    target_role: list[Role | None] = [Role.EDIT]

    async def fake_access(uid: str, tid: str) -> TripAccess | None:
        if tid == TRIP_ID:
            return TripAccess(trip_id=TRIP_ID, owner=ME.id, role=Role.OWNER)
        if tid == TARGET_TRIP_ID and target_role[0] is not None:
            return TripAccess(
                trip_id=TARGET_TRIP_ID,
                owner=ME.id if target_role[0] is Role.OWNER else OTHER.id,
                role=target_role[0],
            )
        return None

    monkeypatch.setattr(db, "trip_access", fake_access)
    monkeypatch.setattr(db, "get_trip", _async_return(make_trip(TARGET_TRIP_ID, ME.id, "Merged")))
    monkeypatch.setattr(db, "trip_sources", _async_return([]))
    monkeypatch.setattr(sharing, "members", _async_return([]))
    monkeypatch.setattr(sharing, "links", _async_return([]))

    headers = {"Authorization": "Bearer tok-me", "Idempotency-Key": "merge-1"}

    # Non-owner target -> 404 BEFORE Restate is ever invoked.
    r_bad = client.post(f"/api/v1/trips/{TRIP_ID}/merge", headers=headers, json={"into": TARGET_TRIP_ID})
    assert r_bad.status_code == 404
    assert fake_restate.object_calls == []

    # Owned target -> calls Restate with Idempotency-Key and returns target envelope.
    target_role[0] = Role.OWNER
    r_ok = client.post(f"/api/v1/trips/{TRIP_ID}/merge", headers=headers, json={"into": TARGET_TRIP_ID})
    assert r_ok.status_code == 200
    assert r_ok.json()["trip"]["id"] == TARGET_TRIP_ID
    handler, key, arg, idem = fake_restate.object_calls[-1]
    assert handler is user_svc.merge_trips and key == ME.id and idem == "merge-1"
    assert arg == MergeTrips(trip_id=TRIP_ID, into=TARGET_TRIP_ID)


def test_rename_delete_trip_delete_reservation_and_photo(
    client: TestClient, fake_restate: FakeRestate, monkeypatch: pytest.MonkeyPatch
) -> None:
    _install_bearer_sessions(monkeypatch, {"tok-me": ME})
    t = make_trip()
    monkeypatch.setattr(
        db, "trip_access", _async_return(TripAccess(trip_id=TRIP_ID, owner=ME.id, role=Role.OWNER))
    )
    monkeypatch.setattr(db, "get_trip", _async_return(t))
    monkeypatch.setattr(db, "trip_sources", _async_return([]))
    monkeypatch.setattr(sharing, "members", _async_return([]))
    monkeypatch.setattr(sharing, "links", _async_return([]))
    headers = {"Authorization": "Bearer tok-me", "Idempotency-Key": "k1"}

    # Rename
    r_ren = client.post(f"/api/v1/trips/{TRIP_ID}/rename", headers=headers, json={"name": "UK Autumn"})
    assert r_ren.status_code == 200
    assert fake_restate.object_calls[-1][2] == RenameTrip(trip_id=TRIP_ID, name="UK Autumn")

    # Delete reservation -> trip still exists
    fake_restate.next_object_result = True
    r_del1 = client.delete(f"/api/v1/trips/{TRIP_ID}/reservations/{RES_ID}", headers=headers)
    assert r_del1.status_code == 200
    assert r_del1.json()["trip_still_exists"] is True
    assert r_del1.json()["trip"]["trip"]["id"] == TRIP_ID

    # Delete last reservation -> trip gone
    fake_restate.next_object_result = False
    r_del2 = client.delete(f"/api/v1/trips/{TRIP_ID}/reservations/{RES_ID}", headers=headers)
    assert r_del2.status_code == 200
    assert r_del2.json() == {"trip_still_exists": False, "trip": None}
    assert fake_restate.object_calls[-1][2] == RemoveReservation(trip_id=TRIP_ID, reservation_id=RES_ID)

    # Delete trip
    r_del_trip = client.delete(f"/api/v1/trips/{TRIP_ID}", headers=headers)
    assert r_del_trip.status_code == 204
    assert fake_restate.object_calls[-1][2] == TripRef(trip_id=TRIP_ID)

    # Photo 404 JSON + 200 resized WebP
    monkeypatch.setattr(db, "trip_photo", _async_return(None))
    assert client.get(f"/api/v1/trips/{TRIP_ID}/photo", headers=headers).status_code == 404

    buf = BytesIO()
    Image.new("RGB", (960, 640)).save(buf, "JPEG")
    monkeypatch.setattr(db, "trip_photo", _async_return((buf.getvalue(), "image/jpeg")))
    r_photo = client.get(f"/api/v1/trips/{TRIP_ID}/photo?size=thumb&v=abc", headers=headers)
    assert r_photo.status_code == 200
    assert r_photo.headers["content-type"] == "image/webp"
    assert "immutable" in r_photo.headers["cache-control"]


# --- Plans (multi-file upload_id replay, full user id key, no idempotency_key) ---------------


def test_plans_multifile_upload_id_key_scoping_and_idempotent_replay(
    client: TestClient, fake_restate: FakeRestate, monkeypatch: pytest.MonkeyPatch
) -> None:
    _install_bearer_sessions(monkeypatch, {"tok-me": ME, "tok-other": OTHER})
    inbox_store: dict[tuple[str, str], InboxItem] = {}

    async def fake_add_inbox(owner: str, item: InboxItem) -> None:
        inbox_store.setdefault((owner, item.ingest_id), item)

    async def fake_by_ids(owner: str, ids: list[str]) -> list[InboxItem]:
        return [item for (o, iid), item in inbox_store.items() if o == owner and iid in ids]

    monkeypatch.setattr(db, "add_inbox_item", fake_add_inbox)
    monkeypatch.setattr(db, "inbox_items_by_ids", fake_by_ids)

    upload_id = str(uuid.uuid4())
    files = [
        ("file", ("a.txt", b"Flight 1", "text/plain")),
        ("file", ("b.txt", b"Hotel 2", "text/plain")),
    ]
    r1 = client.post(
        "/api/v1/plans",
        headers={"Authorization": "Bearer tok-me"},
        data={"upload_id": upload_id},
        files=files,
    )
    assert r1.status_code == 202, r1.text
    expected_keys = [f"ios-{ME.id}-{upload_id}-0", f"ios-{ME.id}-{upload_id}-1"]
    assert [k for _, k, _, _ in fake_restate.workflow_sends] == expected_keys
    # Crucially: NO idempotency_key passed to workflow_send.
    assert all("idempotency_key" not in kw for _, _, _, kw in fake_restate.workflow_sends)
    assert sorted(item["ingest_id"] for item in r1.json()) == sorted(expected_keys)

    # Replay with same upload_id when Restate returns 409 / "previously accepted":
    # succeeds (202) and still returns caller's existing InboxItems (never []).
    fake_restate.next_workflow_error = restate.HttpError(409, "Workflow invocation previously accepted")
    r2 = client.post(
        "/api/v1/plans",
        headers={"Authorization": "Bearer tok-me"},
        data={"upload_id": upload_id},
        files=files,
    )
    assert r2.status_code == 202
    assert sorted(item["ingest_id"] for item in r2.json()) == sorted(expected_keys)

    # Another user using the same upload_id gets completely distinct keys scoped by OTHER.id.
    fake_restate.next_workflow_error = None
    r3 = client.post(
        "/api/v1/plans",
        headers={"Authorization": "Bearer tok-other"},
        json={"text": "Other user booking", "upload_id": upload_id},
    )
    assert r3.status_code == 202
    assert r3.json()[0]["ingest_id"] == f"ios-{OTHER.id}-{upload_id}-0"


def test_inbox_booking_reclassify_and_notifications_dismiss_up_to(
    client: TestClient, fake_restate: FakeRestate, monkeypatch: pytest.MonkeyPatch
) -> None:
    _install_bearer_sessions(monkeypatch, {"tok-me": ME})
    headers = {"Authorization": "Bearer tok-me"}

    # Reclassify inbox item
    monkeypatch.setattr(db, "mark_reclassified", _async_return(True))
    monkeypatch.setattr(db, "add_reprocess", _async_return(None))
    monkeypatch.setattr(
        db,
        "inbox_items_by_ids",
        _async_return(
            [
                InboxItem(
                    ingest_id="ing-1",
                    source="email",
                    label="Booking",
                    received_at=datetime(2026, 12, 1, tzinfo=UTC),
                    state="no_travel",
                    message="Reading it again as a booking…",
                )
            ]
        ),
    )
    r_book = client.post("/api/v1/inbox/ing-1/booking", headers=headers)
    assert r_book.status_code == 202
    assert r_book.json()["ingest_id"] == "ing-1"
    assert len(fake_restate.workflow_sends) == 1

    # Notifications dismiss with up_to and without body
    dismiss_calls: list[tuple[str, datetime | None]] = []

    async def fake_dismiss(owner: str, up_to: datetime | None = None) -> None:
        dismiss_calls.append((owner, up_to))

    monkeypatch.setattr(db, "dismiss_notifications", fake_dismiss)
    cutoff = datetime(2026, 12, 2, 10, 30, tzinfo=UTC)
    assert (
        client.post(
            "/api/v1/notifications/dismiss", headers=headers, json={"up_to": cutoff.isoformat()}
        ).status_code
        == 204
    )
    assert client.post("/api/v1/notifications/dismiss", headers=headers).status_code == 204
    assert dismiss_calls == [(ME.id, cutoff), (ME.id, None)]


@pytest.mark.anyio
async def test_dismiss_notifications_microsecond_timestamp_with_millisecond_up_to(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Microsecond timestamps are dismissed even when iOS float truncation drops 1ms (.123456 vs .122)."""
    notifications = [
        ("n-target", datetime(2026, 12, 2, 10, 30, 0, 123456, tzinfo=UTC)),
        ("n-newer", datetime(2026, 12, 2, 10, 30, 0, 124000, tzinfo=UTC)),
    ]
    executed: list[tuple[str, tuple[Any, ...]]] = []

    def _trunc_ms(dt: datetime) -> datetime:
        return dt.replace(microsecond=(dt.microsecond // 1000) * 1000)

    class FakeConn:
        @asynccontextmanager
        async def transaction(self) -> AsyncGenerator[None]:
            yield

        async def execute(self, sql: str, params: Any = ()) -> _Rows:
            executed.append((sql, params))
            if (
                "DELETE FROM notification" in sql
                and "date_trunc('milliseconds', at)" in sql
                and "interval '1 millisecond'" in sql
            ):
                _, up_to = params
                cutoff = _trunc_ms(up_to) + timedelta(milliseconds=1)
                notifications[:] = [(nid, at) for nid, at in notifications if not (_trunc_ms(at) <= cutoff)]
            return _Rows([])

    @asynccontextmanager
    async def fake_conn() -> AsyncGenerator[FakeConn]:
        yield FakeConn()

    monkeypatch.setattr(db, "connection", fake_conn)
    monkeypatch.setattr(db, "_changed", _async_return(None))

    # Float-truncated millisecond timestamp (.123456 -> .122999... -> .122000) still dismisses n-target
    # while preserving n-newer (.124000).
    up_to_drifted = datetime(2026, 12, 2, 10, 30, 0, 122000, tzinfo=UTC)
    await db.dismiss_notifications(ME.id, up_to=up_to_drifted)

    assert any("date_trunc('milliseconds', at)" in sql for sql, _ in executed)
    assert [nid for nid, _ in notifications] == ["n-newer"]


# --- Live JSON SSE (/api/v1/events) ----------------------------------------------------------


@pytest.mark.anyio
async def test_api_events_keeps_initial_event_and_emits_on_change(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(live, "SETTLE", 0)
    hub = live.Hub("postgresql://unused")
    stream = api.api_events_stream(hub, ME.id)

    first = await anext(stream)
    assert first.retry == live.RETRY_MS

    # Hub.subscribe sets ev immediately, so initial "changed" event fires without waiting for a write.
    initial_ping = await anext(stream)
    assert initial_ping.event == "changed"
    assert isinstance(initial_ping.data, dict) and "at" in initial_ping.data

    nxt = asyncio.ensure_future(anext(stream))
    await asyncio.sleep(0)
    hub.changed(OTHER.id)
    await asyncio.sleep(0.01)
    assert not nxt.done()

    hub.changed(ME.id)
    second_ping = await nxt
    assert second_ping.event == "changed"
    await stream.aclose()


# --- Sharing permissions & SHARE_MANAGE rate limit -------------------------------------------


def test_sharing_permissions_and_rate_limit(client: TestClient, monkeypatch: pytest.MonkeyPatch) -> None:
    _install_bearer_sessions(monkeypatch, {"tok-me": ME, "tok-editor": OTHER})

    async def fake_access(uid: str, tid: str) -> TripAccess | None:
        if uid == ME.id:
            return TripAccess(trip_id=tid, owner=ME.id, role=Role.OWNER)
        return TripAccess(trip_id=tid, owner=ME.id, role=Role.EDIT)

    monkeypatch.setattr(db, "trip_access", fake_access)
    monkeypatch.setattr(sharing, "invite", _async_return(None))
    monkeypatch.setattr(sharing, "remove_member", _async_return(None))
    monkeypatch.setattr(
        sharing,
        "members",
        _async_return([sharing.Member(email="f@example.com", role=Role.VIEW, accepted=False)]),
    )
    monkeypatch.setattr(sharing, "create_link", _async_return("link-1"))
    monkeypatch.setattr(sharing, "revoke_link", _async_return(None))
    monkeypatch.setattr(sharing, "links", _async_return([]))
    monkeypatch.setattr(sharing, "set_in_feed", _async_return(None))
    monkeypatch.setattr(sharing, "leave", _async_return(None))
    monkeypatch.setattr(sharing, "decline", _async_return(None))

    editor_headers = {"Authorization": "Bearer tok-editor"}
    owner_headers = {"Authorization": "Bearer tok-me"}

    # Editor cannot manage members or links -> 404.
    assert (
        client.post(
            f"/api/v1/trips/{TRIP_ID}/members", headers=editor_headers, json={"email": "f@example.com"}
        ).status_code
        == 404
    )
    assert (
        client.post(
            f"/api/v1/trips/{TRIP_ID}/links", headers=editor_headers, json={"label": "Public"}
        ).status_code
        == 404
    )

    # Editor can toggle feed and leave; invitee can decline.
    assert client.put(
        f"/api/v1/trips/{TRIP_ID}/feed", headers=editor_headers, json={"shown": True}
    ).json() == {"in_feed": True}
    assert client.post(f"/api/v1/trips/{TRIP_ID}/leave", headers=editor_headers).status_code == 204
    assert client.post(f"/api/v1/trips/{TRIP_ID}/decline", headers=editor_headers).status_code == 204

    # Owner can invite/remove/create/revoke, and hits SHARE_MANAGE rate limit.
    assert (
        client.post(
            f"/api/v1/trips/{TRIP_ID}/members/remove", headers=owner_headers, json={"email": "f@example.com"}
        ).status_code
        == 200
    )
    assert client.delete(f"/api/v1/trips/{TRIP_ID}/links/link-1", headers=owner_headers).status_code == 200

    for _ in range(ratelimit.SHARE_MANAGE.amount):
        r = client.post(
            f"/api/v1/trips/{TRIP_ID}/members", headers=owner_headers, json={"email": "f@example.com"}
        )
        assert r.status_code == 200
    blocked = client.post(
        f"/api/v1/trips/{TRIP_ID}/links", headers=owner_headers, json={"label": "One too many"}
    )
    assert blocked.status_code == 429
    assert int(blocked.headers["retry-after"]) > 0


def test_invite_accept_is_idempotent_on_retry(client: TestClient, monkeypatch: pytest.MonkeyPatch) -> None:
    _install_bearer_sessions(monkeypatch, {"tok-me": ME})
    shared_trip = make_trip(TRIP_ID, OTHER.id, "Shared Rome", [make_flight(code="SECRET")])
    accept_results = iter([True, False, False])
    access_results = iter(
        [
            TripAccess(trip_id=TRIP_ID, owner=OTHER.id, role=Role.VIEW),
            TripAccess(trip_id=TRIP_ID, owner=OTHER.id, role=Role.VIEW),
            None,
        ]
    )

    async def fake_accept(_uid: str, _tid: str) -> bool:
        return next(accept_results)

    async def fake_access(_uid: str, _tid: str) -> TripAccess | None:
        return next(access_results)

    monkeypatch.setattr(sharing, "accept", fake_accept)
    monkeypatch.setattr(db, "trip_access", fake_access)
    monkeypatch.setattr(db, "get_trip", _async_return(shared_trip))
    monkeypatch.setattr(db, "primary_email", _async_return(OTHER.email))
    monkeypatch.setattr(sharing, "in_feed", _async_return(True))

    headers = {"Authorization": "Bearer tok-me"}

    # First accept succeeds -> 200 with viewer-safe envelope.
    r1 = client.post(f"/api/v1/trips/{TRIP_ID}/accept", headers=headers)
    assert r1.status_code == 200
    assert r1.json()["trip"]["id"] == TRIP_ID
    assert r1.json()["trip"]["reservations"][0]["confirmation_code"] is None

    # Retried accept after already accepted (sharing.accept returns False, trip_access succeeds) -> 200.
    r2 = client.post(f"/api/v1/trips/{TRIP_ID}/accept", headers=headers)
    assert r2.status_code == 200
    assert r2.json()["trip"]["id"] == TRIP_ID

    # Unknown/uninvited trip (sharing.accept False and trip_access None) -> 404.
    r3 = client.post(f"/api/v1/trips/{TRIP_ID}/accept", headers=headers)
    assert r3.status_code == 404
    assert r3.json() == {"error": "invite not found"}


# --- Account Routes --------------------------------------------------------------------------


def test_account_routes_passkeys_senders_and_eval_sharing(
    client: TestClient, fake_restate: FakeRestate, monkeypatch: pytest.MonkeyPatch
) -> None:
    _install_bearer_sessions(monkeypatch, {"tok-me": ME})
    headers = {"Authorization": "Bearer tok-me"}

    monkeypatch.setattr(
        auth,
        "passkeys",
        _async_return(
            [
                Passkey(
                    id="pk-1",
                    name="iPhone",
                    backed_up=True,
                    created_at=datetime(2026, 11, 1, tzinfo=UTC),
                    last_used_at=None,
                )
            ]
        ),
    )
    monkeypatch.setattr(
        senders,
        "addresses",
        _async_return(
            [senders.Sender(email=ME.email, created_at=datetime(2026, 11, 1, tzinfo=UTC), verified_at=None)]
        ),
    )
    monkeypatch.setattr(senders, "pending", _async_return([]))

    # Eval sharing disabled by default.
    monkeypatch.setattr(api, "settings", replace(api.settings, evals_bucket=None, inputs_bucket=None))
    r_acc = client.get("/api/v1/account", headers=headers)
    assert r_acc.status_code == 200
    assert r_acc.json()["eval_sharing_available"] is False
    assert r_acc.json()["eval_sharing"] is None
    assert (
        client.put("/api/v1/account/eval-sharing", headers=headers, json={"share": True}).status_code == 404
    )

    # Deleting last passkey returns 400 JSON error.
    async def fail_last_passkey(_uid: str, _pid: str) -> None:
        raise auth.AuthError("That's your only passkey. Add another before removing it.")

    monkeypatch.setattr(auth, "delete_passkey", fail_last_passkey)
    r_del_pk = client.delete("/api/v1/account/passkeys/pk-1", headers=headers)
    assert r_del_pk.status_code == 400
    assert "only passkey" in r_del_pk.json()["error"]

    # Add & remove sender.
    monkeypatch.setattr(senders, "request", _async_return("TRIPTYCH-ABCDEFGHJK"))
    monkeypatch.setattr(senders, "remove", _async_return(None))
    r_add_s = client.post("/api/v1/account/senders", headers=headers, json={"email": "Work@Example.com"})
    assert r_add_s.status_code == 201
    assert r_add_s.json() == {
        "email": "work@example.com",
        "code": "TRIPTYCH-ABCDEFGHJK",
        "inbound_address": api.settings.inbound_address,
    }
    assert (
        client.post(
            "/api/v1/account/senders/remove", headers=headers, json={"email": "work@example.com"}
        ).status_code
        == 204
    )

    # Eval sharing enabled -> triggers eval_share_svc.share_all.
    monkeypatch.setattr(api, "settings", replace(api.settings, evals_bucket="evals", inputs_bucket="inputs"))
    monkeypatch.setattr(db, "set_eval_sharing", _async_return(None))
    monkeypatch.setattr(
        db,
        "eval_sharing",
        _async_return(db.EvalSharing(since=datetime(2026, 12, 1, tzinfo=UTC), copied=2, total=5)),
    )
    r_eval = client.put("/api/v1/account/eval-sharing", headers=headers, json={"share": True})
    assert r_eval.status_code == 200
    assert r_eval.json()["eval_sharing"]["copied"] == 2
    assert len(fake_restate.object_sends) == 1


# --- Tiny test helpers -----------------------------------------------------------------------


class _Rows:
    def __init__(self, rows: list[tuple[Any, ...]]) -> None:
        self._rows = rows

    async def fetchall(self) -> list[tuple[Any, ...]]:
        return self._rows

    async def fetchone(self) -> tuple[Any, ...] | None:
        return self._rows[0] if self._rows else None


def _async_return(value: Any) -> Any:
    async def _fn(*_args: Any, **_kwargs: Any) -> Any:
        return value

    return _fn
