"""Mobile JSON API (/api/v1/*) and self-hosted AASA route (/.well-known/apple-app-site-association).

Strictly Bearer-authenticated (never cookie-authenticated, never redirects with 303). Reads come
from Postgres; trip & reservation mutations go through the Restate `User` virtual object with
`Idempotency-Key` forwarding and direct Restate `HttpError.status_code` mapping.
"""

from __future__ import annotations

import asyncio
import base64
import hashlib
import json
import uuid
from collections.abc import AsyncGenerator, AsyncIterable
from datetime import UTC, datetime
from typing import Annotated, Any, Literal

import restate
from fastapi import APIRouter, Depends, Request
from fastapi.responses import JSONResponse, Response
from fastapi.sse import EventSourceResponse, ServerSentEvent
from pydantic import BaseModel, ConfigDict, ValidationError, ValidationInfo, field_validator, model_validator
from starlette.datastructures import UploadFile as StarletteUploadFile

from triptych import auth, db, enrich, photos, senders, sharing
from triptych.config import settings
from triptych.models import (
    AddReservation,
    Answer,
    AskTrip,
    InboxItem,
    IngestRequest,
    Kind,
    MergeTrips,
    Notification,
    PatchReservation,
    RemoveReservation,
    RenameTrip,
    ReprocessRequest,
    ReservationFields,
    Role,
    Trip,
    TripAccess,
    TripRef,
    TripSummary,
)
from triptych.services import assistant as assistant_svc
from triptych.services import eval_share as eval_share_svc
from triptych.services import ingest as ingest_svc
from triptych.services import reprocess as reprocess_svc
from triptych.services import user as user_svc
from triptych.web import live, ratelimit
from triptych.web.deps import (
    ApiCanEdit,
    ApiCanView,
    ApiError,
    ApiOwns,
    ApiUser,
    ApiUserAllowWaitlisted,
    Client,
    api_per_user,
    bearer_token,
    live_hub,
    per_client,
)

MAX_UPLOAD = 15 * 1024 * 1024

aasa_router = APIRouter()
router = APIRouter(prefix="/api/v1")


def _eval_sharing_available() -> bool:
    return bool(settings.evals_bucket and settings.inputs_bucket)


def _native_extra_origins() -> tuple[str, ...]:
    return tuple(f"https://{rp_id}" for rp_id in settings.webauthn_rp_ids)


def _idempotency_key(request: Request) -> str | None:
    key = (request.headers.get("idempotency-key") or "").strip()
    return key or None


def _restate_error_message(err: restate.HttpError) -> str:
    raw = (err.body or err.message or "request failed").strip()
    if raw.startswith("{"):
        try:
            parsed = json.loads(raw)
            if isinstance(parsed, dict):
                msg = parsed.get("message") or parsed.get("error")
                if isinstance(msg, str) and msg.strip():
                    return msg.strip()
        except ValueError:
            pass
    return raw


def _is_duplicate_workflow_error(err: restate.HttpError) -> bool:
    if err.status_code == 409:
        return True
    combined = f"{err.message or ''} {err.body or ''}".lower()
    return "previously accepted" in combined or "already exists" in combined


async def _restate_call(
    client: restate.RestateClient,
    handler: Any,
    key: str,
    arg: Any,
    *,
    idem_key: str | None = None,
) -> Any:
    try:
        return await client.object_call(handler, key, arg, idempotency_key=idem_key)
    except restate.HttpError as e:
        if e.status_code in (400, 404, 409):
            raise ApiError(e.status_code, _restate_error_message(e)) from e
        raise


def _etag_matches(if_none_match: str | None, etag: str) -> bool:
    if not if_none_match:
        return False
    target = etag.removeprefix("W/").strip()
    for raw in if_none_match.split(","):
        candidate = raw.strip()
        if candidate == "*" or candidate.removeprefix("W/").strip() == target:
            return True
    return False


# --- AASA (self-hosted fallback) -------------------------------------------------------------


@aasa_router.get("/.well-known/apple-app-site-association")
async def apple_app_site_association() -> Response:
    if not settings.apple_app_ids:
        raise ApiError(404, "not configured")
    return JSONResponse(
        {"webcredentials": {"apps": list(settings.apple_app_ids)}},
        headers={"Cache-Control": "public, max-age=3600"},
    )


# --- Request / Response models ---------------------------------------------------------------


