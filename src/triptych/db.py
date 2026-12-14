"""Postgres access: plain SQL (psycopg 3, async) mapped onto the pydantic models.

Postgres is the system of record for trips, reservations, inbox items and notifications. Restate
handlers call the write functions from inside `ctx.run`, so each one must be safe to re-run:
writes are upserts keyed by ids that Restate generated deterministically, and `file_reservations`
detects that it has already been applied.

Every write also announces itself with `pg_notify` on CHANGES, naming the user whose data changed,
so the web app can push fresh pages to that user's open tabs (web/live.py). NOTIFY is delivered on
commit, so a rolled-back or retried step announces nothing it didn't do.
"""

import uuid
from collections.abc import AsyncGenerator, Callable
from contextlib import asynccontextmanager
from datetime import date, datetime, timedelta
from typing import Any, Literal, LiteralString

import restate
from psycopg import AsyncConnection
from psycopg.errors import UniqueViolation
from psycopg.rows import class_row, dict_row
from psycopg.types.json import Jsonb
from psycopg_pool import AsyncConnectionPool
from pydantic import BaseModel, Field, ValidationError

from triptych import enrich, grouping
from triptych.config import settings
from triptych.models import (
    Extraction,
    ExtractionRun,
    InboxItem,
    Kind,
    Notification,
    Photo,
    PhotoChoice,
    RawInput,
    ReprocessRequest,
    Reservation,
    ReservationFields,
    Role,
    SharedTripSummary,
    Trip,
    TripAccess,
    TripSummary,
    is_channel_tunnel_shuttle,
)

_pool: AsyncConnectionPool | None = None


def init(url: str | None = None) -> None:
    """Point the module at a database (tests use a throwaway one). Opened lazily on first use."""
    global _pool
    _pool = AsyncConnectionPool(url or settings.database_url, min_size=1, max_size=5, open=False)


@asynccontextmanager
async def connection() -> AsyncGenerator[AsyncConnection]:
    if _pool is None:
        init()
    assert _pool is not None
    if _pool.closed:
        await _pool.open(wait=True)
    async with _pool.connection() as conn:
        yield conn


async def close() -> None:
    if _pool is not None and not _pool.closed:
        await _pool.close()


# --- change notifications --------------------------------------------------------------------


async def _changed(conn: AsyncConnection, owner: str) -> None:
    """Tell listeners `owner`'s trips, inbox or notifications changed, once this transaction commits,
    and so did everyone any of `owner`'s trips are shared with."""
    await conn.execute(
        """SELECT pg_notify('triptych_changes', u::text) FROM (
               SELECT %(owner)s::uuid AS u
               UNION SELECT m.user_id FROM trip_member m JOIN trip t ON t.id = m.trip_id
               WHERE t.owner = %(owner)s AND m.user_id IS NOT NULL) us""",
        {"owner": owner},
    )


async def notify_changed(conn: AsyncConnection, user_id: str) -> None:
    """Tell listeners `user_id`'s pages changed (an invite came or went), once this transaction commits."""
    await conn.execute("SELECT pg_notify('triptych_changes', %s)", (user_id,))


async def changes(url: str) -> AsyncGenerator[str | None]:
    """The users whose data changed, as writes commit. Yields None first, once listening: anything
    committed before that was missed, so whoever holds stale state should refresh it. Runs on its
    own connection (a LISTEN can't share a pooled one) until that connection fails."""
    async with await AsyncConnection.connect(url, autocommit=True) as conn:
        await conn.execute("LISTEN triptych_changes")
        yield None
        async for n in conn.notifies():
            yield n.payload


# --- shared SQL ------------------------------------------------------------------------------

RESERVATION_COLUMNS = """
    id::text, kind, title, provider, confirmation_code, start_local, start_tz, end_local, end_tz,
    start_location, end_location, address, city, service_number, seat, travelers, notes,
    source_ingest_id, source_run_id::text, edited_fields, country_code, added_by::text
"""

# What a reservation's owner can correct on the trip page (ReservationFields).
EDITABLE = (
    "kind", "title", "provider", "confirmation_code", "start_local", "start_tz", "end_local", "end_tz",
    "start_location", "end_location", "address", "city", "service_number", "seat", "travelers", "notes",
)  # fmt: skip

# Filing a segment that is already there updates it, except for what its owner corrected. (Its
# kind is part of its dedupe key, so filing never changes that.)
UNLESS_EDITED = ",\n".join(
    f"{f} = CASE WHEN '{f}' = ANY(reservation.edited_fields) THEN reservation.{f} ELSE EXCLUDED.{f} END"
    for f in EDITABLE
    if f != "kind"
) + (
    # A city its owner corrected may be in another country than the one extraction gave.
    ",\ncountry_code = CASE WHEN 'city' = ANY(reservation.edited_fields) THEN reservation.country_code"
    " ELSE EXCLUDED.country_code END"
)

# A trip's photo credit (columns named photo_*), from the place_photo row for its place if that has an
# image. The version is the place and when it was fetched, so it changes with the picture. (Finding the
# subject later doesn't change it: that only moves the crop, which the page sets, not the image.)
PHOTO_COLUMNS = """
    CASE WHEN p.image IS NOT NULL THEN left(md5(p.place || p.fetched_at::text), 12) END AS photo_version,
    p.file AS photo_file, p.page_url AS photo_page_url, p.article_url AS photo_article_url,
    p.artist AS photo_artist, p.licence AS photo_licence, p.licence_url AS photo_licence_url,
    p.aspect AS photo_aspect, p.subject AS photo_subject
"""
PHOTO_JOIN = "LEFT JOIN place_photo p ON p.place = t.place"

SUMMARY_SQL = f"""
    SELECT t.id::text AS id, t.name, t.destination,
           min(r.start_local)::date AS start_date,
           max(coalesce(r.end_local, r.start_local))::date AS end_date,
           count(r.id)::int AS reservation_count,
           {PHOTO_COLUMNS}
    FROM trip t JOIN reservation r ON r.trip_id = t.id {PHOTO_JOIN}
"""


def _photo(row: dict[str, Any]) -> Photo | None:
    """Takes the photo_* columns out of `row`, as the trip's photo if it has one."""
    fields = {k.removeprefix("photo_"): row.pop(k) for k in list(row) if k.startswith("photo_")}
    return Photo.model_validate(fields) if fields["version"] else None


def dedupe_key(r: Reservation) -> str:
    """Same segment re-sent (or updated) → same key, so it replaces rather than duplicates."""
    return "|".join(
        (r.kind.value, r.confirmation_code or "", r.service_number or r.title, r.start_date.isoformat())
    )


def new_trip_id(ingest_id: str, n: int) -> str:
    """Deterministic, so a retried filing step creates the same trips."""
    return str(uuid.uuid5(uuid.NAMESPACE_URL, f"triptych:{ingest_id}/{n}"))


async def _summaries(conn: AsyncConnection, owner: str) -> list[TripSummary]:
    async with conn.cursor(row_factory=dict_row) as cur:
        await cur.execute(
            SUMMARY_SQL + " WHERE t.owner = %s GROUP BY t.id, p.place ORDER BY start_date", (owner,)
        )
        return [TripSummary(**row, photo=_photo(row)) for row in await cur.fetchall()]


async def _reservations(conn: AsyncConnection, trip_ids: list[str]) -> list[Reservation]:
    async with conn.cursor(row_factory=class_row(Reservation)) as cur:
        await cur.execute(
            f"""SELECT {RESERVATION_COLUMNS} FROM reservation
                WHERE trip_id = ANY(%s::uuid[]) ORDER BY start_local""",
            (trip_ids,),
        )
        return await cur.fetchall()


async def _upsert_reservation(conn: AsyncConnection, trip_id: str, r: Reservation) -> None:
    await conn.execute(
        f"""
        INSERT INTO reservation (id, trip_id, kind, title, provider, confirmation_code, start_local,
            start_tz, end_local, end_tz, start_location, end_location, address, city, service_number,
            seat, travelers, notes, source_ingest_id, source_run_id, dedupe_key, country_code)
        VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
        ON CONFLICT (trip_id, dedupe_key) DO UPDATE SET
            -- keep the existing id: it keys this segment's scheduled reminders (see reminders.py)
            {UNLESS_EDITED},
            source_ingest_id = EXCLUDED.source_ingest_id, source_run_id = EXCLUDED.source_run_id
        """,
        (
            r.id, trip_id, r.kind.value, r.title, r.provider, r.confirmation_code, r.start_local,
            r.start_tz, r.end_local, r.end_tz, r.start_location, r.end_location, r.address, r.city,
            r.service_number, r.seat, r.travelers, r.notes, r.source_ingest_id, r.source_run_id,
            dedupe_key(r), r.country_code,
        ),
    )  # fmt: skip


async def _merge_trip(conn: AsyncConnection, absorbed: str, into: str) -> None:
    # Segments already present in the surviving trip win; move the rest, then repoint references.
    await conn.execute(
        """DELETE FROM reservation a WHERE a.trip_id = %s AND EXISTS (
               SELECT 1 FROM reservation b WHERE b.trip_id = %s AND b.dedupe_key = a.dedupe_key)""",
        (absorbed, into),
    )
    await conn.execute("UPDATE reservation SET trip_id = %s WHERE trip_id = %s", (into, absorbed))
    await conn.execute("UPDATE notification SET trip_id = %s WHERE trip_id = %s", (into, absorbed))
    # Both trips are the same owner's, so whoever the absorbed one was shared with sees the merged one.
    await conn.execute("UPDATE share_link SET trip_id = %s WHERE trip_id = %s", (into, absorbed))
    # Someone invited to both keeps one invite, with the more generous role.
    same = "(i.email = a.email OR i.user_id = a.user_id)"
    await conn.execute(
        f"""UPDATE trip_member i SET role = 'edit' FROM trip_member a
            WHERE i.trip_id = %s AND a.trip_id = %s AND {same} AND a.role = 'edit'""",
        (into, absorbed),
    )
    await conn.execute(
        f"DELETE FROM trip_member a USING trip_member i WHERE a.trip_id = %s AND i.trip_id = %s AND {same}",
        (absorbed, into),
    )
    await conn.execute("UPDATE trip_member SET trip_id = %s WHERE trip_id = %s", (into, absorbed))
    await conn.execute(
        """UPDATE inbox_item SET trip_ids = array_replace(trip_ids, %s::uuid, %s::uuid)
           WHERE %s::uuid = ANY(trip_ids)""",
        (absorbed, into, absorbed),
    )
    await conn.execute("DELETE FROM trip WHERE id = %s", (absorbed,))


async def _fill_timezones(conn: AsyncConnection, trip_id: str) -> None:
    rs = await _reservations(conn, [trip_id])
    before = [(r.start_tz, r.end_tz) for r in rs]
    enrich.fill_timezones(rs)
    for r, old in zip(rs, before, strict=True):
        if (r.start_tz, r.end_tz) != old:
            await conn.execute(
                "UPDATE reservation SET start_tz = %s, end_tz = %s WHERE id = %s",
                (r.start_tz, r.end_tz, r.id),
            )


