"""Export golden timeline test cases from triptych.journeys to tests/fixtures/journeys_golden.json.

Both pytest (tests/test_journeys.py) and Swift TriptychCoreTests assert exact parity against this
fixture file so Python and Swift timeline grouping never drift.
"""

from __future__ import annotations

import json
from datetime import datetime
from pathlib import Path
from typing import Any

from triptych.journeys import Item, Journey, Stay, format_duration, timeline
from triptych.models import Kind, Reservation

OUT_PATH = Path(__file__).resolve().parent.parent / "tests" / "fixtures" / "journeys_golden.json"


def _leg(
    id: str,
    start: str,
    end: str,
    frm: str,
    to: str,
    tz: tuple[str | None, str | None] = (None, None),
    kind: Kind = Kind.FLIGHT,
    city: str | None = None,
) -> Reservation:
    return Reservation(
        id=id,
        kind=kind,
        title=id,
        start_local=datetime.fromisoformat(start),
        end_local=datetime.fromisoformat(end),
        start_tz=tz[0],
        end_tz=tz[1],
        start_location=frm,
        end_location=to,
        city=city,
    )


def _hotel(
    id: str,
    start: str,
    end: str,
    tz: str | None = None,
    city: str | None = None,
) -> Reservation:
    return Reservation(
        id=id,
        kind=Kind.LODGING,
        title="Hotel",
        start_local=datetime.fromisoformat(start),
        end_local=datetime.fromisoformat(end),
        start_tz=tz,
        city=city,
    )


def serialize_item(item: Item) -> dict[str, Any]:
    if isinstance(item, Journey):
        duration_minutes = max(0, round(item.duration.total_seconds() / 60))
        return {
            "type": "journey",
            "kind": item.kind.value,
            "leg_ids": [leg.id for leg in item.legs],
            "summary": item.summary,
            "stops": item.stops,
            "duration_minutes": duration_minutes,
            "duration_formatted": format_duration(item.duration),
            "connections": [
                {
                    "arrive": c.arrive,
                    "depart": c.depart,
                    "wait_minutes": max(0, round(c.wait.total_seconds() / 60)),
                    "wait_formatted": format_duration(c.wait),
                    "changes": c.changes,
                    "label": c.label,
                    "where": c.where,
                    "warning": c.warning,
                }
                for c in item.connections
            ],
        }
    if isinstance(item, Stay):
        return {
            "type": "stay",
            "reservation_id": item.hotel.id,
            "checkout": item.checkout,
            "nights": item.nights,
            "date": item.date.isoformat(),
            "time": item.time.isoformat(timespec="seconds"),
            "tz": item.tz,
        }
    return {
        "type": "reservation",
        "reservation_id": item.id,
    }


def serialize_timeline(reservations: list[Reservation]) -> list[dict[str, Any]]:
    return [
        {
            "date": day.isoformat(),
            "items": [serialize_item(item) for item in day_items],
        }
        for day, day_items in timeline(reservations)
    ]