class TripEnvelope(BaseModel):
    trip: Trip
    summary: TripSummary
    role: Role
    shared_by: str | None
    in_feed: bool | None
    added_by: dict[str, str]
    sources: list[db.TripSource]
    members: list[sharing.Member]
    links: list[sharing.ShareLink]


class SyncPayload(BaseModel):
    user: auth.Me
    inbound_address: str
    eval_sharing_available: bool
    server_time: datetime
    trips: list[TripEnvelope]
    invites: list[sharing.Invite]
    inbox: list[InboxItem]
    notifications: list[Notification]


class LoginOptionsBody(BaseModel):
    legacy: bool = False  # a passkey made under the RP ID we moved from (WEBAUTHN_LEGACY_RP_IDS)


class LoginVerifyBody(BaseModel):
    ceremony_state: str
    credential: dict[str, Any]


class RegisterVerifyBody(BaseModel):
    ceremony_state: str
    credential: dict[str, Any]
    name: str = ""


class RenameBody(BaseModel):
    name: str


class MergeBody(BaseModel):
    into: str


class AskBody(BaseModel):
    question: str

    @field_validator("question")
    @classmethod
    def non_empty(cls, v: str) -> str:
        s = v.strip()
        if not s:
            raise ValueError("question cannot be blank")
        return s


class MemberInviteBody(BaseModel):
    email: str
    role: Literal["view", "edit"] = "view"


class EmailBody(BaseModel):
    email: str


class LinkCreateBody(BaseModel):
    label: str = ""
    expire: bool = False


class FeedBody(BaseModel):
    shown: bool


class PlansTextBody(BaseModel):
    text: str
    upload_id: uuid.UUID | None = None


class DismissNotificationsBody(BaseModel):
    up_to: datetime | None = None


class EvalSharingBody(BaseModel):
    share: bool


class CreateReservationBody(ReservationFields):
    reservation_id: uuid.UUID | None = None
    ingest_id: str | None = None

    @field_validator("*", mode="before")
    @classmethod
    def blank_is_none(cls, v: Any, info: ValidationInfo) -> Any:
        if info.field_name == "reservation_id":
            return v
        if isinstance(v, str):
            return v.strip() or None
        return v

    @field_validator("travelers", mode="before")
    @classmethod
    def clean_travelers(cls, v: Any) -> Any:
        if v is None:
            return []
        if isinstance(v, list):
            return [str(item).strip() for item in v if str(item).strip()]
        return v

    @field_validator("start_tz", "end_tz")
    @classmethod
    def known_zone(cls, v: str | None) -> str | None:
        if v is not None and enrich.valid_tz(v) is None:
            raise ValueError(f"{v} isn't a timezone we know, like Europe/Lisbon")
        return v

    @model_validator(mode="after")
    def ends_after_it_starts(self) -> CreateReservationBody:
        if self.end_local is None:
            return self
        start, end = self.start_local, self.end_local
        if self.start_tz and self.end_tz:
            start, end = enrich.to_utc(start, self.start_tz), enrich.to_utc(end, self.end_tz)
        elif self.start_tz or self.end_tz:
            return self
        if start is not None and end is not None and end < start:
            raise ValueError("it ends before it starts")
        return self


class ReservationPatchBody(BaseModel):
    model_config = ConfigDict(extra="forbid")

    kind: Kind | None = None
    title: str | None = None
    provider: str | None = None
    confirmation_code: str | None = None
    start_local: datetime | None = None
    start_tz: str | None = None
    end_local: datetime | None = None
    end_tz: str | None = None
    start_location: str | None = None
    end_location: str | None = None
    address: str | None = None
    city: str | None = None
    service_number: str | None = None
    seat: str | None = None
    travelers: list[str] | None = None
    notes: str | None = None

    @field_validator("start_tz", "end_tz")
    @classmethod
    def known_zone(cls, v: str | None) -> str | None:
        if v is not None and v.strip() and enrich.valid_tz(v.strip()) is None:
            raise ValueError(f"{v} isn't a timezone we know, like Europe/Lisbon")
        return v


class DeleteReservationResponse(BaseModel):
    trip_still_exists: bool
    trip: TripEnvelope | None


# --- Helpers ---------------------------------------------------------------------------------