async def _retitle(conn: AsyncConnection, trip_id: str) -> None:
    """Refit a trip's destination and photo place, and its name unless its owner has renamed it, to
    everything now in it: what started as "Lisbon" becomes "Lisbon & Porto" once the Porto hotel is
    filed."""
    rs = await _reservations(conn, [trip_id])
    await conn.execute(
        """UPDATE trip SET destination = %s, place = %s,
               name = CASE WHEN name_edited THEN name ELSE %s END
           WHERE id = %s""",
        (grouping.pick_destination(rs), grouping.place_query(rs), grouping.trip_title(rs), trip_id),
    )


# --- users -----------------------------------------------------------------------------------
# A user is an app_user id. Email addresses (and, later, other identities) point at it; everything
# a user owns is keyed by the id, which is what `owner` means throughout.


def normalise_email(email: str) -> str:
    return email.strip().lower()


async def user_for_email(email: str) -> str:
    """The user an address belongs to. A new address gets a new user: invites can name an address
    nobody has yet (and the local SMTP gateway files for any sender). Inbound mail from the internet
    only ever looks addresses up (senders.owner), since that's what says who may file."""
    email = normalise_email(email)
    while True:
        async with connection() as conn:
            cur = await conn.execute("SELECT user_id::text FROM user_email WHERE email = %s", (email,))
            if row := await cur.fetchone():
                return row[0]
            try:
                async with conn.transaction():
                    user_id = str(uuid.uuid4())
                    await conn.execute("INSERT INTO app_user (id) VALUES (%s)", (user_id,))
                    await conn.execute(
                        "INSERT INTO user_email (email, user_id) VALUES (%s, %s)", (email, user_id)
                    )
                    return user_id
            except UniqueViolation:
                continue  # someone else claimed the address first; use theirs


async def primary_email(user_id: str) -> str | None:
    """The address to show for a user: their first one."""
    async with connection() as conn:
        cur = await conn.execute(
            "SELECT email FROM user_email WHERE user_id = %s ORDER BY created_at, email LIMIT 1", (user_id,)
        )
        row = await cur.fetchone()
    return row[0] if row else None


# --- originals (inputs.py) --------------------------------------------------------------------


async def user_keysets(user_id: str) -> tuple[bytes, bytes] | None:
    """A user's encrypted (AEAD, PRF) keysets, if they have any yet."""
    async with connection() as conn:
        cur = await conn.execute(
            "SELECT aead_keyset, prf_keyset FROM user_key WHERE user_id = %s", (user_id,)
        )
        row = await cur.fetchone()
    return (bytes(row[0]), bytes(row[1])) if row else None


async def add_user_keysets(user_id: str, aead_keyset: bytes, prf_keyset: bytes) -> tuple[bytes, bytes]:
    """Store a new user's keysets, unless someone else got there first: returns the ones that stuck."""
    async with connection() as conn, conn.transaction():
        await conn.execute(
            """INSERT INTO user_key (user_id, aead_keyset, prf_keyset) VALUES (%s, %s, %s)
               ON CONFLICT (user_id) DO NOTHING""",
            (user_id, aead_keyset, prf_keyset),
        )
        cur = await conn.execute(
            "SELECT aead_keyset, prf_keyset FROM user_key WHERE user_id = %s", (user_id,)
        )
        row = await cur.fetchone()
    assert row is not None
    return bytes(row[0]), bytes(row[1])


async def add_raw_input(i: RawInput, ingest_id: str) -> None:
    """Record a kept original (the same bytes again are already there) and link the ingest to it."""
    async with connection() as conn, conn.transaction():
        await conn.execute(
            """
            INSERT INTO raw_input (id, owner, sha256, object_key, size, source, content_type, filename,
                received_at)
            VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s)
            ON CONFLICT (owner, sha256) DO NOTHING
            """,
            (i.id, i.owner, i.sha256, i.object_key, i.size, i.source, i.content_type, i.filename,
             i.received_at),
        )  # fmt: skip
        await conn.execute("UPDATE inbox_item SET input_id = %s WHERE ingest_id = %s", (i.id, ingest_id))


async def raw_input(input_id: str) -> RawInput | None:
    async with connection() as conn, conn.cursor(row_factory=class_row(RawInput)) as cur:
        await cur.execute(
            """SELECT id::text, owner::text, sha256, object_key, size, source, content_type, filename,
                      received_at
               FROM raw_input WHERE id = %s""",
            (input_id,),
        )
        return await cur.fetchone()


async def add_extraction_run(run: ExtractionRun) -> None:
    """Record a run, and make it the ingest's current one."""
    output = Jsonb(run.output.model_dump(mode="json")) if run.output is not None else None
    async with connection() as conn, conn.transaction():
        await conn.execute(
            """
            INSERT INTO extraction_run (id, ingest_id, owner, input_id, model, model_digest,
                prompt_version, code_version, params, purpose, output, error, examples)
            VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
            ON CONFLICT (id) DO NOTHING
            """,
            (run.id, run.ingest_id, run.owner, run.input_id, run.model, run.model_digest,
             run.prompt_version, run.code_version, Jsonb(run.params), run.purpose, output, run.error,
             run.examples),
        )  # fmt: skip
        if run.purpose == "ingest":
            await conn.execute(
                "UPDATE inbox_item SET current_run_id = %s WHERE ingest_id = %s", (run.id, run.ingest_id)
            )


# --- the extraction eval set (evalset.py) -----------------------------------------------------


class EvalCase(BaseModel):
    """A shared ingest as the eval set copies it: its original and the run that made its reservations."""

    ingest_id: str
    label: str
    state: str
    input: RawInput
    run: ExtractionRun | None
    reservations: list[Reservation] = Field(default_factory=list)
    """What the owner has from it now, corrections and all."""
    keys: dict[str, str] = Field(default_factory=dict)
    """Their stored dedupe keys, by id (what `pair_up` matches the run's answer with)."""
    dismissals: list[Dismissal] = Field(default_factory=list)
    """The ones the owner deleted."""
    reclassified: bool = False
    """The owner said it's a booking after it was read as "no travel" (mark_reclassified)."""


class EvalSharing(BaseModel):
    since: datetime
    copied: int
    """Ingests of theirs already in the eval bucket."""
    total: int
    """Ingests of theirs with a kept original."""


async def eval_sharing(user_id: str) -> EvalSharing | None:
    """Whether a user shares their originals with the eval set, and how far the copying has got."""
    async with connection() as conn:
        cur = await conn.execute(
            """SELECT s.created_at,
                      (SELECT count(*)::int FROM eval_copy c WHERE c.owner = s.user_id),
                      (SELECT count(*)::int FROM inbox_item i
                       WHERE i.owner = s.user_id AND i.input_id IS NOT NULL)
               FROM eval_share s WHERE s.user_id = %s""",
            (user_id,),
        )
        row = await cur.fetchone()
    return EvalSharing(since=row[0], copied=row[1], total=row[2]) if row else None


async def set_eval_sharing(user_id: str, share: bool) -> None:
    async with connection() as conn:
        if share:
            await conn.execute(
                "INSERT INTO eval_share (user_id) VALUES (%s) ON CONFLICT DO NOTHING", (user_id,)
            )
        else:
            await conn.execute("DELETE FROM eval_share WHERE user_id = %s", (user_id,))


async def eval_case(ingest_id: str) -> EvalCase | None:
    """None unless the ingest has a kept original and its owner shares with the eval set."""
    return await ingest_case(ingest_id, shared=True)


async def ingest_case(ingest_id: str, *, shared: bool = False) -> EvalCase | None:
    """An ingest with a kept original: the original, its current run and what its owner has from
    it now. None without a kept original (or, if `shared`, unless its owner shares with the eval
    set)."""
    async with connection() as conn, conn.cursor(row_factory=dict_row) as cur:
        await cur.execute(
            """
            SELECT i.ingest_id, i.label, i.state, i.reclassified_at IS NOT NULL AS reclassified,
                   ri.id::text AS input_id, ri.owner::text, ri.sha256, ri.object_key, ri.size, ri.source,
                   ri.content_type, ri.filename, ri.received_at,
                   r.id::text AS run_id, r.model, r.model_digest, r.prompt_version, r.code_version,
                   r.params, r.purpose, r.output, r.error
            FROM inbox_item i
            JOIN raw_input ri ON ri.id = i.input_id
            LEFT JOIN extraction_run r ON r.id = i.current_run_id
            WHERE i.ingest_id = %(id)s
              AND (NOT %(shared)s OR EXISTS (SELECT 1 FROM eval_share s WHERE s.user_id = i.owner))
            """,
            {"id": ingest_id, "shared": shared},
        )
        row = await cur.fetchone()
        if row is None:
            return None
        await cur.execute(
            f"""SELECT {RESERVATION_COLUMNS}, dedupe_key FROM reservation
                WHERE trip_id IN (SELECT id FROM trip WHERE owner = %s) AND source_ingest_id = %s
                ORDER BY start_local, id""",
            (row["owner"], ingest_id),
        )
        stored = await cur.fetchall()
        dismissals = await _dismissals(conn, row["owner"], ingest_id)
    kept = RawInput(
        id=row["input_id"],
        owner=row["owner"],
        sha256=row["sha256"],
        object_key=row["object_key"],
        size=row["size"],
        source=row["source"],
        content_type=row["content_type"],
        filename=row["filename"],
        received_at=row["received_at"],
    )
    run = None
    if row["run_id"] is not None:
        run = ExtractionRun(
            id=row["run_id"],
            ingest_id=ingest_id,
            owner=kept.owner,
            input_id=kept.id,
            model=row["model"],
            model_digest=row["model_digest"],
            prompt_version=row["prompt_version"],
            code_version=row["code_version"],
            params=row["params"],
            purpose=row["purpose"],
            output=row["output"],
            error=row["error"],
        )
    return EvalCase(
        ingest_id=ingest_id,
        label=row["label"],
        state=row["state"],
        input=kept,
        run=run,
        reservations=[
            Reservation.model_validate({k: v for k, v in r.items() if k != "dedupe_key"}) for r in stored
        ],
        keys={r["id"]: r["dedupe_key"] for r in stored},
        dismissals=dismissals,
        reclassified=row["reclassified"],
    )


# --- worked examples for extraction (examples.py) ---------------------------------------------


class Example(BaseModel):
    """An ingest whose reservations its owner corrected, as a worked example of reading it."""

    ingest_id: str
    owner: str
    sender_domain: str | None
    subject: str | None
    text: str
    """What the model is given (the parsed document's text)."""
    answer: Extraction
    """The run's answer as its owner corrected it."""
    changes: list[str]
    partial: bool
    """Some corrections couldn't be checked against `text`, so the model's answer was kept there."""
    embedding: list[float] | None = None
    """EMBED_MODEL's vector for the subject and text, when there is one."""


