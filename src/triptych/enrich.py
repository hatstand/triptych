"""Deterministic clean-up of LLM output: parse times, resolve airports to cities and timezones."""

import logging
import re
from collections.abc import Callable
from datetime import datetime, timedelta
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from triptych import places
from triptych.journeys import iata_of
from triptych.models import ExtractedReservation, Kind, Reservation

log = logging.getLogger("triptych.enrich")

TRANSPORT = (Kind.FLIGHT, Kind.RAIL, Kind.FERRY)
CODED = (Kind.FLIGHT, Kind.RAIL)
"""Transport whose ends can have IATA codes. Ports have none, so a ferry's are never looked up."""

FLIGHT_NUMBER = re.compile(r"([A-Z]{3}|[A-Z]{2}|[A-Z]\d|\d[A-Z])[\s-]*0*(\d{1,4}[A-Z]?)")
"""An airline's code (IATA, two characters with a letter in them, or ICAO, three letters) and the
flight's number, however they're spaced or padded."""


def flight_number(text: str) -> str:
    """The way we write a flight number: 'BA 168', whether it was sent as 'BA0168', 'ba168' or
    'BA-168'. Anything that doesn't look like one is left as it was."""
    m = FLIGHT_NUMBER.fullmatch(text.strip().upper())
    return f"{m[1]} {m[2]}" if m else text.strip()


def valid_tz(name: str | None) -> str | None:
    if not name:
        return None
    try:
        ZoneInfo(name)
    except ZoneInfoNotFoundError, ValueError:
        return None
    return name


def model_tz(name: str | None, country_code: str | None) -> str | None:
    """The model's own zone for a place, if it's a real one in the place's country. Picking from 418
    zones, it once put Reykjavik in Atlantic/South_Georgia."""
    tz = valid_tz(name)
    return tz if tz and places.zone_in_country(tz, country_code) else None


def parse_local(value: str | None) -> datetime | None:
    if not value:
        return None
    v = value.strip().replace(" ", "T")
    try:
        dt = datetime.fromisoformat(v)
    except ValueError:
        return None
    # We store wall-clock time plus a separate tz name; drop any offset the model added.
    return dt.replace(tzinfo=None, second=0, microsecond=0)


def to_utc(local: datetime | None, tz: str | None) -> datetime | None:
    if local is None or tz is None:
        return None
    return local.replace(tzinfo=ZoneInfo(tz)).astimezone(ZoneInfo("UTC"))


def normalise(
    x: ExtractedReservation, *, reservation_id: str, ingest_id: str, run_id: str | None = None
) -> Reservation | None:
    start = parse_local(x.start_local)
    if start is None:
        return None
    end = parse_local(x.end_local)

    # Our places data names a city's zone more reliably than the model does (it once put a Shanghai
    # hotel in Asia/Hong_Kong); the model's own guesses are the fallback.
    city_tz = places.city_timezone(x.city, x.country_code)
    start_country = x.start_country_code if x.kind in TRANSPORT else x.country_code
    start_tz = model_tz(x.start_timezone, start_country)
    end_tz = city_tz or model_tz(x.end_timezone, x.country_code)
    city, country_code = x.city, x.country_code
    start_location, end_location = x.start_location, x.end_location

    if x.kind in TRANSPORT:
        # `city` is where transport arrives. It departs from the airport's zone, or start_city's, or
        # the model's start_timezone, or else wherever the previous leg landed (fill_timezones).
        start_tz = places.city_timezone(x.start_city, x.start_country_code) or start_tz
        coded = x.kind in CODED
        dep = places.lookup(x.start_iata or iata_of(x.start_location)) if coded else None
        arr = places.lookup(x.end_iata or iata_of(x.end_location)) if coded else None
        if dep:
            start_tz = valid_tz(dep.timezone) or start_tz
            start_location = f"{dep.city} ({dep.iata})"
        if arr:
            end_tz = valid_tz(arr.timezone) or end_tz
            end_location = f"{arr.city} ({arr.iata})"
            city = arr.city
            country_code = arr.country_code
    else:
        # Anything else happens in its city; failing that, if the model gave one zone, it's both.
        start_tz = city_tz or start_tz or end_tz
        end_tz = end_tz or start_tz

    # Guard against obviously inverted ranges (e.g. overnight flight with the arrival date omitted).
    if end is not None and end < start and x.kind is not Kind.LODGING:
        end = end + timedelta(days=1)

    return Reservation(
        id=reservation_id,
        kind=x.kind,
        title=x.title.strip() or x.kind.value.title(),
        provider=x.provider,
        confirmation_code=x.confirmation_code,
        start_local=start,
        start_tz=start_tz,
        end_local=end,
        end_tz=end_tz,
        start_location=start_location,
        end_location=end_location,
        address=x.address,
        city=city,
        country_code=country_code,
        service_number=flight_number(x.service_number)
        if x.kind is Kind.FLIGHT and x.service_number
        else x.service_number,
        seat=x.seat,
        travelers=x.travelers,
        notes=x.notes,
        source_ingest_id=ingest_id,
        source_run_id=run_id,
    )