async def _build_trip_envelope(me: auth.Me, access: TripAccess, raw_trip: Trip) -> TripEnvelope:
    owns = access.role is Role.OWNER
    visible = sharing.viewer_view(raw_trip) if access.role is Role.VIEW else raw_trip
    editors = sorted({r.added_by for r in visible.reservations if r.added_by})

    async def _editor_emails() -> dict[str, str]:
        if not editors:
            return {}
        emails = await asyncio.gather(*(db.primary_email(e) for e in editors))
        return {e: email or "someone" for e, email in zip(editors, emails, strict=True)}

    if owns:
        sources, members, links, added_by = await asyncio.gather(
            db.trip_sources(access.owner, visible.id),
            sharing.members(access.owner, visible.id),
            sharing.links(access.owner, visible.id),
            _editor_emails(),
        )
        shared_by = None
        in_feed = None
    else:
        shared_by, in_feed, added_by = await asyncio.gather(
            db.primary_email(access.owner),
            sharing.in_feed(me.id, visible.id),
            _editor_emails(),
        )
        sources, members, links = [], [], []

    return TripEnvelope(
        trip=visible,
        summary=visible.summary(),
        role=access.role,
        shared_by=shared_by,
        in_feed=in_feed,
        added_by=added_by,
        sources=sources,
        members=members,
        links=links,
    )


async def _load_trip_envelope(me: auth.Me, access: TripAccess) -> TripEnvelope:
    t = await db.get_trip(access.owner, access.trip_id)
    if t is None:
        raise ApiError(404, "trip not found")
    return await _build_trip_envelope(me, access, t)


# --- Native Passkey Auth ---------------------------------------------------------------------


@router.post("/auth/login/options", dependencies=[per_client(ratelimit.LOGIN, "login")])
async def api_login_options(body: LoginOptionsBody | None = None) -> dict[str, Any]:
    state, options_json = auth.start_login(legacy=body is not None and body.legacy)
    return {"ceremony_state": state, "options": json.loads(options_json)}


@router.post("/auth/login/verify", dependencies=[per_client(ratelimit.LOGIN, "login")])
async def api_login_verify(body: LoginVerifyBody) -> dict[str, Any]:
    who = await auth.finish_login(
        body.ceremony_state,
        body.credential,
        extra_origins=_native_extra_origins(),
    )
    token, expires_at = await auth.create_api_session(who.user_id)
    me = await auth.user_info(who.user_id)
    if me is None:
        raise auth.AuthError("Account not found.")
    return {
        "token": token,
        "expires_at": expires_at.isoformat(),
        "user": me.model_dump(mode="json"),
    }


@router.post("/auth/register/options", dependencies=[per_client(ratelimit.REGISTER, "register")])
async def api_register_options(me: ApiUser) -> dict[str, Any]:
    state, options_json = await auth.start_registration(me.id, me.email)
    return {"ceremony_state": state, "options": json.loads(options_json)}


@router.post("/auth/register/verify", dependencies=[per_client(ratelimit.REGISTER, "register")])
async def api_register_verify(me: ApiUser, body: RegisterVerifyBody) -> Response:
    await auth.finish_registration(
        body.ceremony_state,
        body.credential,
        body.name,
        expected_user_id=me.id,
        extra_origins=_native_extra_origins(),
    )
    keys = await auth.passkeys(me.id)
    cred_id = body.credential.get("id")
    created = next((k for k in keys if k.id == cred_id), keys[-1] if keys else None)
    if created is None:
        raise ApiError(500, "passkey was not persisted")
    return JSONResponse(created.model_dump(mode="json"), status_code=201)


@router.post("/auth/logout")
async def api_logout(request: Request, _me: ApiUserAllowWaitlisted) -> Response:
    if token := bearer_token(request):
        await auth.end_session(token)
    return Response(status_code=204)


@router.get("/auth/me")
async def api_me(me: ApiUserAllowWaitlisted) -> dict[str, Any]:
    return {
        "id": me.id,
        "email": me.email,
        "waitlisted": me.waitlisted,
        "inbound_address": settings.inbound_address,
        "eval_sharing_available": _eval_sharing_available(),
    }


# --- Sync Snapshot ---------------------------------------------------------------------------