async def save_example(example: Example, settle: timedelta) -> None:
    """Write (or rewrite) an ingest's example, first usable `settle` from now."""
    async with connection() as conn:
        await conn.execute(
            """INSERT INTO extraction_example (ingest_id, owner, sender_domain, subject, text, answer,
                   changes, partial, embedding, live_at)
               VALUES (%(ingest_id)s, %(owner)s, %(sender_domain)s, %(subject)s, %(text)s, %(answer)s,
                   %(changes)s, %(partial)s, %(embedding)s, now() + %(settle)s)
               ON CONFLICT (ingest_id) DO UPDATE SET
                   sender_domain = EXCLUDED.sender_domain, subject = EXCLUDED.subject,
                   text = EXCLUDED.text, answer = EXCLUDED.answer, changes = EXCLUDED.changes,
                   partial = EXCLUDED.partial, embedding = EXCLUDED.embedding, live_at = EXCLUDED.live_at,
                   updated_at = now()""",
            {
                **example.model_dump(exclude={"answer"}),
                "answer": Jsonb(example.answer.model_dump(mode="json")),
                "settle": settle,
            },
        )


async def delete_example(ingest_id: str) -> None:
    async with connection() as conn:
        await conn.execute("DELETE FROM extraction_example WHERE ingest_id = %s", (ingest_id,))


class LiveExample(Example):
    received_at: datetime


async def live_examples(owner: str) -> list[LiveExample]:
    """A user's examples past their settle time, newest first."""
    async with connection() as conn, conn.cursor(row_factory=class_row(LiveExample)) as cur:
        await cur.execute(
            """SELECT e.ingest_id, e.owner::text, sender_domain, subject, text, answer, changes, partial,
                      embedding, i.received_at
               FROM extraction_example e JOIN inbox_item i USING (ingest_id)
               WHERE e.owner = %s AND live_at <= now()
               ORDER BY updated_at DESC, e.ingest_id""",
            (owner,),
        )
        return await cur.fetchall()


async def mark_eval_copied(ingest_id: str, owner: str) -> None:
    async with connection() as conn:
        await conn.execute(
            "INSERT INTO eval_copy (ingest_id, owner) VALUES (%s, %s) ON CONFLICT (ingest_id) DO NOTHING",
            (ingest_id, owner),
        )


async def uncopied_eval_ingests(owner: str) -> list[str]:
    """A sharing user's ingests with a kept original that aren't in the eval bucket yet, oldest first."""
    async with connection() as conn:
        cur = await conn.execute(
            """SELECT i.ingest_id FROM inbox_item i
               JOIN eval_share s ON s.user_id = i.owner
               WHERE i.owner = %s AND i.input_id IS NOT NULL
                 AND NOT EXISTS (SELECT 1 FROM eval_copy c WHERE c.ingest_id = i.ingest_id)
               ORDER BY i.received_at, i.ingest_id""",
            (owner,),
        )
        return [r[0] for r in await cur.fetchall()]


# --- writes (called from Restate handlers inside ctx.run) -------------------------------------


class FiledReservation(BaseModel):
    trip_id: str
    reservation: Reservation


class Filed(BaseModel):
    trip_ids: list[str]
    reservations: list[FiledReservation]
    """Every reservation in the touched trips, as stored. Not just the new ones: filing can fill in
    the timezone of an earlier segment (hotel first, flight later), making its reminder possible."""


class Dismissal(BaseModel):
    """A reservation the user deleted, as the ingest it came from described it."""

    dedupe_key: str
    kind: str
    confirmation_code: str | None
    start_date: date
    city: str | None


def dismissed(r: Reservation, d: Dismissal) -> bool:
    """Whether `r`, from the same ingest as `d`, is the reservation the user deleted. A re-extraction
    can word a segment differently, so after the exact key, the same booking code on the same day,
    then the same kind of thing on the same day in the same city, count as the same."""
    if dedupe_key(r) == d.dedupe_key:
        return True
    if r.kind.value != d.kind or r.start_date != d.start_date:
        return False
    if r.confirmation_code and r.confirmation_code == d.confirmation_code:
        return True
    return bool(r.city) and r.city == d.city


# Records what's about to be deleted (the reservations matching the WHERE clause that follows).
DISMISS = """
    INSERT INTO dismissed_reservation (owner, ingest_id, dedupe_key, kind, confirmation_code,
        start_date, city)
    SELECT t.owner, r.source_ingest_id, r.dedupe_key, r.kind, r.confirmation_code, r.start_local::date,
           r.city
    FROM reservation r JOIN trip t ON t.id = r.trip_id
    WHERE r.source_ingest_id IS NOT NULL AND t.owner = %s
"""


async def _file(
    conn: AsyncConnection, owner: str, trip_key: str, reservations: list[Reservation]
) -> list[str]:
    """Put new reservations into trips (existing ones, or new ones named by `trip_key`)."""
    counter = iter(range(len(reservations) + 1))
    buckets = grouping.assign(
        reservations, await _summaries(conn, owner), lambda: new_trip_id(trip_key, next(counter))
    )
    for b in buckets:
        for absorbed in b.absorbed:
            await _merge_trip(conn, absorbed, b.trip_id)
        if b.is_new:
            await conn.execute(
                "INSERT INTO trip (id, owner, name, destination) VALUES (%s, %s, %s, %s)",
                (b.trip_id, owner, grouping.trip_title(b.reservations), b.destination),
            )
        for r in b.reservations:
            await _upsert_reservation(conn, b.trip_id, r)
        await _fill_timezones(conn, b.trip_id)
        await _retitle(conn, b.trip_id)
    return [b.trip_id for b in buckets]


async def _dismissals(conn: AsyncConnection, owner: str, ingest_id: str) -> list[Dismissal]:
    async with conn.cursor(row_factory=class_row(Dismissal)) as cur:
        await cur.execute(
            """SELECT dedupe_key, kind, confirmation_code, start_date, city
               FROM dismissed_reservation WHERE owner = %s AND ingest_id = %s""",
            (owner, ingest_id),
        )
        return await cur.fetchall()


async def _stored(conn: AsyncConnection, trip_ids: list[str]) -> Filed:
    return Filed(
        trip_ids=trip_ids,
        reservations=[
            FiledReservation(trip_id=tid, reservation=r)
            for tid in trip_ids
            for r in await _reservations(conn, [tid])
        ],
    )


async def file_reservations(owner: str, ingest_id: str, reservations: list[Reservation]) -> Filed:
    async with connection() as conn, conn.transaction():
        await conn.execute("SELECT 1 FROM trip WHERE owner = %s FOR UPDATE", (owner,))
        gone = await _dismissals(conn, owner, ingest_id)
        reservations = [r for r in reservations if not any(dismissed(r, d) for d in gone)]
        ids = [r.id for r in reservations]

        cur = await conn.execute(
            "SELECT DISTINCT trip_id::text FROM reservation WHERE id = ANY(%s::uuid[])", (ids,)
        )
        already = [row[0] for row in await cur.fetchall()]
        if not already and reservations:
            already = await _file(conn, owner, ingest_id, reservations)
            await _changed(conn, owner)
        return await _stored(conn, already)


# --- reprocessing (services/reprocess.py) ----------------------------------------------------
# A new extraction of an ingest proposes; what the user did wins. Its reservations are matched to
# the ones the ingest already produced, matches are updated in place (keeping their ids, which key
# their reminders), new ones are filed, and nothing is ever deleted: a reservation the new run
# doesn't mention is only reported. Deleted ones (dismissed_reservation) stay deleted.


def _shown(value: object) -> str | None:
    if value is None:
        return None
    if isinstance(value, datetime):
        return value.isoformat(sep=" ", timespec="minutes")
    if isinstance(value, list):
        return ", ".join(map(str, value))
    return str(value)


class FieldChange(BaseModel):
    field: str
    old: str | None
    new: str | None


class Change(BaseModel):
    id: str
    title: str
    fields: list[FieldChange]


class Skipped(BaseModel):
    reservation: Reservation
    reason: Literal["dismissed", "duplicate"]
    """dismissed: the user deleted it. duplicate: the same segment is already filed (from another
    ingest, or twice in this run)."""


class Reconciliation(BaseModel):
    """What a run would do to an ingest's reservations."""

    updated: list[Reservation] = Field(default_factory=list)
    """Every matched reservation as the run has it, under the id of the one it matches."""
    changes: list[Change] = Field(default_factory=list)
    unchanged: int = 0
    added: list[Reservation] = Field(default_factory=list)
    skipped: list[Skipped] = Field(default_factory=list)
    missing: list[Reservation] = Field(default_factory=list)
    """The ingest's reservations the run didn't produce. Kept."""


def _as_dismissal(r: Reservation) -> Dismissal:
    return Dismissal(
        dedupe_key=dedupe_key(r), kind=r.kind.value, confirmation_code=r.confirmation_code,
        start_date=r.start_date, city=r.city,
    )  # fmt: skip


def reclassified(c: Reservation, e: Reservation) -> bool:
    """Whether `c` is `e` called something else: the same departure to the minute, with no booking
    code that says otherwise. A newer run can know a kind the old one didn't (a ferry that was
    filed as `other`), and should change it rather than file the segment twice."""
    if c.kind == e.kind or c.start_local != e.start_local:
        return False
    return not (c.confirmation_code and e.confirmation_code) or c.confirmation_code == e.confirmation_code


def pair_up(
    current: list[Reservation], candidates: list[Reservation], keys: dict[str, str]
) -> dict[int, Reservation]:
    """Which of the `current` reservations each of a run's `candidates` (by index) is, one to one:
    the exact key first, then the looser rules `dismissed` uses, then the same departure under
    another kind (`reclassified`). `keys` are the current ones' stored dedupe keys, which are what
    their extraction said even where the owner has corrected them since."""
    free = list(current)
    match: dict[int, Reservation] = {}

    def pair(same: Callable[[Reservation, Reservation], bool]) -> None:
        for i, c in enumerate(candidates):
            if i in match:
                continue
            if (e := next((e for e in free if same(c, e)), None)) is not None:
                match[i] = e
                free.remove(e)

    pair(lambda c, e: dedupe_key(c) in (keys.get(e.id), dedupe_key(e)))
    pair(lambda c, e: dismissed(c, _as_dismissal(e)))
    pair(reclassified)
    return match