def build_cases() -> list[dict[str, Any]]:
    lhr_sgn = _leg(
        "VN50",
        "2026-12-01T11:00",
        "2026-12-02T06:30",
        "London (LHR)",
        "Ho Chi Minh City (SGN)",
        ("Europe/London", "Asia/Ho_Chi_Minh"),
    )
    sgn_syd = _leg(
        "VN773",
        "2026-12-02T09:45",
        "2026-12-02T21:20",
        "Ho Chi Minh City (SGN)",
        "Sydney (SYD)",
        ("Asia/Ho_Chi_Minh", "Australia/Sydney"),
    )

    raw_cases: list[tuple[str, str, list[Reservation]]] = [
        (
            "connecting_flights",
            (
                "Two connecting flights across time zones form a single journey with UTC-aware "
                "duration and layover."
            ),
            [sgn_syd, lhr_sgn],
        ),
        (
            "airport_change_lhr_lgw",
            (
                "Connecting flights changing airports in the same IATA city (LHR -> LGW) produce "
                "an airport change warning."
            ),
            [
                _leg(
                    "VN51", "2026-12-20T07:00", "2026-12-20T13:30", "Ho Chi Minh City (SGN)", "London (LHR)"
                ),
                _leg("EZY801", "2026-12-20T18:00", "2026-12-20T19:30", "London (LGW)", "Edinburgh (EDI)"),
            ],
        ),
        (
            "iata_city_code_jfk_ewr",
            (
                "Differently named cities sharing an IATA city code (JFK/EWR -> NYC) connect with "
                "an airport change warning."
            ),
            [
                _leg("BA1", "2026-12-20T07:00", "2026-12-20T09:00", "London (LHR)", "New York City (JFK)"),
                _leg("UA2", "2026-12-20T13:00", "2026-12-20T15:00", "Newark (EWR)", "Chicago (ORD)"),
            ],
        ),
        (
            "hotel_stopover_breaks_connection",
            "A hotel booked in the layover city during the layover turns a connection into a stopover.",
            [
                lhr_sgn,
                _hotel("hotel-sgn", "2026-12-02T08:00", "2026-12-03T05:00", city="Ho Chi Minh City"),
                sgn_syd,
            ],
        ),
        (
            "destination_hotel_does_not_break_connection",
            (
                "A hotel at the final destination opening during the layover does not break the "
                "connecting journey."
            ),
            [
                _leg(
                    "BA286",
                    "2026-11-05T19:40",
                    "2026-11-06T13:55",
                    "San Francisco (SFO)",
                    "London (LHR)",
                    city="London",
                ),
                _leg(
                    "BA500",
                    "2026-11-06T16:10",
                    "2026-11-06T18:50",
                    "London (LHR)",
                    "Lisbon (LIS)",
                    city="Lisbon",
                ),
                _hotel("hotel-lis", "2026-11-06T15:00", "2026-11-09T11:00", city="Lisbon"),
            ],
        ),
        (
            "long_layover_breaks_connection",
            "A layover of 24 hours or more does not connect into a single journey.",
            [
                lhr_sgn,
                sgn_syd.model_copy(
                    update={
                        "start_local": datetime(2026, 12, 3, 9, 0),
                        "end_local": datetime(2026, 12, 3, 20, 0),
                    }
                ),
            ],
        ),
        (
            "overnight_arrival_checkin",
            (
                "A flight departing evening and landing after midnight still precedes that "
                "evening's hotel check-in."
            ),
            [
                _hotel("hotel-wlg", "2026-08-19T14:00", "2026-08-24T11:00", "Pacific/Auckland", "Wellington"),
                _leg(
                    "NZ248",
                    "2026-08-19T18:55",
                    "2026-08-20T00:10",
                    "Sydney (SYD)",
                    "Wellington (WLG)",
                    ("Australia/Sydney", "Pacific/Auckland"),
                    city="Wellington",
                ),
            ],
        ),
        (
            "multi_timezone_ordering",
            "Reservations on the same calendar date in different time zones are ordered by UTC instant.",
            [
                Reservation(
                    id="dinner",
                    kind=Kind.RESTAURANT,
                    title="Dinner",
                    start_local=datetime(2027, 3, 5, 17, 0),
                    start_tz="America/New_York",
                ),
                _leg(
                    "BA117",
                    "2027-03-05T18:00",
                    "2027-03-05T21:00",
                    "London (LHR)",
                    "New York (JFK)",
                    ("Europe/London", "America/New_York"),
                ),
            ],
        ),
        (
            "checkin_waits_for_train",
            (
                "Hotel check-in (14:00) sorts after an arriving train (18:20) and check-out lands "
                "on the last day."
            ),
            [
                _hotel("hotel-par", "2027-03-05T14:00", "2027-03-08T11:00", "Europe/Paris", "Paris"),
                _leg(
                    "ES9024",
                    "2027-03-05T15:01",
                    "2027-03-05T18:20",
                    "London St Pancras",
                    "Paris Gare du Nord",
                    ("Europe/London", "Europe/Paris"),
                    kind=Kind.RAIL,
                    city="Paris",
                ),
            ],
        ),
        (
            "checkout_before_early_departure",
            "Hotel check-out (by 11:00) sorts before an early morning train departing at 07:30.",
            [
                _hotel("hotel-par", "2027-03-05T14:00", "2027-03-08T11:00", "Europe/Paris", "Paris"),
                _leg(
                    "TGV6601",
                    "2027-03-08T07:30",
                    "2027-03-08T09:30",
                    "Paris Gare de Lyon",
                    "Lyon Part-Dieu",
                    ("Europe/Paris", "Europe/Paris"),
                    kind=Kind.RAIL,
                    city="Lyon",
                ),
            ],
        ),
        (
            "checkin_checkout_nearby_city",
            "Checkout in Brussels precedes train to Rotterdam, which precedes check-in in nearby Leiden.",
            [
                _hotel("hotel-bru", "2025-09-15T15:00", "2025-09-18T11:00", "Europe/Brussels", "Brussels"),
                _hotel("hotel-lei", "2025-09-18T15:00", "2025-09-22T11:00", "Europe/Amsterdam", "Leiden"),
                _leg(
                    "9567",
                    "2025-09-18T17:49",
                    "2025-09-18T19:18",
                    "Bruxelles-Midi",
                    "Rotterdam Centraal",
                    ("Europe/Brussels", "Europe/Amsterdam"),
                    kind=Kind.RAIL,
                    city="Rotterdam",
                ),
            ],
        ),
        (
            "departure_from_hotel_city_does_not_delay_checkin",
            "An onward train departing from the hotel's city does not push that hotel's check-in past it.",
            [
                _leg(
                    "B",
                    "2027-03-05T20:00",
                    "2027-03-05T22:00",
                    "Lyon",
                    "Marseille",
                    kind=Kind.RAIL,
                    city="Marseille",
                ),
                _hotel("hotel-lyon", "2027-03-05T15:00", "2027-03-05T19:00", city="Lyon"),
                _leg(
                    "A", "2027-03-05T10:00", "2027-03-05T12:00", "Paris", "Lyon", kind=Kind.RAIL, city="Lyon"
                ),
            ],
        ),
        (
            "rail_station_change_warning",
            "Trains changing stations in the same city via arrival city produce a Station change warning.",
            [
                _leg(
                    "ES9014",
                    "2027-01-21T08:31",
                    "2027-01-21T11:47",
                    "London St Pancras",
                    "Paris Gare du Nord",
                    kind=Kind.RAIL,
                    city="Paris",
                ),
                _leg(
                    "TGV6201",
                    "2027-01-21T13:40",
                    "2027-01-21T15:40",
                    "Paris Gare de Lyon",
                    "Lyon Part-Dieu",
                    kind=Kind.RAIL,
                ),
            ],
        ),
        (
            "mixed_rail_to_flight_transfer",
            (
                "Rail arriving at London St Pancras connecting to flight from London (LHR) forms "
                "a mixed '2 segments' transfer."
            ),
            [
                _leg(
                    "ES9014",
                    "2027-01-21T08:31",
                    "2027-01-21T11:47",
                    "Paris Gare du Nord",
                    "London St Pancras",
                    kind=Kind.RAIL,
                ),
                _leg("BA117", "2027-01-21T16:00", "2027-01-21T19:00", "London (LHR)", "New York (JFK)"),
            ],
        ),
        (
            "connecting_ferries",
            "Connecting ferry crossings form a '2 ferries' journey.",
            [
                _leg("Calais", "2027-06-01T09:00", "2027-06-01T10:30", "Dover", "Calais", kind=Kind.FERRY),
                _leg("Bastia", "2027-06-01T20:00", "2027-06-02T08:00", "Calais", "Bastia", kind=Kind.FERRY),
            ],
        ),
        (
            "items_around_journey",
            "Non-transport items on subsequent days stay in order around a multi-day journey.",
            [
                Reservation(
                    id="dinner",
                    kind=Kind.RESTAURANT,
                    title="Dinner",
                    start_local=datetime(2026, 12, 2, 22, 30),
                ),
                sgn_syd,
                lhr_sgn,
            ],
        ),
    ]

    return [
        {
            "name": name,
            "description": description,
            "reservations": [r.model_dump(mode="json") for r in reservations],
            "expected_days": serialize_timeline(reservations),
        }
        for name, description, reservations in raw_cases
    ]


def main() -> None:
    OUT_PATH.parent.mkdir(parents=True, exist_ok=True)
    payload = {"version": 1, "cases": build_cases()}
    OUT_PATH.write_text(json.dumps(payload, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"Wrote {len(payload['cases'])} golden cases to {OUT_PATH}")


if __name__ == "__main__":
    main()