def _envelope_from_sync_record(rec: db.SyncTripRecord) -> TripEnvelope:
    owns = rec.role is Role.OWNER
    visible = sharing.viewer_view(rec.trip) if rec.role is Role.VIEW else rec.trip
    visible_editors = {r.added_by for r in visible.reservations if r.added_by}
    added_by = {e: rec.added_by.get(e, "someone") for e in sorted(visible_editors)}
    return TripEnvelope(
        trip=visible,
        summary=visible.summary(),
        role=rec.role,
        shared_by=None if owns else rec.shared_by,
        in_feed=None if owns else rec.in_feed,
        added_by=added_by,
        sources=rec.sources if owns else [],
        members=[sharing.Member(email=m.email, role=m.role, accepted=m.accepted) for m in rec.members]
        if owns
        else [],
        links=[
            sharing.ShareLink(
                id=link.id,
                label=link.label,
                created_at=link.created_at,
                expires_at=link.expires_at,
                last_used_at=link.last_used_at,
                token=sharing.token_for(link.id),
            )
            for link in rec.links
        ]
        if owns
        else [],
    )


@router.get("/sync")
async def api_sync(request: Request, me: ApiUser) -> Response:
    trip_records, invites, inbox_items, notifications = await asyncio.gather(
        db.sync_trips_bundle(me.id),
        sharing.pending_invites(me.id),
        db.inbox(me.id, limit=50),
        db.notifications(me.id),
    )

    envelopes = [_envelope_from_sync_record(rec) for rec in trip_records]

    snapshot = SyncPayload(
        user=me,
        inbound_address=settings.inbound_address,
        eval_sharing_available=_eval_sharing_available(),
        server_time=datetime.now(UTC),
        trips=envelopes,
        invites=invites,
        inbox=inbox_items,
        notifications=notifications,
    )
    full_data = snapshot.model_dump(mode="json")
    etag_payload = {k: v for k, v in full_data.items() if k != "server_time"}
    canonical = json.dumps(etag_payload, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()
    etag = f'W/"{hashlib.sha256(canonical).hexdigest()[:32]}"'

    if _etag_matches(request.headers.get("if-none-match"), etag):
        return Response(status_code=304, headers={"ETag": etag, "Cache-Control": "no-cache"})
    return JSONResponse(full_data, headers={"ETag": etag, "Cache-Control": "no-cache"})


# --- Trips & Reservations --------------------------------------------------------------------


@router.get("/trips/{trip_id}")
async def api_get_trip(me: ApiUser, access: ApiCanView) -> TripEnvelope:
    return await _load_trip_envelope(me, access)


@router.get("/trips/{trip_id}/photo")
async def api_trip_photo(
    trip_id: str, access: ApiCanView, size: Literal["thumb", "card"] | None = None
) -> Response:
    photo = await db.trip_photo(access.owner, trip_id)
    if photo is None:
        raise ApiError(404, "photo not found")
    image, content_type = photo
    if size:
        image, content_type = await asyncio.to_thread(photos.resized, image, photos.SIZES[size]), "image/webp"
    return Response(
        image, media_type=content_type, headers={"Cache-Control": "private, max-age=31536000, immutable"}
    )


@router.post("/trips/{trip_id}/rename")
async def api_rename_trip(
    request: Request, trip_id: str, me: ApiUser, access: ApiCanEdit, client: Client, body: RenameBody
) -> TripEnvelope:
    await _restate_call(
        client,
        user_svc.rename_trip,
        access.owner,
        RenameTrip(trip_id=trip_id, name=body.name),
        idem_key=_idempotency_key(request),
    )
    return await _load_trip_envelope(me, access)


@router.post("/trips/{trip_id}/merge")
async def api_merge_trips(
    request: Request, trip_id: str, me: ApiUser, access: ApiOwns, client: Client, body: MergeBody
) -> TripEnvelope:
    target = await db.trip_access(me.id, body.into)
    if target is None or target.role is not Role.OWNER:
        raise ApiError(404, "trip not found")
    await _restate_call(
        client,
        user_svc.merge_trips,
        access.owner,
        MergeTrips(trip_id=trip_id, into=body.into),
        idem_key=_idempotency_key(request),
    )
    return await _load_trip_envelope(me, target)


@router.delete("/trips/{trip_id}")
async def api_delete_trip(request: Request, trip_id: str, access: ApiOwns, client: Client) -> Response:
    await _restate_call(
        client,
        user_svc.delete_trip,
        access.owner,
        TripRef(trip_id=trip_id),
        idem_key=_idempotency_key(request),
    )
    return Response(status_code=204)


@router.post("/trips/{trip_id}/reservations", status_code=201)
async def api_add_reservation(
    request: Request,
    trip_id: str,
    me: ApiUser,
    access: ApiCanEdit,
    client: Client,
    body: CreateReservationBody,
) -> TripEnvelope:
    fields = ReservationFields.model_validate(body.model_dump(exclude={"reservation_id", "ingest_id"}))
    owns = access.role is Role.OWNER
    req = AddReservation(
        trip_id=trip_id,
        reservation_id=str(body.reservation_id or uuid.uuid4()),
        ingest_id=body.ingest_id if owns else None,
        fields=fields,
        added_by=None if owns else me.id,
    )
    await _restate_call(
        client,
        user_svc.add_reservation,
        access.owner,
        req,
        idem_key=_idempotency_key(request),
    )
    return await _load_trip_envelope(me, access)


@router.patch("/trips/{trip_id}/reservations/{reservation_id}")
async def api_patch_reservation(
    request: Request,
    trip_id: str,
    reservation_id: str,
    me: ApiUser,
    access: ApiCanEdit,
    client: Client,
    body: ReservationPatchBody,
) -> TripEnvelope:
    patch = body.model_dump(mode="json", include=body.model_fields_set)
    await _restate_call(
        client,
        user_svc.patch_reservation,
        access.owner,
        PatchReservation(trip_id=trip_id, reservation_id=reservation_id, patch=patch),
        idem_key=_idempotency_key(request),
    )
    return await _load_trip_envelope(me, access)


@router.delete("/trips/{trip_id}/reservations/{reservation_id}")
async def api_delete_reservation(
    request: Request,
    trip_id: str,
    reservation_id: str,
    me: ApiUser,
    access: ApiCanEdit,
    client: Client,
) -> DeleteReservationResponse:
    still_exists: bool = await _restate_call(
        client,
        user_svc.remove_reservation,
        access.owner,
        RemoveReservation(trip_id=trip_id, reservation_id=reservation_id),
        idem_key=_idempotency_key(request),
    )
    if not still_exists:
        return DeleteReservationResponse(trip_still_exists=False, trip=None)
    t = await db.get_trip(access.owner, access.trip_id)
    if t is None:
        return DeleteReservationResponse(trip_still_exists=False, trip=None)
    return DeleteReservationResponse(trip_still_exists=True, trip=await _build_trip_envelope(me, access, t))


# --- Assistant & Sharing ---------------------------------------------------------------------


@router.post("/trips/{trip_id}/ask", dependencies=[api_per_user(ratelimit.ASK, "ask")])
async def api_ask_trip(
    trip_id: str, me: ApiUser, access: ApiCanView, client: Client, body: AskBody
) -> dict[str, str]:
    req = AskTrip(
        owner=access.owner,
        trip_id=trip_id,
        question=body.question,
        asker=None if access.role is Role.OWNER else me.id,
        viewer=access.role is Role.VIEW,
    )
    try:
        answer: Answer = await client.service_call(assistant_svc.ask, req)
    except restate.HttpError as e:
        if e.status_code in (400, 404, 409):
            raise ApiError(e.status_code, _restate_error_message(e)) from e
        raise
    return {"answer": answer.text}


@router.post("/trips/{trip_id}/members", dependencies=[api_per_user(ratelimit.SHARE_MANAGE, "share")])
async def api_member_invite(access: ApiOwns, body: MemberInviteBody) -> list[sharing.Member]:
    await sharing.invite(access.owner, access.trip_id, body.email[:320], Role(body.role))
    return await sharing.members(access.owner, access.trip_id)


@router.post("/trips/{trip_id}/members/remove")
async def api_member_remove(access: ApiOwns, body: EmailBody) -> list[sharing.Member]:
    await sharing.remove_member(access.owner, access.trip_id, body.email)
    return await sharing.members(access.owner, access.trip_id)


@router.post("/trips/{trip_id}/links", dependencies=[api_per_user(ratelimit.SHARE_MANAGE, "share")])
async def api_link_create(access: ApiOwns, body: LinkCreateBody) -> list[sharing.ShareLink]:
    await sharing.create_link(access.owner, access.trip_id, body.label[:100], expire_after_trip=body.expire)
    return await sharing.links(access.owner, access.trip_id)


@router.delete("/trips/{trip_id}/links/{link_id}")
async def api_link_revoke(link_id: str, access: ApiOwns) -> list[sharing.ShareLink]:
    await sharing.revoke_link(access.owner, access.trip_id, link_id)
    return await sharing.links(access.owner, access.trip_id)


@router.post("/trips/{trip_id}/accept")
async def api_invite_accept(trip_id: str, me: ApiUser) -> TripEnvelope:
    accepted = await sharing.accept(me.id, trip_id)
    access = await db.trip_access(me.id, trip_id)
    if access is None:
        raise ApiError(404, "invite not found" if not accepted else "trip not found")
    return await _load_trip_envelope(me, access)


@router.post("/trips/{trip_id}/decline")
async def api_invite_decline(trip_id: str, me: ApiUser) -> Response:
    await sharing.decline(me.id, trip_id)
    return Response(status_code=204)


@router.post("/trips/{trip_id}/leave")
async def api_member_leave(me: ApiUser, access: ApiCanView) -> Response:
    await sharing.leave(me.id, access.trip_id)
    return Response(status_code=204)


@router.put("/trips/{trip_id}/feed")
async def api_member_feed(me: ApiUser, access: ApiCanView, body: FeedBody) -> dict[str, bool]:
    await sharing.set_in_feed(me.id, access.trip_id, body.shown)
    return {"in_feed": body.shown}


# --- Plans, Inbox, Notifications, Events -----------------------------------------------------


@router.post("/plans", dependencies=[api_per_user(ratelimit.ADD_PLANS, "plans")])
async def api_add_plans(request: Request, me: ApiUser, client: Client) -> Response:
    now = datetime.now(UTC)
    content_type = (request.headers.get("content-type") or "").lower()
    reqs: list[IngestRequest] = []
    upload_id: uuid.UUID

    if content_type.startswith("application/json"):
        try:
            raw_json = await request.json()
            parsed = PlansTextBody.model_validate(raw_json)
        except (ValueError, ValidationError) as e:
            raise ApiError(422, str(e)) from e
        upload_id = parsed.upload_id or uuid.uuid4()
        if parsed.text.strip():
            reqs.append(
                IngestRequest(
                    user=me.id,
                    source="paste",
                    subject=parsed.text.strip().splitlines()[0][:80],
                    data_b64=base64.b64encode(parsed.text.encode()).decode(),
                    received_at=now,
                )
            )
    else:
        form = await request.form()
        raw_uid = form.get("upload_id")
        if isinstance(raw_uid, str) and raw_uid.strip():
            try:
                upload_id = uuid.UUID(raw_uid.strip())
            except ValueError as e:
                raise ApiError(422, "upload_id must be a valid UUID") from e
        else:
            upload_id = uuid.uuid4()

        uploads = [
            f
            for f in (*form.getlist("file"), *form.getlist("files"))
            if isinstance(f, StarletteUploadFile) and f.filename
        ]
        for f in uploads:
            data = await f.read(MAX_UPLOAD + 1)
            if len(data) > MAX_UPLOAD:
                raise ApiError(413, f"{f.filename} is too large")
            reqs.append(
                IngestRequest(
                    user=me.id,
                    source="upload",
                    filename=f.filename,
                    content_type=f.content_type or "application/octet-stream",
                    data_b64=base64.b64encode(data).decode(),
                    received_at=now,
                )
            )
        if not reqs:
            raw_text = form.get("text")
            text = raw_text if isinstance(raw_text, str) else ""
            if text.strip():
                reqs.append(
                    IngestRequest(
                        user=me.id,
                        source="paste",
                        subject=text.strip().splitlines()[0][:80],
                        data_b64=base64.b64encode(text.encode()).decode(),
                        received_at=now,
                    )
                )

    if not reqs:
        raise ApiError(400, "provide at least one file or non-empty text")

    keys: list[str] = []
    for idx, req in enumerate(reqs):
        key = f"ios-{me.id}-{upload_id}-{idx}"
        keys.append(key)
        try:
            # Workflow key itself deduplicates; do not pass idempotency_key.
            await client.workflow_send(ingest_svc.run, key, req)
        except restate.HttpError as e:
            if not _is_duplicate_workflow_error(e):
                raise
        await db.add_inbox_item(me.id, ingest_svc.queued_item(key, req))

    items = await db.inbox_items_by_ids(me.id, keys)
    return JSONResponse([item.model_dump(mode="json") for item in items], status_code=202)


@router.post("/inbox/{ingest_id}/booking")
async def api_inbox_booking(ingest_id: str, me: ApiUser, client: Client) -> Response:
    if not await db.mark_reclassified(me.id, ingest_id):
        raise ApiError(404, "inbox item not found")
    req = ReprocessRequest(
        batch_id=reprocess_svc.OWNER_BATCH,
        ingest_id=ingest_id,
        mode="apply",
        model=settings.llm_model,
        owner_says_travel=True,
    )
    await db.add_reprocess(req, me.id)
    try:
        await client.workflow_send(reprocess_svc.run, req.key, req)
    except restate.HttpError as e:
        if not _is_duplicate_workflow_error(e):
            raise
    items = await db.inbox_items_by_ids(me.id, [ingest_id])
    if items:
        return JSONResponse(items[0].model_dump(mode="json"), status_code=202)
    return JSONResponse({"ingest_id": ingest_id, "status": "queued"}, status_code=202)


@router.post("/notifications/dismiss")
async def api_notifications_dismiss(me: ApiUser, body: DismissNotificationsBody | None = None) -> Response:
    await db.dismiss_notifications(me.id, up_to=body.up_to if body else None)
    return Response(status_code=204)


async def api_events_stream(hub: live.Hub, user_id: str) -> AsyncGenerator[ServerSentEvent]:
    """JSON SSE stream: keeps Hub.subscribe's initial event so reconnects never miss changes."""
    with hub.subscribe(user_id) as ev:
        yield ServerSentEvent(retry=live.RETRY_MS, comment="connected")
        while True:
            await ev.wait()
            await asyncio.sleep(live.SETTLE)
            ev.clear()
            yield ServerSentEvent(event="changed", data={"at": datetime.now(UTC).isoformat()})


@router.get("/events", response_class=EventSourceResponse)
async def api_events(
    me: ApiUser, hub: Annotated[live.Hub, Depends(live_hub)]
) -> AsyncIterable[ServerSentEvent]:
    async for event in api_events_stream(hub, me.id):
        yield event


# --- Account ---------------------------------------------------------------------------------


@router.get("/account")
async def api_account(me: ApiUser) -> dict[str, Any]:
    eval_avail = _eval_sharing_available()
    passkeys_list, senders_list, pending_list, sharing_state = await asyncio.gather(
        auth.passkeys(me.id),
        senders.addresses(me.id),
        senders.pending(me.id),
        db.eval_sharing(me.id) if eval_avail else asyncio.sleep(0, result=None),
    )
    return {
        "email": me.email,
        "inbound_address": settings.inbound_address,
        "passkeys": [p.model_dump(mode="json") for p in passkeys_list],
        "senders": [s.model_dump(mode="json") for s in senders_list],
        "pending_senders": [p.model_dump(mode="json") for p in pending_list],
        "eval_sharing": sharing_state.model_dump(mode="json") if sharing_state else None,
        "eval_sharing_available": eval_avail,
    }


@router.delete("/account/passkeys/{passkey_id}")
async def api_passkey_delete(passkey_id: str, me: ApiUser) -> Response:
    await auth.delete_passkey(me.id, passkey_id)
    return Response(status_code=204)


@router.post("/account/senders", status_code=201)
async def api_sender_add(me: ApiUser, body: EmailBody) -> dict[str, str]:
    try:
        code = await senders.request(me.id, body.email)
    except senders.SenderError as e:
        raise ApiError(400, str(e)) from e
    return {
        "email": db.normalise_email(body.email),
        "code": code,
        "inbound_address": settings.inbound_address,
    }


@router.post("/account/senders/remove")
async def api_sender_remove(me: ApiUser, body: EmailBody) -> Response:
    try:
        await senders.remove(me.id, body.email)
    except senders.SenderError as e:
        raise ApiError(400, str(e)) from e
    return Response(status_code=204)


@router.put("/account/eval-sharing")
async def api_eval_sharing_set(me: ApiUser, client: Client, body: EvalSharingBody) -> dict[str, Any]:
    if not _eval_sharing_available():
        raise ApiError(404, "eval sharing not available")
    await db.set_eval_sharing(me.id, body.share)
    if body.share:
        await client.object_send(eval_share_svc.share_all, me.id, None)
    state = await db.eval_sharing(me.id)
    return {"eval_sharing": state.model_dump(mode="json") if state else None}