def reconcile(
    current: list[Reservation],
    candidates: list[Reservation],
    gone: list[Dismissal],
    taken: set[str],
    keys: dict[str, str] | None = None,
) -> Reconciliation:
    """Match a run's reservations (`candidates`) to the ingest's `current` ones (`pair_up`, which
    `keys` is for). `taken` is the dedupe key of every reservation the user has. A match keeps every
    field its owner corrected."""
    match = pair_up(current, candidates, keys or {})
    paired = {e.id for e in match.values()}
    out = Reconciliation(missing=[e for e in current if e.id not in paired])
    taken = taken | {dedupe_key(candidates[i]) for i in match}
    for i, c in enumerate(candidates):
        if (e := match.get(i)) is not None:
            # Timezones are often inferred after extraction (from the trip's other segments), so a
            # run that doesn't name one leaves the known one.
            u = c.model_copy(
                update={
                    "id": e.id,
                    "start_tz": c.start_tz or e.start_tz,
                    "end_tz": c.end_tz or e.end_tz,
                    **{f: getattr(e, f) for f in e.edited_fields},
                    "edited_fields": e.edited_fields,
                }
            )
            out.updated.append(u)
            fields = [
                FieldChange(field=f, old=_shown(getattr(e, f)), new=_shown(getattr(u, f)))
                for f in EDITABLE  # all but what the owner corrected, which `u` keeps
                if getattr(e, f) != getattr(u, f)
            ]
            if fields:
                out.changes.append(Change(id=e.id, title=e.title, fields=fields))
            else:
                out.unchanged += 1
        elif any(dismissed(c, d) for d in gone):
            out.skipped.append(Skipped(reservation=c, reason="dismissed"))
        elif dedupe_key(c) in taken:
            out.skipped.append(Skipped(reservation=c, reason="duplicate"))
        else:
            out.added.append(c)
            taken.add(dedupe_key(c))
    return out


async def _reconciliation(
    conn: AsyncConnection, owner: str, ingest_id: str, candidates: list[Reservation]
) -> Reconciliation:
    async with conn.cursor(row_factory=class_row(Reservation)) as cur:
        await cur.execute(
            f"""SELECT {RESERVATION_COLUMNS} FROM reservation
                WHERE trip_id IN (SELECT id FROM trip WHERE owner = %s) AND source_ingest_id = %s
                ORDER BY start_local""",
            (owner, ingest_id),
        )
        current = await cur.fetchall()
    cur = await conn.execute(
        """SELECT id::text, dedupe_key, source_ingest_id FROM reservation
           WHERE trip_id IN (SELECT id FROM trip WHERE owner = %s)""",
        (owner,),
    )
    rows = await cur.fetchall()
    keys = {rid: key for rid, key, ingest in rows if ingest == ingest_id}
    taken = {key for _, key, _ in rows}
    return reconcile(current, candidates, await _dismissals(conn, owner, ingest_id), taken, keys)


async def preview_reprocess(owner: str, ingest_id: str, candidates: list[Reservation]) -> Reconciliation:
    async with connection() as conn:
        return await _reconciliation(conn, owner, ingest_id, candidates)


class Reprocessed(BaseModel):
    reconciliation: Reconciliation
    filed: Filed
    """The touched trips, for reminders and photos."""


async def apply_reprocess(
    owner: str, ingest_id: str, run_id: str, candidates: list[Reservation]
) -> Reprocessed:
    """Make `run_id` the ingest's current run. Safe to re-run: a second pass matches everything the
    first one filed."""
    async with connection() as conn, conn.transaction():
        await conn.execute("SELECT 1 FROM trip WHERE owner = %s FOR UPDATE", (owner,))
        rec = await _reconciliation(conn, owner, ingest_id, candidates)
        touched: list[str] = []
        for u in rec.updated:
            # Skipped if the new key would clash with another segment of the same trip.
            cur = await conn.execute(
                """
                UPDATE reservation a SET kind = %s, title = %s, provider = %s, confirmation_code = %s,
                    start_local = %s, start_tz = %s, end_local = %s, end_tz = %s,
                    start_location = %s, end_location = %s, address = %s, city = %s,
                    service_number = %s, seat = %s, travelers = %s, notes = %s, source_run_id = %s,
                    country_code = CASE WHEN 'city' = ANY(a.edited_fields) THEN a.country_code ELSE %s END,
                    -- A corrected one keeps the key its owner's edits were made against.
                    dedupe_key = CASE WHEN a.edited_fields = '{}' THEN %s ELSE a.dedupe_key END
                WHERE a.id = %s AND (a.edited_fields <> '{}' OR NOT EXISTS (SELECT 1 FROM reservation b
                    WHERE b.trip_id = a.trip_id AND b.dedupe_key = %s AND b.id <> a.id))
                RETURNING trip_id::text
                """,
                (u.kind.value, u.title, u.provider, u.confirmation_code, u.start_local, u.start_tz,
                 u.end_local, u.end_tz, u.start_location, u.end_location, u.address, u.city, u.service_number,
                 u.seat, u.travelers, u.notes, run_id, u.country_code, dedupe_key(u), u.id,
                 dedupe_key(u)),
            )  # fmt: skip
            if (row := await cur.fetchone()) is not None and row[0] not in touched:
                touched.append(row[0])
        for tid in touched:
            await _fill_timezones(conn, tid)
            await _retitle(conn, tid)
        if rec.added:
            for tid in await _file(conn, owner, f"{ingest_id}@{run_id}", rec.added):
                if tid not in touched:
                    touched.append(tid)
        await conn.execute(
            """
            WITH mine AS (
                SELECT DISTINCT r.trip_id FROM reservation r JOIN trip t ON t.id = r.trip_id
                WHERE t.owner = %(owner)s AND r.source_ingest_id = %(ingest)s
            )
            UPDATE inbox_item SET current_run_id = %(run)s,
                trip_ids = ARRAY(SELECT trip_id FROM mine),
                message = CASE WHEN state <> 'done' AND EXISTS (SELECT 1 FROM mine)
                                   THEN CASE WHEN reclassified_at IS NULL THEN 'Filed when reprocessed.'
                                             ELSE 'Read again as a booking.' END
                               WHEN state = 'no_travel' AND reclassified_at IS NOT NULL
                                   THEN 'Read again as a booking, but still no reservations found.'
                               ELSE message END,
                state = CASE WHEN EXISTS (SELECT 1 FROM mine) THEN 'done' ELSE state END
            WHERE ingest_id = %(ingest)s AND owner = %(owner)s
            """,
            {"owner": owner, "ingest": ingest_id, "run": run_id},
        )
        await _changed(conn, owner)
        return Reprocessed(reconciliation=rec, filed=await _stored(conn, touched))


class ReprocessTarget(BaseModel):
    owner: str
    input_id: str | None
    received_at: datetime


async def reprocess_target(ingest_id: str) -> ReprocessTarget:
    async with connection() as conn, conn.cursor(row_factory=class_row(ReprocessTarget)) as cur:
        await cur.execute(
            "SELECT owner::text, input_id::text, received_at FROM inbox_item WHERE ingest_id = %s",
            (ingest_id,),
        )
        target = await cur.fetchone()
    if target is None:
        raise restate.TerminalError(f"no ingest {ingest_id}", status_code=404)
    return target


async def run_output(run_id: str) -> Extraction:
    async with connection() as conn:
        cur = await conn.execute("SELECT output FROM extraction_run WHERE id = %s", (run_id,))
        row = await cur.fetchone()
    if row is None or row[0] is None:
        raise restate.TerminalError(f"run {run_id} has no output to re-derive from", status_code=404)
    return Extraction.model_validate(row[0])


async def add_reprocess(req: ReprocessRequest, owner: str) -> None:
    async with connection() as conn:
        await conn.execute(
            """INSERT INTO reprocess (id, batch_id, ingest_id, owner, mode, model, from_run_id)
               VALUES (%s, %s, %s, %s, %s, %s, %s) ON CONFLICT (id) DO NOTHING""",
            (req.key, req.batch_id, req.ingest_id, owner, req.mode, req.model, req.from_run_id),
        )


async def finish_reprocess(
    key: str, run_id: str | None, rec: Reconciliation | None, error: str | None
) -> None:
    diff = Jsonb(rec.model_dump(mode="json", exclude={"updated"})) if rec is not None else None
    async with connection() as conn:
        await conn.execute(
            """UPDATE reprocess SET run_id = %s, diff = %s, error = %s, finished_at = now(),
                   state = CASE WHEN %s::text IS NULL THEN 'done' ELSE 'failed' END
               WHERE id = %s""",
            (run_id, diff, error, error, key),
        )


async def _owned(conn: AsyncConnection, owner: str, trip_id: str) -> None:
    cur = await conn.execute("SELECT 1 FROM trip WHERE id = %s AND owner = %s FOR UPDATE", (trip_id, owner))
    if await cur.fetchone() is None:
        raise restate.TerminalError("trip not found", status_code=404)


class Removed(BaseModel):
    trip_exists: bool
    """False when the trip went with its last reservation."""
    ingest_id: str | None
    """Where the reservation came from (None for one already gone)."""


async def remove_reservation(owner: str, trip_id: str, reservation_id: str) -> Removed:
    async with connection() as conn, conn.transaction():
        await _owned(conn, owner, trip_id)
        await conn.execute(
            DISMISS + " AND r.id = %s AND r.trip_id = %s ON CONFLICT DO NOTHING",
            (owner, reservation_id, trip_id),
        )
        cur = await conn.execute(
            "DELETE FROM reservation WHERE id = %s AND trip_id = %s RETURNING source_ingest_id",
            (reservation_id, trip_id),
        )
        gone = await cur.fetchone()
        ingest_id = gone[0] if gone else None
        await _changed(conn, owner)
        cur = await conn.execute("SELECT 1 FROM reservation WHERE trip_id = %s LIMIT 1", (trip_id,))
        if await cur.fetchone() is None:
            await conn.execute("DELETE FROM trip WHERE id = %s", (trip_id,))
            return Removed(trip_exists=False, ingest_id=ingest_id)
        await _retitle(conn, trip_id)
        return Removed(trip_exists=True, ingest_id=ingest_id)


async def rename_trip(owner: str, trip_id: str, name: str) -> None:
    async with connection() as conn, conn.transaction():
        await _owned(conn, owner, trip_id)
        if name.strip():
            await conn.execute(
                "UPDATE trip SET name = %s, name_edited = true WHERE id = %s", (name.strip(), trip_id)
            )
            await _changed(conn, owner)


async def merge_trips(owner: str, trip_id: str, into: str) -> None:
    """Move everything in `trip_id` into `into` and delete it: the owner dropped one trip on another.
    `into` keeps its id and its name if its owner renamed it, else takes the other's name if that
    was renamed, else is retitled for everything now in it.

    Nothing needs remembering for the merge to last. Filing never moves a filed reservation, and
    reprocessing updates them in place, so they stay in `into`; and new bookings in or near either
    trip's dates overlap the merged one, so they're filed into it too.

    Safe to re-run: once `trip_id` is gone there's nothing to merge."""
    if trip_id == into:
        raise restate.TerminalError("can't merge a trip into itself", status_code=400)
    async with connection() as conn, conn.transaction():
        await _owned(conn, owner, into)
        cur = await conn.execute(
            "SELECT 1 FROM trip WHERE id = %s AND owner = %s FOR UPDATE", (trip_id, owner)
        )
        if await cur.fetchone() is None:
            return
        await conn.execute(
            """UPDATE trip t SET name = s.name, name_edited = true FROM trip s
               WHERE t.id = %s AND s.id = %s AND s.name_edited AND NOT t.name_edited""",
            (into, trip_id),
        )
        await _merge_trip(conn, trip_id, into)
        await _fill_timezones(conn, into)
        await _retitle(conn, into)
        await _changed(conn, owner)