class NothingReadable(ValueError):
    """The model found reservations, but normalise() could read none of them."""


def normalise_found(
    found: list[ExtractedReservation],
    new_id: Callable[[], str],
    *,
    ingest_id: str,
    run_id: str | None = None,
) -> list[Reservation]:
    """normalise() each reservation the model found, logging any it has to drop (`new_id` names
    each one, in order). Raises NothingReadable when it found some and every one was dropped:
    that's a broken answer, not a document with no travel in it. A Trip.com hotel booking once
    came back as a single "flight" with every field, times too, set to "hotel-self-cancel"."""
    kept: list[Reservation] = []
    for x in found:
        r = normalise(x, reservation_id=new_id(), ingest_id=ingest_id, run_id=run_id)
        if r is None:
            log.warning(
                "ingest %s: dropped %s %r: unreadable start_local %r",
                ingest_id, x.kind.value, x.title, x.start_local,
            )  # fmt: skip
        else:
            kept.append(r)
    if found and not kept:
        n = len(found)
        raise NothingReadable(
            f"The model found {n} reservation{'s' * (n != 1)} but none had a start time that could be "
            "read, so its answer was not used."
        )
    return kept


STILL_THERE = timedelta(days=1)
"""How long after landing a transport leg with no departure zone is taken to leave from where the
previous one arrived. Later than that there may be legs we haven't been sent in between (a week
after landing in Hong Kong, a train from Chengdu), so its own arrival zone is the better guess."""


def fill_timezones(rs: list[Reservation]) -> None:
    """Fill in timezones the document didn't give. Hotels and restaurants rarely state one, and
    trains and ferries have no airport codes to look up, but the leg that got you there says where
    you are.

    A flight or train whose locations name a known airport or station ('London (LHR)') takes its
    zones. A hotel/restaurant in a city whose name is unambiguous takes that city's zone, even over the
    model's (which once put a Shanghai hotel in Asia/Hong_Kong), as does a transport leg with no
    arrival zone. Failing that a hotel/restaurant takes the arrival tz of the latest earlier
    transport leg (or the departure tz of the next one). A transport leg with no departure zone
    leaves from where the previous one landed if that was within STILL_THERE, and otherwise from
    the zone it arrives in. A zone the owner set (Reservation.edited_fields) is never changed, and
    tells the segments around it where they are. `rs` must be sorted by start time; mutated in
    place."""
    owner_set = [{f: getattr(r, f) for f in ("start_tz", "end_tz") if f in r.edited_fields} for r in rs]

    def keep_owner_set() -> None:
        for r, kept in zip(rs, owner_set, strict=True):
            for f, tz in kept.items():
                setattr(r, f, tz)

    for r in rs:
        if r.kind in TRANSPORT:
            # An airport's zone beats any guess, made here or by the model.
            if r.kind in CODED and (dep := places.lookup(iata_of(r.start_location))):
                r.start_tz = dep.timezone
            if r.kind in CODED and (arr := places.lookup(iata_of(r.end_location))):
                r.end_tz = arr.timezone
            # A transport leg's city is where it arrives.
            r.end_tz = r.end_tz or places.city_timezone(r.city, r.country_code)
        elif tz := places.city_timezone(r.city, r.country_code):
            r.start_tz = r.end_tz = tz
    keep_owner_set()
    arrival: str | None = None
    landed: datetime | None = None
    for r in rs:
        if r.kind in TRANSPORT:
            recent = landed is not None and r.start_local - landed <= STILL_THERE
            r.start_tz = r.start_tz or (arrival if recent else None) or r.end_tz or arrival
            r.end_tz = r.end_tz or r.start_tz
            if r.end_tz:
                arrival, landed = r.end_tz, r.end_local or r.start_local
        elif r.start_tz is None and arrival:
            r.start_tz = r.end_tz = arrival
    departure: str | None = None
    for r in reversed(rs):
        if r.kind in TRANSPORT:
            if r.start_tz is None:
                r.start_tz = r.end_tz = departure
            departure = r.start_tz or departure
        elif r.start_tz is None and departure:
            r.start_tz = r.end_tz = departure
    keep_owner_set()