async def edit_reservation(
    owner: str, trip_id: str, reservation_id: str, fields: ReservationFields
) -> Filed | None:
    """Correct a reservation. Every field that changes is marked as the owner's, so filing and
    reprocessing leave it be. Returns the trip as stored (a new time means new reminders), or None
    if nothing changed."""
    async with connection() as conn, conn.transaction():
        await _owned(conn, owner, trip_id)
        async with conn.cursor(row_factory=class_row(Reservation)) as cur:
            await cur.execute(
                f"SELECT {RESERVATION_COLUMNS} FROM reservation WHERE id = %s AND trip_id = %s",
                (reservation_id, trip_id),
            )
            r = await cur.fetchone()
        if r is None:
            raise restate.TerminalError("reservation not found", status_code=404)
        changed: list[LiteralString] = [f for f in EDITABLE if getattr(fields, f) != getattr(r, f)]
        if not changed:
            return None
        values = fields.model_dump(include=set(changed))
        if "kind" in values:
            values["kind"] = fields.kind.value
        setting: list[LiteralString] = list(changed)
        if "city" in changed:
            # Extraction's country was the old city's; the trip page doesn't ask for one.
            setting.append("country_code")
            values["country_code"] = None
        await conn.execute(
            f"""UPDATE reservation SET {", ".join(f"{f} = %({f})s" for f in setting)},
                    edited_fields = %(edited)s
                WHERE id = %(id)s""",
            {**values, "edited": sorted({*r.edited_fields, *changed}), "id": reservation_id},
        )
        await _fill_timezones(conn, trip_id)
        await _retitle(conn, trip_id)
        await _changed(conn, owner)
        return await _stored(conn, [trip_id])


def _apply_reservation_patch(
    current: Reservation, patch: dict[str, Any]
) -> tuple[ReservationFields, list[LiteralString]]:
    """Merge only explicitly-provided `patch` fields onto `current`, validate the merged row, and
    return `(merged_fields, changed_field_names)`. Raises `restate.TerminalError(400)` on invalid
    field names, values, timezones, or end < start."""
    unknown = set(patch) - set(EDITABLE)
    if unknown:
        raise restate.TerminalError(
            f"unknown reservation fields: {', '.join(sorted(unknown))}", status_code=400
        )

    merged: dict[str, Any] = current.model_dump(include=set(EDITABLE))
    for key, val in patch.items():
        if key == "travelers":
            if val is None:
                merged[key] = []
            elif isinstance(val, list):
                merged[key] = [str(item).strip() for item in val if str(item).strip()]
            else:
                raise restate.TerminalError("travelers must be a list of strings", status_code=400)
        elif key in ("kind", "start_local"):
            if val is None:
                raise restate.TerminalError(f"{key} cannot be null", status_code=400)
            merged[key] = val
        elif key == "title":
            if not isinstance(val, str) or not val.strip():
                raise restate.TerminalError("title cannot be blank", status_code=400)
            merged[key] = val.strip()
        elif isinstance(val, str):
            merged[key] = val.strip() or None
        else:
            merged[key] = val

    try:
        fields = ReservationFields.model_validate(merged)
    except ValidationError as e:
        raise restate.TerminalError(str(e.errors()[0]["msg"]), status_code=400) from e

    for tz_field in ("start_tz", "end_tz"):
        tz_val = getattr(fields, tz_field)
        if tz_val is not None and enrich.valid_tz(tz_val) is None:
            raise restate.TerminalError(
                f"{tz_val} isn't a timezone we know, like Europe/Lisbon", status_code=400
            )

    if fields.end_local is not None:
        start_dt: datetime | None = fields.start_local
        end_dt: datetime | None = fields.end_local
        if fields.start_tz and fields.end_tz:
            start_dt = enrich.to_utc(fields.start_local, fields.start_tz)
            end_dt = enrich.to_utc(fields.end_local, fields.end_tz)
        elif fields.start_tz or fields.end_tz:
            start_dt = end_dt = None
        if start_dt is not None and end_dt is not None and end_dt < start_dt:
            raise restate.TerminalError("it ends before it starts", status_code=400)

    changed: list[LiteralString] = [
        f for f in EDITABLE if f in patch and getattr(fields, f) != getattr(current, f)
    ]
    return fields, changed


async def patch_reservation(
    owner: str, trip_id: str, reservation_id: str, patch: dict[str, Any]
) -> Filed | None:
    """Partially update a reservation, merging only fields present in `patch` onto the stored row
    and adding only actually changed fields to `edited_fields`."""
    async with connection() as conn, conn.transaction():
        await _owned(conn, owner, trip_id)
        async with conn.cursor(row_factory=class_row(Reservation)) as cur:
            await cur.execute(
                f"SELECT {RESERVATION_COLUMNS} FROM reservation WHERE id = %s AND trip_id = %s",
                (reservation_id, trip_id),
            )
            r = await cur.fetchone()
        if r is None:
            raise restate.TerminalError("reservation not found", status_code=404)
        fields, changed = _apply_reservation_patch(r, patch)
        if not changed:
            return None
        values = fields.model_dump(include=set(changed))
        if "kind" in values:
            values["kind"] = fields.kind.value
        setting: list[LiteralString] = list(changed)
        if "city" in changed:
            setting.append("country_code")
            values["country_code"] = None
        await conn.execute(
            f"""UPDATE reservation SET {", ".join(f"{f} = %({f})s" for f in setting)},
                    edited_fields = %(edited)s
                WHERE id = %(id)s""",
            {**values, "edited": sorted({*r.edited_fields, *changed}), "id": reservation_id},
        )
        await _fill_timezones(conn, trip_id)
        await _retitle(conn, trip_id)
        await _changed(conn, owner)
        return await _stored(conn, [trip_id])


async def add_reservation(
    owner: str,
    trip_id: str,
    reservation_id: str,
    ingest_id: str | None,
    fields: ReservationFields,
    added_by: str | None = None,
) -> Filed:
    """One the owner adds by hand, from the ingest (an email of theirs) it was in, if they say. Its
    fields are all theirs, so a reprocess that finds it later leaves it as they set it, and their
    ingest's answer gains it (corrections.find): a correction like an edit. Returns the trip as
    stored, for its reminders. `added_by` is the editor adding it, if not the owner."""
    set_by_owner = [f for f in EDITABLE if getattr(fields, f) not in (None, [], "")]
    r = Reservation(
        **fields.model_dump(), id=reservation_id, source_ingest_id=ingest_id, edited_fields=set_by_owner
    )
    async with connection() as conn, conn.transaction():
        await _owned(conn, owner, trip_id)
        if ingest_id is not None:
            cur = await conn.execute(
                "SELECT 1 FROM inbox_item WHERE ingest_id = %s AND owner = %s", (ingest_id, owner)
            )
            if await cur.fetchone() is None:
                raise restate.TerminalError("ingest not found", status_code=404)
        cur = await conn.execute(
            """
            INSERT INTO reservation (id, trip_id, kind, title, provider, confirmation_code, start_local,
                start_tz, end_local, end_tz, start_location, end_location, address, city, service_number,
                seat, travelers, notes, source_ingest_id, dedupe_key, edited_fields, added_by)
            VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
            ON CONFLICT DO NOTHING
            """,
            (
                r.id, trip_id, r.kind.value, r.title, r.provider, r.confirmation_code, r.start_local,
                r.start_tz, r.end_local, r.end_tz, r.start_location, r.end_location, r.address, r.city,
                r.service_number, r.seat, r.travelers, r.notes, ingest_id, dedupe_key(r), r.edited_fields,
                added_by,
            ),
        )  # fmt: skip
        if cur.rowcount == 0:
            # Its id is the request's, so this is Restate retrying a write that went through, unless
            # the trip has the same booking already.
            cur = await conn.execute("SELECT 1 FROM reservation WHERE id = %s", (r.id,))
            if await cur.fetchone() is None:
                raise restate.TerminalError("that's already in this trip", status_code=409)
        if ingest_id is not None:
            await conn.execute(
                """UPDATE inbox_item SET trip_ids = array_append(trip_ids, %(trip)s::uuid)
                   WHERE ingest_id = %(ingest)s AND NOT %(trip)s::uuid = ANY(trip_ids)""",
                {"trip": trip_id, "ingest": ingest_id},
            )
        await _fill_timezones(conn, trip_id)
        await _retitle(conn, trip_id)
        await _changed(conn, owner)
        return await _stored(conn, [trip_id])


class TripSource(BaseModel):
    ingest_id: str
    label: str


async def trip_sources(owner: str, trip_id: str) -> list[TripSource]:
    """The ingests the trip's reservations came from, most recent first: where one added by hand
    may have been missed."""
    async with connection() as conn, conn.cursor(row_factory=class_row(TripSource)) as cur:
        await cur.execute(
            """SELECT i.ingest_id, i.label FROM inbox_item i
               WHERE i.owner = %(owner)s AND EXISTS (
                   SELECT 1 FROM reservation r JOIN trip t ON t.id = r.trip_id
                   WHERE r.source_ingest_id = i.ingest_id AND t.id = %(trip)s AND t.owner = %(owner)s)
               ORDER BY i.received_at DESC""",
            {"owner": owner, "trip": trip_id},
        )
        return await cur.fetchall()


async def delete_trip(owner: str, trip_id: str) -> None:
    async with connection() as conn, conn.transaction():
        await conn.execute(DISMISS + " AND r.trip_id = %s ON CONFLICT DO NOTHING", (owner, trip_id))
        await conn.execute("DELETE FROM trip WHERE id = %s AND owner = %s", (trip_id, owner))
        await _changed(conn, owner)


async def upsert_inbox(owner: str, item: InboxItem) -> None:
    async with connection() as conn, conn.transaction():
        await conn.execute(
            """
            INSERT INTO inbox_item (ingest_id, owner, source, label, received_at, state, message, trip_ids)
            VALUES (%s, %s, %s, %s, %s, %s, %s, %s::uuid[])
            ON CONFLICT (ingest_id) DO UPDATE SET label = EXCLUDED.label, state = EXCLUDED.state,
                message = EXCLUDED.message, trip_ids = EXCLUDED.trip_ids
            """,
            (item.ingest_id, owner, item.source, item.label, item.received_at, item.state, item.message,
             item.trip_ids),
        )  # fmt: skip
        await _changed(conn, owner)


async def add_inbox_item(owner: str, item: InboxItem) -> None:
    """The row for an ingest that was only just started, unless the workflow got there first."""
    async with connection() as conn, conn.transaction():
        cur = await conn.execute(
            """
            INSERT INTO inbox_item (ingest_id, owner, source, label, received_at, state, message, trip_ids)
            VALUES (%s, %s, %s, %s, %s, %s, %s, %s::uuid[])
            ON CONFLICT (ingest_id) DO NOTHING
            """,
            (item.ingest_id, owner, item.source, item.label, item.received_at, item.state, item.message,
             item.trip_ids),
        )  # fmt: skip
        if cur.rowcount:
            await _changed(conn, owner)


async def add_notification(owner: str, n: Notification) -> None:
    async with connection() as conn, conn.transaction():
        await conn.execute(
            """INSERT INTO notification (id, owner, at, trip_id, text) VALUES (%s, %s, %s, %s, %s)
               ON CONFLICT (id) DO NOTHING""",
            (n.id, owner, n.at, n.trip_id, n.text),
        )
        await _changed(conn, owner)


async def dismiss_notifications(owner: str, up_to: datetime | None = None) -> None:
    async with connection() as conn, conn.transaction():
        if up_to is not None:
            # Postgres stores microsecond timestamps while mobile JSON/Date round-trips can
            # truncate or drift by up to 1 ms via IEEE-754 float conversion.
            await conn.execute(
                """DELETE FROM notification
                   WHERE owner = %s
                     AND date_trunc('milliseconds', at)
                         <= date_trunc('milliseconds', %s) + interval '1 millisecond'""",
                (owner, up_to),
            )
        else:
            await conn.execute("DELETE FROM notification WHERE owner = %s", (owner,))
        await _changed(conn, owner)


async def places_needing_photos(trip_ids: list[str] | None = None) -> list[str]:
    """The places of these trips (all trips if None) that haven't been looked up yet, or whose
    photo's subject hasn't been found yet."""
    async with connection() as conn:
        cur = await conn.execute(
            """SELECT DISTINCT t.place FROM trip t LEFT JOIN place_photo p ON p.place = t.place
               WHERE t.place IS NOT NULL AND (%(ids)s::uuid[] IS NULL OR t.id = ANY(%(ids)s::uuid[]))
                 AND (p.place IS NULL OR (p.image IS NOT NULL AND NOT p.subject_checked))""",
            {"ids": trip_ids},
        )
        return [row[0] for row in await cur.fetchall()]


class PhotoState(BaseModel):
    looked_up: bool = False
    """Whether there's a row: a photo, or a note that there's none."""
    needs_subject: bool = False


async def place_photo_state(place: str) -> PhotoState:
    async with connection() as conn:
        cur = await conn.execute(
            "SELECT image IS NOT NULL AND NOT subject_checked FROM place_photo WHERE place = %s", (place,)
        )
        row = await cur.fetchone()
    return PhotoState(looked_up=True, needs_subject=row[0]) if row else PhotoState()


async def place_photo_image(place: str) -> bytes | None:
    async with connection() as conn:
        cur = await conn.execute("SELECT image FROM place_photo WHERE place = %s", (place,))
        row = await cur.fetchone()
    return bytes(row[0]) if row and row[0] is not None else None


async def _photo_changed(conn: AsyncConnection, place: str) -> None:
    cur = await conn.execute("SELECT DISTINCT owner::text FROM trip WHERE place = %s", (place,))
    for (owner,) in await cur.fetchall():
        await _changed(conn, owner)


async def save_place_photo(
    place: str,
    choice: PhotoChoice | None,
    image: bytes | None,
    content_type: str | None,
    aspect: float | None = None,
) -> None:
    """Record a place's photo, or with no image that there's none to be had. Its subject is found
    afterwards (save_photo_subject)."""
    if image is None:
        choice = None
    async with connection() as conn, conn.transaction():
        await conn.execute(
            """
            INSERT INTO place_photo (place, image, content_type, file, page_url, article_url, artist,
                licence, licence_url, aspect)
            VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
            ON CONFLICT (place) DO UPDATE SET image = EXCLUDED.image,
                content_type = EXCLUDED.content_type, file = EXCLUDED.file,
                page_url = EXCLUDED.page_url, article_url = EXCLUDED.article_url,
                artist = EXCLUDED.artist, licence = EXCLUDED.licence,
                licence_url = EXCLUDED.licence_url, aspect = EXCLUDED.aspect, subject = NULL,
                subject_checked = false, fetched_at = now()
            """,
            (
                place, image, content_type if image else None, choice and choice.file,
                choice and choice.page_url, choice and choice.article_url, choice and choice.artist,
                choice and choice.licence, choice and choice.licence_url, aspect if image else None,
            ),
        )  # fmt: skip
        await _photo_changed(conn, place)


async def save_photo_subject(place: str, box: list[float] | None, aspect: float | None = None) -> None:
    """Where the photo's main subject is (None: the model found no usable one, so the default crop
    stays). `aspect` fills it in for photos stored before it was recorded."""
    async with connection() as conn, conn.transaction():
        await conn.execute(
            """UPDATE place_photo SET subject = %s, subject_checked = true,
                   aspect = coalesce(aspect, %s)
               WHERE place = %s""",
            (box, aspect, place),
        )
        await _photo_changed(conn, place)


async def fill_places() -> None:
    """Give trips from before photos their place (what `_retitle` would set). Not under the User
    object: it only fills a column that's empty, and filing sets it to the same value."""
    async with connection() as conn, conn.transaction():
        cur = await conn.execute("SELECT id::text FROM trip WHERE place IS NULL")
        for (trip_id,) in await cur.fetchall():
            place = grouping.place_query(await _reservations(conn, [trip_id]))
            if place is not None:
                await conn.execute(
                    "UPDATE trip SET place = %s WHERE id = %s AND place IS NULL", (place, trip_id)
                )


async def refill_timezones() -> None:
    """Re-run `_fill_timezones` on every trip, for reservations filed before it knew better (a gap,
    or the model's guess where the city says otherwise). Not under the User object: it only does
    what filing would, and writes only the rows it changes."""
    async with connection() as conn, conn.transaction():
        cur = await conn.execute("SELECT id::text FROM trip")
        for (trip_id,) in await cur.fetchall():
            await _fill_timezones(conn, trip_id)


async def canonicalise_flight_numbers() -> None:
    """Rewrite flight numbers filed before enrich wrote them one way ('BA0168', 'VN 050' as 'BA 168',
    'VN 50'), and re-key their rows so the next email about the flight replaces rather than duplicates
    them, unless that would clash with another of the trip's segments. Leaves numbers their owners
    typed, and the keys of rows their owners corrected (their edits were made against them). Not under
    the User object: it only does what filing would have."""
    async with connection() as conn, conn.transaction():
        async with conn.cursor(row_factory=class_row(Reservation)) as cur:
            await cur.execute(
                f"""SELECT {RESERVATION_COLUMNS} FROM reservation
                    WHERE kind = 'flight' AND service_number IS NOT NULL
                      AND NOT 'service_number' = ANY(edited_fields)"""
            )
            todo = await cur.fetchall()
        for r in todo:
            if (number := enrich.flight_number(r.service_number or "")) == r.service_number:
                continue
            key = dedupe_key(r.model_copy(update={"service_number": number}))
            await conn.execute(
                """UPDATE reservation a SET service_number = %s,
                       dedupe_key = CASE WHEN a.edited_fields = '{}' AND NOT EXISTS (
                           SELECT 1 FROM reservation b
                           WHERE b.trip_id = a.trip_id AND b.dedupe_key = %s AND b.id <> a.id)
                       THEN %s ELSE a.dedupe_key END
                   WHERE a.id = %s""",
                (number, key, key, r.id),
            )


async def rail_shuttles() -> None:
    """Make LeShuttle crossings filed as ferries the trains they are (what extraction now does), and
    re-key their rows like `canonicalise_flight_numbers` does. Leaves rows whose kind their owner set.
    Not under the User object: it only does what filing would have."""
    async with connection() as conn, conn.transaction():
        async with conn.cursor(row_factory=class_row(Reservation)) as cur:
            await cur.execute(
                f"""SELECT {RESERVATION_COLUMNS} FROM reservation
                    WHERE kind = 'ferry' AND NOT 'kind' = ANY(edited_fields)"""
            )
            todo = [r for r in await cur.fetchall() if is_channel_tunnel_shuttle(r.provider, r.title)]
        for r in todo:
            key = dedupe_key(r.model_copy(update={"kind": Kind.RAIL}))
            await conn.execute(
                """UPDATE reservation a SET kind = 'rail',
                       dedupe_key = CASE WHEN a.edited_fields = '{}' AND NOT EXISTS (
                           SELECT 1 FROM reservation b
                           WHERE b.trip_id = a.trip_id AND b.dedupe_key = %s AND b.id <> a.id)
                       THEN %s ELSE a.dedupe_key END
                   WHERE a.id = %s""",
                (key, key, r.id),
            )


async def fill_countries() -> None:
    """Give reservations filed before they had a country_code the one their extraction run gave,
    paired with the run's answer the way a reprocess pairs them. Leaves cities their owners corrected
    without one. Not under the User object: it only does what filing would have."""
    async with connection() as conn, conn.transaction():
        async with conn.cursor(row_factory=class_row(Reservation)) as cur:
            await cur.execute(
                f"""SELECT {RESERVATION_COLUMNS} FROM reservation
                    WHERE country_code IS NULL AND source_run_id IS NOT NULL
                      AND NOT 'city' = ANY(edited_fields)"""
            )
            todo = await cur.fetchall()
        cur = await conn.execute(
            "SELECT id::text, dedupe_key FROM reservation WHERE id = ANY(%s::uuid[])", ([r.id for r in todo],)
        )
        keys = dict(await cur.fetchall())
        by_run: dict[str, list[Reservation]] = {}
        for r in todo:
            by_run.setdefault(r.source_run_id or "", []).append(r)
        for run_id, current in by_run.items():
            cur = await conn.execute("SELECT output FROM extraction_run WHERE id = %s", (run_id,))
            if (row := await cur.fetchone()) is None or row[0] is None:
                continue
            made = [
                r
                for i, x in enumerate(Extraction.model_validate(row[0]).reservations)
                if (r := enrich.normalise(x, reservation_id=f"run-{i}", ingest_id="")) is not None
            ]
            for i, r in pair_up(current, made, keys).items():
                if made[i].country_code:
                    await conn.execute(
                        "UPDATE reservation SET country_code = %s WHERE id = %s", (made[i].country_code, r.id)
                    )


async def retitle_trips() -> None:
    """Re-run `_retitle` on every trip, for names and places picked before `grouping` knew better (a
    flights-only trip named after its first stop). Not under the User object: it only does what filing
    would, and leaves names their owners chose."""
    async with connection() as conn, conn.transaction():
        cur = await conn.execute("SELECT id::text FROM trip")
        for (trip_id,) in await cur.fetchall():
            await _retitle(conn, trip_id)


class ReminderTarget(BaseModel):
    owner: str | None = None
    trip_id: str | None = None


async def reminder_target(reservation_id: str, expected_start: datetime) -> ReminderTarget:
    """Who to notify, or empty if the segment was deleted or rescheduled since we scheduled it."""
    async with connection() as conn:
        cur = await conn.execute(
            """SELECT t.owner::text, t.id::text FROM reservation r JOIN trip t ON t.id = r.trip_id
               WHERE r.id = %s AND r.start_local = %s""",
            (reservation_id, expected_start),
        )
        row = await cur.fetchone()
    return ReminderTarget(owner=row[0], trip_id=row[1]) if row else ReminderTarget()


# --- reads (web app, assistant) ---------------------------------------------------------------


async def trip_summaries(owner: str) -> list[TripSummary]:
    async with connection() as conn:
        return await _summaries(conn, owner)


async def trip_access(user_id: str, trip_id: str) -> TripAccess | None:
    """What `user_id` may do with the trip, or None if nothing (or there's no such trip)."""
    try:
        uuid.UUID(trip_id)
    except ValueError:
        return None
    async with connection() as conn:
        cur = await conn.execute(
            """SELECT t.owner::text, m.role FROM trip t
               LEFT JOIN trip_member m ON m.trip_id = t.id AND m.user_id = %s
               WHERE t.id = %s""",
            (user_id, trip_id),
        )
        row = await cur.fetchone()
    if row is None:
        return None
    owner, member_role = row
    role = Role.OWNER if owner == user_id else Role(member_role) if member_role else None
    return TripAccess(trip_id=trip_id, owner=owner, role=role) if role else None


async def shared_trip_summaries(user_id: str) -> list[SharedTripSummary]:
    """Other people's trips that `user_id` has accepted, soonest first."""
    async with connection() as conn, conn.cursor(row_factory=dict_row) as cur:
        await cur.execute(
            SUMMARY_SQL
            + """ WHERE t.id IN (SELECT trip_id FROM trip_member WHERE user_id = %s)
                  GROUP BY t.id, p.place ORDER BY start_date""",
            (user_id,),
        )
        summaries = [TripSummary(**row, photo=_photo(row)) for row in await cur.fetchall()]
        await cur.execute(
            """SELECT m.trip_id::text AS trip_id, m.role,
                      (SELECT e.email FROM user_email e WHERE e.user_id = t.owner
                       ORDER BY e.created_at, e.email LIMIT 1) AS shared_by
               FROM trip_member m JOIN trip t ON t.id = m.trip_id WHERE m.user_id = %s""",
            (user_id,),
        )
        memberships = {row["trip_id"]: row for row in await cur.fetchall()}
    return [
        SharedTripSummary(
            **s.model_dump(), role=Role(memberships[s.id]["role"]), shared_by=memberships[s.id]["shared_by"]
        )
        for s in summaries
        if s.id in memberships
    ]


async def get_trip(owner: str, trip_id: str) -> Trip | None:
    async with connection() as conn, conn.cursor(row_factory=dict_row) as cur:
        await cur.execute(
            f"""SELECT t.name, t.destination, {PHOTO_COLUMNS} FROM trip t {PHOTO_JOIN}
                WHERE t.id = %s AND t.owner = %s""",
            (trip_id, owner),
        )
        row = await cur.fetchone()
        if row is None:
            return None
        reservations = await _reservations(conn, [trip_id])
    return Trip(id=trip_id, owner=owner, photo=_photo(row), reservations=reservations, **row)


async def trip_photo(owner: str, trip_id: str) -> tuple[bytes, str] | None:
    """The image for a trip's photo and its content type."""
    async with connection() as conn:
        cur = await conn.execute(
            """SELECT p.image, p.content_type FROM trip t JOIN place_photo p ON p.place = t.place
               WHERE t.id = %s AND t.owner = %s AND p.image IS NOT NULL""",
            (trip_id, owner),
        )
        row = await cur.fetchone()
    return (bytes(row[0]), row[1]) if row else None


async def feed_trips(user_id: str) -> list[tuple[Trip, Role]]:
    """Every trip in the user's calendar feed, with what they may do with it: theirs, and the ones
    shared with them that they haven't taken out of it. Two queries."""
    async with connection() as conn:
        cur = await conn.execute(
            """SELECT t.id::text, t.owner::text, t.name, t.destination, coalesce(m.role, 'owner')
               FROM trip t LEFT JOIN trip_member m ON m.trip_id = t.id AND m.user_id = %(u)s
               WHERE t.owner = %(u)s OR (m.user_id IS NOT NULL AND m.in_feed)""",
            {"u": user_id},
        )
        trips = {
            tid: (Trip(id=tid, owner=owner, name=name, destination=dest), Role(role))
            for tid, owner, name, dest, role in await cur.fetchall()
        }
        cur = await conn.execute(
            f"""SELECT r.trip_id::text, {RESERVATION_COLUMNS.replace("id::text", "r.id::text", 1)}
                FROM reservation r WHERE r.trip_id = ANY(%s::uuid[]) ORDER BY r.start_local""",
            (list(trips),),
        )
        names = [d.name for d in cur.description or []][1:]
        for row in await cur.fetchall():
            trips[row[0]][0].reservations.append(Reservation(**dict(zip(names, row[1:], strict=True))))
    return list(trips.values())


class SyncMemberRow(BaseModel):
    email: str
    role: Role
    accepted: bool


class SyncLinkRow(BaseModel):
    id: str
    label: str | None
    created_at: datetime
    expires_at: datetime | None
    last_used_at: datetime | None


class SyncTripRecord(BaseModel):
    """One owned or accepted shared trip loaded in a single batched /api/v1/sync read."""

    trip: Trip
    role: Role
    shared_by: str | None = None
    in_feed: bool | None = None
    added_by: dict[str, str] = Field(default_factory=dict)
    sources: list[TripSource] = Field(default_factory=list)
    members: list[SyncMemberRow] = Field(default_factory=list)
    links: list[SyncLinkRow] = Field(default_factory=list)


async def sync_trips_bundle(user_id: str) -> list[SyncTripRecord]:
    """Load every owned and accepted shared trip for `user_id` with reservations, sources, members,
    share links, and primary emails in O(1) batched queries on a single database connection."""
    async with connection() as conn:
        async with conn.cursor(row_factory=dict_row) as dcur:
            await dcur.execute(
                f"""SELECT t.id::text AS id, t.owner::text AS owner, t.name, t.destination,
                           coalesce(m.role, 'owner') AS role,
                           CASE WHEN t.owner = %(u)s THEN NULL ELSE m.in_feed END AS in_feed,
                           {PHOTO_COLUMNS}
                    FROM trip t
                    LEFT JOIN trip_member m ON m.trip_id = t.id AND m.user_id = %(u)s
                    {PHOTO_JOIN}
                    WHERE t.owner = %(u)s OR m.user_id IS NOT NULL""",
                {"u": user_id},
            )
            trip_rows = await dcur.fetchall()

        if not trip_rows:
            return []

        trips_meta: dict[str, tuple[Trip, Role, bool | None]] = {}
        for row in trip_rows:
            photo = _photo(row)
            role = Role(row["role"])
            tid = row["id"]
            t = Trip(
                id=tid,
                owner=row["owner"],
                name=row["name"],
                destination=row["destination"],
                photo=photo,
            )
            trips_meta[tid] = (t, role, row["in_feed"])

        all_trip_ids = list(trips_meta)
        cur = await conn.execute(
            f"""SELECT r.trip_id::text, {RESERVATION_COLUMNS}
                FROM reservation r
                WHERE r.trip_id = ANY(%s::uuid[])
                ORDER BY r.start_local""",
            (all_trip_ids,),
        )
        col_names = [d.name for d in cur.description or []][1:]
        for res_row in await cur.fetchall():
            trips_meta[res_row[0]][0].reservations.append(
                Reservation(**dict(zip(col_names, res_row[1:], strict=True)))
            )

        # Keep only trips with at least one reservation, matching trip_summaries / shared_trip_summaries.
        active = [(t, role, in_feed) for t, role, in_feed in trips_meta.values() if t.reservations]
        if not active:
            return []

        owned_ids = [t.id for t, role, _ in active if role is Role.OWNER]
        sources_by_trip: dict[str, list[TripSource]] = {}
        members_by_trip: dict[str, list[SyncMemberRow]] = {}
        links_by_trip: dict[str, list[SyncLinkRow]] = {}

        if owned_ids:
            cur = await conn.execute(
                """SELECT trip_id, ingest_id, label
                   FROM (
                       SELECT DISTINCT ON (r.trip_id, i.ingest_id)
                              r.trip_id::text AS trip_id, i.ingest_id, i.label, i.received_at
                       FROM inbox_item i
                       JOIN reservation r ON r.source_ingest_id = i.ingest_id
                       WHERE i.owner = %s AND r.trip_id = ANY(%s::uuid[])
                       ORDER BY r.trip_id, i.ingest_id, i.received_at DESC
                   ) s
                   ORDER BY received_at DESC, ingest_id""",
                (user_id, owned_ids),
            )
            for tid, ingest_id, label in await cur.fetchall():
                sources_by_trip.setdefault(tid, []).append(TripSource(ingest_id=ingest_id, label=label))

            cur = await conn.execute(
                """SELECT m.trip_id::text, m.email, m.role, m.user_id IS NOT NULL
                   FROM trip_member m
                   WHERE m.trip_id = ANY(%s::uuid[])
                   ORDER BY m.created_at""",
                (owned_ids,),
            )
            for tid, email, m_role, accepted in await cur.fetchall():
                members_by_trip.setdefault(tid, []).append(
                    SyncMemberRow(email=email, role=Role(m_role), accepted=accepted)
                )

            cur = await conn.execute(
                """SELECT l.trip_id::text, l.id::text, l.label, l.created_at, l.expires_at, l.last_used_at
                   FROM share_link l
                   WHERE l.trip_id = ANY(%s::uuid[]) AND (l.expires_at IS NULL OR l.expires_at > now())
                   ORDER BY l.created_at""",
                (owned_ids,),
            )
            for tid, lid, label, created_at, expires_at, last_used_at in await cur.fetchall():
                links_by_trip.setdefault(tid, []).append(
                    SyncLinkRow(
                        id=lid,
                        label=label,
                        created_at=created_at,
                        expires_at=expires_at,
                        last_used_at=last_used_at,
                    )
                )

        needed_users = sorted(
            {
                *(t.owner for t, role, _ in active if role is not Role.OWNER),
                *(r.added_by for t, _, _ in active for r in t.reservations if r.added_by),
            }
        )
        emails: dict[str, str] = {}
        if needed_users:
            cur = await conn.execute(
                """SELECT DISTINCT ON (user_id) user_id::text, email
                   FROM user_email
                   WHERE user_id = ANY(%s::uuid[])
                   ORDER BY user_id, created_at, email""",
                (needed_users,),
            )
            emails = dict(await cur.fetchall())

    # Owned trips first (soonest first), then shared trips (soonest first).
    active.sort(
        key=lambda item: (0 if item[1] is Role.OWNER else 1, item[0].summary().start_date, item[0].id)
    )

    records: list[SyncTripRecord] = []
    for t, role, in_feed in active:
        owns = role is Role.OWNER
        editors = sorted({r.added_by for r in t.reservations if r.added_by})
        records.append(
            SyncTripRecord(
                trip=t,
                role=role,
                shared_by=None if owns else emails.get(t.owner),
                in_feed=None if owns else bool(in_feed),
                added_by={e: emails.get(e) or "someone" for e in editors},
                sources=sources_by_trip.get(t.id, []) if owns else [],
                members=members_by_trip.get(t.id, []) if owns else [],
                links=links_by_trip.get(t.id, []) if owns else [],
            )
        )
    return records


async def inbox(owner: str, limit: int = 10) -> list[InboxItem]:
    async with connection() as conn, conn.cursor(row_factory=class_row(InboxItem)) as cur:
        await cur.execute(
            """SELECT ingest_id, source, label, received_at, state, message,
                      ARRAY(SELECT x::text FROM unnest(trip_ids) x) AS trip_ids,
                      state = 'no_travel' AND input_id IS NOT NULL AND reclassified_at IS NULL
                          AS reclassifiable
               FROM inbox_item WHERE owner = %s ORDER BY received_at DESC LIMIT %s""",
            (owner, limit),
        )
        return await cur.fetchall()


async def inbox_items_by_ids(owner: str, ingest_ids: list[str]) -> list[InboxItem]:
    if not ingest_ids:
        return []
    async with connection() as conn, conn.cursor(row_factory=class_row(InboxItem)) as cur:
        await cur.execute(
            """SELECT ingest_id, source, label, received_at, state, message,
                      ARRAY(SELECT x::text FROM unnest(trip_ids) x) AS trip_ids,
                      state = 'no_travel' AND input_id IS NOT NULL AND reclassified_at IS NULL
                          AS reclassifiable
               FROM inbox_item
               WHERE ingest_id = ANY(%s) AND owner = %s
               ORDER BY received_at DESC, ingest_id""",
            (ingest_ids, owner),
        )
        return await cur.fetchall()


async def mark_reclassified(owner: str, ingest_id: str) -> bool:
    """The owner says their "no travel" ingest is a booking. False unless it's theirs and can be
    read again (InboxItem.reclassifiable): it's then the web's to start the Reprocess that does."""
    async with connection() as conn, conn.transaction():
        cur = await conn.execute(
            """UPDATE inbox_item SET reclassified_at = now(), message = 'Reading it again as a booking…'
               WHERE owner = %s AND ingest_id = %s AND state = 'no_travel' AND input_id IS NOT NULL
                 AND reclassified_at IS NULL""",
            (owner, ingest_id),
        )
        if cur.rowcount == 0:
            return False
        await _changed(conn, owner)
        return True


async def notifications(owner: str) -> list[Notification]:
    async with connection() as conn, conn.cursor(row_factory=class_row(Notification)) as cur:
        await cur.execute(
            """SELECT id::text, at, trip_id::text, text FROM notification
               WHERE owner = %s ORDER BY at DESC LIMIT 50""",
            (owner,),
        )
        return await cur.fetchall()


# --- admin (every user's data; only the Tailscale-gated admin app calls these) ----------------


class AdminInboxItem(InboxItem):
    owner: str
    """The owner's primary address (their user id if they have none)."""
    has_original: bool = False
    """Its original was kept, so it can be extracted again."""
    has_run: bool = False
    """It has a recorded run, so it can be re-derived without the GPU."""


async def ingest_counts(since: datetime) -> dict[str, int]:
    async with connection() as conn:
        cur = await conn.execute(
            "SELECT state, count(*)::int FROM inbox_item WHERE received_at >= %s GROUP BY state", (since,)
        )
        return dict(await cur.fetchall())


async def recent_ingests(state: str | None = None, limit: int = 100) -> list[AdminInboxItem]:
    async with connection() as conn, conn.cursor(row_factory=class_row(AdminInboxItem)) as cur:
        await cur.execute(
            """SELECT ingest_id, source, label, received_at, state, message,
                      ARRAY(SELECT x::text FROM unnest(trip_ids) x) AS trip_ids,
                      coalesce((SELECT email FROM user_email e WHERE e.user_id = i.owner
                                ORDER BY created_at, email LIMIT 1), owner::text) AS owner,
                      input_id IS NOT NULL AS has_original, current_run_id IS NOT NULL AS has_run
               FROM inbox_item i WHERE %(state)s::text IS NULL OR state = %(state)s
               ORDER BY received_at DESC LIMIT %(limit)s""",
            {"state": state, "limit": limit},
        )
        return await cur.fetchall()


class CorrectionRate(BaseModel):
    """How often owners corrected what one model and prompt filed, with or without worked examples."""

    model: str
    prompt_version: str
    examples: bool
    """The runs were shown worked examples (LLM_EXAMPLES)."""
    ingests: int
    corrected: int
    """Ingests with a reservation the owner edited or deleted."""
    edited: int
    deleted: int


async def correction_rates(since: datetime) -> list[CorrectionRate]:
    """Over ingests received since `since` that filed something, by the run they have now."""
    async with connection() as conn, conn.cursor(row_factory=class_row(CorrectionRate)) as cur:
        await cur.execute(
            """SELECT r.model, r.prompt_version, cardinality(r.examples) > 0 AS examples,
                      count(*)::int AS ingests,
                      count(*) FILTER (WHERE c.edited OR c.deleted OR i.reclassified_at IS NOT NULL)::int
                          AS corrected,
                      count(*) FILTER (WHERE c.edited)::int AS edited,
                      count(*) FILTER (WHERE c.deleted)::int AS deleted
               FROM inbox_item i JOIN extraction_run r ON r.id = i.current_run_id
               CROSS JOIN LATERAL (SELECT
                   EXISTS (SELECT 1 FROM reservation x
                           WHERE x.source_ingest_id = i.ingest_id AND x.edited_fields <> '{}') AS edited,
                   EXISTS (SELECT 1 FROM dismissed_reservation d WHERE d.ingest_id = i.ingest_id) AS deleted
               ) c
               WHERE i.state = 'done' AND i.received_at >= %s
               GROUP BY 1, 2, 3 ORDER BY max(i.received_at) DESC, 3""",
            (since,),
        )
        return await cur.fetchall()


class AdminExample(BaseModel):
    ingest_id: str
    owner: str
    """The owner's primary address (their user id if they have none)."""
    label: str
    sender_domain: str | None
    changes: list[str]
    partial: bool
    live_at: datetime
    shown: int
    """Extraction runs it was shown to."""


async def admin_examples(limit: int = 50) -> list[AdminExample]:
    """Everyone's worked examples, the most recently corrected first."""
    async with connection() as conn, conn.cursor(row_factory=class_row(AdminExample)) as cur:
        await cur.execute(
            """SELECT e.ingest_id, i.label, e.sender_domain, e.changes, e.partial, e.live_at,
                      coalesce((SELECT email FROM user_email u WHERE u.user_id = e.owner
                                ORDER BY created_at, email LIMIT 1), e.owner::text) AS owner,
                      (SELECT count(*)::int FROM extraction_run r
                       WHERE e.ingest_id = ANY(r.examples)) AS shown
               FROM extraction_example e JOIN inbox_item i USING (ingest_id)
               ORDER BY e.updated_at DESC, e.ingest_id LIMIT %s""",
            (limit,),
        )
        return await cur.fetchall()


class ReprocessCandidate(BaseModel):
    ingest_id: str
    owner: str
    input_id: str | None
    current_run_id: str | None


async def reprocess_candidates(
    *,
    ingest_id: str | None = None,
    state: str | None = None,
    email: str | None = None,
    since: date | None = None,
    limit: int = 50,
) -> list[ReprocessCandidate]:
    """Finished ingests matching the admin's filter, newest first."""
    async with connection() as conn, conn.cursor(row_factory=class_row(ReprocessCandidate)) as cur:
        await cur.execute(
            """SELECT ingest_id, owner::text, input_id::text, current_run_id::text FROM inbox_item
               WHERE state IN ('done', 'no_travel', 'failed')
                 AND (%(ingest)s::text IS NULL OR ingest_id = %(ingest)s)
                 AND (%(state)s::text IS NULL OR state = %(state)s)
                 AND (%(email)s::text IS NULL
                      OR owner IN (SELECT user_id FROM user_email WHERE email = %(email)s))
                 AND (%(since)s::date IS NULL OR received_at >= %(since)s)
               ORDER BY received_at DESC LIMIT %(limit)s""",
            {
                "ingest": ingest_id,
                "state": state,
                "email": email and normalise_email(email),
                "since": since,
                "limit": limit,
            },
        )
        return await cur.fetchall()


class ReprocessBatch(BaseModel):
    batch_id: str
    mode: str
    model: str | None
    started: datetime
    total: int
    queued: int
    failed: int
    changed: int
    added: int
    missing: int
    skipped: int


async def reprocess_batches(limit: int = 20) -> list[ReprocessBatch]:
    async with connection() as conn, conn.cursor(row_factory=class_row(ReprocessBatch)) as cur:
        await cur.execute(
            """SELECT batch_id, min(mode) AS mode, min(model) AS model, min(created_at) AS started,
                      count(*)::int AS total,
                      count(*) FILTER (WHERE state = 'queued')::int AS queued,
                      count(*) FILTER (WHERE state = 'failed')::int AS failed,
                      coalesce(sum(jsonb_array_length(diff -> 'changes')), 0)::int AS changed,
                      coalesce(sum(jsonb_array_length(diff -> 'added')), 0)::int AS added,
                      coalesce(sum(jsonb_array_length(diff -> 'missing')), 0)::int AS missing,
                      coalesce(sum(jsonb_array_length(diff -> 'skipped')), 0)::int AS skipped
               FROM reprocess GROUP BY batch_id ORDER BY max(created_at) DESC LIMIT %s""",
            (limit,),
        )
        return await cur.fetchall()


class ReprocessItem(BaseModel):
    id: str
    ingest_id: str
    owner: str
    """The owner's primary address (their user id if they have none)."""
    label: str | None
    mode: str
    state: str
    model: str | None
    """The model whose output was used."""
    run_id: str | None
    diff: Reconciliation | None
    error: str | None


async def reprocess_batch(batch_id: str, limit: int = 200) -> list[ReprocessItem]:
    async with connection() as conn, conn.cursor(row_factory=class_row(ReprocessItem)) as cur:
        await cur.execute(
            """SELECT p.id, p.ingest_id, i.label, p.mode, p.state,
                      coalesce((SELECT email FROM user_email e WHERE e.user_id = p.owner
                                ORDER BY created_at, email LIMIT 1), p.owner::text) AS owner,
                      coalesce(r.model, p.model) AS model, p.run_id::text, p.diff, p.error
               FROM reprocess p
               LEFT JOIN inbox_item i ON i.ingest_id = p.ingest_id
               LEFT JOIN extraction_run r ON r.id = p.run_id
               WHERE p.batch_id = %s ORDER BY p.created_at DESC LIMIT %s""",
            (batch_id, limit),
        )
        return await cur.fetchall()


async def reprocess_runs(batch_id: str) -> list[tuple[str, str, str]]:
    """(ingest id, owner, run id) of each finished dry or shadow run in a batch, to apply them."""
    async with connection() as conn:
        cur = await conn.execute(
            """SELECT ingest_id, owner::text, run_id::text FROM reprocess
               WHERE batch_id = %s AND state = 'done' AND run_id IS NOT NULL AND mode <> 'apply'""",
            (batch_id,),
        )
        return [(i, o, r) for i, o, r in await cur.fetchall()]
