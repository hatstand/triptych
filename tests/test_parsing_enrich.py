import base64
import io
from datetime import UTC, datetime
from email.message import EmailMessage
from pathlib import Path

import pillow_heif
import pytest
from PIL import Image

from triptych import enrich, parsing
from triptych.ical import calendar
from triptych.models import (
    ExtractedReservation,
    Extraction,
    IngestRequest,
    IngestSource,
    Kind,
    Reservation,
    Trip,
)

SAMPLES = Path(__file__).resolve().parent.parent / "samples"


def ingest(name: str, source: IngestSource = "email") -> IngestRequest:
    return IngestRequest(
        user="me@example.com",
        source=source,
        data_b64=base64.b64encode((SAMPLES / name).read_bytes()).decode(),
        received_at=datetime(2026, 10, 23, tzinfo=UTC),
    )


def test_parse_plain_email() -> None:
    doc = parsing.parse(ingest("01-flight-lisbon.eml"))
    assert doc.subject and "QZ7K2M" in doc.subject
    assert "AQ 236" in doc.text


def test_parse_html_email_strips_markup() -> None:
    doc = parsing.parse(ingest("02-hotel-lisbon.eml"))
    assert "HX55821" in doc.text
    assert "<td>" not in doc.text


def test_pasted_email_is_detected() -> None:
    doc = parsing.parse(ingest("04-rail-paris.eml", source="paste"))
    assert doc.subject and "St Pancras" in doc.subject
    assert "Message-ID" not in doc.text


def tracking_link(label: str) -> str:
    """A link like Trip.com's: a redirect carrying a long base64 blob."""
    blob = base64.urlsafe_b64encode(f'{{"title":"{label}","pad":"{"x" * 1500}"}}'.encode()).decode()
    return f"https://triplink.example.com/forward?targetUrl=https%3A%2F%2Fexample.com&bizData={blob}"


def test_links_are_dropped_so_the_booking_and_its_attachments_fit() -> None:
    # The plain-text part of an inline forward spells out every link. Here they alone are past
    # MAX_TEXT_CHARS, which used to cut off everything after them, attachments included.
    links = [tracking_link(f"htl-self-{i}") for i in range(25)]
    body = "\n\n".join(
        [
            "----- Original message -----",
            *(f"Manage my booking <{link}>" for link in links[:20]),
            "Hotel confirmation number: 185125518",
            "Check-in Feb 3, 2027 After 14:00",
            *(f"See {link} for more" for link in links[20:]),
        ]
    )
    assert len(body) > parsing.MAX_TEXT_CHARS
    voucher = EmailMessage()
    voucher["Subject"] = "Check-in voucher"
    voucher.set_content("Confirmation no. 185125518\nCheck-out Feb 9, 2027 Before 12:00")
    msg = EmailMessage()
    msg["From"] = "me@example.com"
    msg["Subject"] = "Fwd: [Booking confirmation] Your booking at Hotel Mermaid Bangkok"
    msg.set_content(body)
    msg.add_attachment(voucher)
    req = IngestRequest(
        user="me@example.com",
        source="email",
        data_b64=base64.b64encode(msg.as_bytes()).decode(),
        received_at=datetime(2026, 12, 13, tzinfo=UTC),
    )
    text = parsing.parse(req).text
    assert "Check-in Feb 3, 2027 After 14:00" in text
    assert "Check-out Feb 9, 2027 Before 12:00" in text  # the attachment, after the body
    assert "Manage my booking\n" in text and "See for more" in text
    assert "http" not in text and "bizData" not in text
    assert "From: me@example.com" in text  # an address isn't a link


def test_email_forwarded_as_an_attachment_is_read() -> None:
    inner = EmailMessage()
    inner["Subject"] = "Your booking"
    inner.set_content("Booking reference QZ7K2M")
    msg = EmailMessage()
    msg["Subject"] = "Fwd: Your booking"
    msg.set_content("See attached.")
    msg.add_attachment(inner)
    req = IngestRequest(
        user="me@example.com",
        source="email",
        data_b64=base64.b64encode(msg.as_bytes()).decode(),
        received_at=datetime(2026, 12, 13, tzinfo=UTC),
    )
    assert "--- forwarded: Your booking ---\nBooking reference QZ7K2M" in parsing.parse(req).text


def test_pasted_text_loses_its_links_too() -> None:
    req = IngestRequest(
        user="me@example.com",
        source="paste",
        data_b64=base64.b64encode(b"Your table at Taberna (https://example.com/r?id=1) is booked").decode(),
        received_at=datetime(2026, 12, 13, tzinfo=UTC),
    )
    assert parsing.parse(req).text == "Your table at Taberna () is booked"


def test_normalise_flight_uses_airport_timezones() -> None:
    x = ExtractedReservation(
        kind=Kind.FLIGHT,
        title="AQ 236",
        start_local="2026-11-12T15:40",
        end_local="2026-11-13T11:25",
        start_iata="SFO",
        end_iata="lis",
        service_number="AQ 236",
    )
    r = enrich.normalise(x, reservation_id="r1", ingest_id="i1")
    assert r is not None
    assert (r.start_tz, r.end_tz) == ("America/Los_Angeles", "Europe/Lisbon")
    assert (r.city, r.country_code) == ("Lisbon", "PT")
    assert enrich.to_utc(r.start_local, r.start_tz) == datetime(2026, 11, 12, 23, 40, tzinfo=UTC)


@pytest.mark.parametrize(
    ("sent", "written"),
    [("BA0168", "BA 168"), ("VN 050", "VN 50"), ("ba-168", "BA 168"), ("U2 8888", "U2 8888"),
     ("3U8888", "3U 8888"), ("BAW168", "BAW 168"), ("9024", "9024"),
     ("Alfa Pendular 121", "Alfa Pendular 121")],
)  # fmt: skip
def test_flight_numbers_are_written_one_way(sent: str, written: str) -> None:
    assert enrich.flight_number(sent) == written


def test_normalise_canonicalises_only_flight_numbers() -> None:
    flight = ExtractedReservation(kind=Kind.FLIGHT, title="VN 50", start_local="2026-11-12T15:40",
                                  service_number="VN 050")  # fmt: skip
    train = ExtractedReservation(kind=Kind.RAIL, title="G324", start_local="2026-11-12T15:40",
                                 service_number="G324")  # fmt: skip
    assert [
        r.service_number
        for x in (flight, train)
        if (r := enrich.normalise(x, reservation_id="r", ingest_id="i"))
    ] == ["VN 50", "G324"]


def test_normalise_keeps_the_country() -> None:
    x = ExtractedReservation(
        kind=Kind.LODGING, title="Puffin Hostel", start_local="2025-08-15T15:00", city="Vik i Myrdal",
        country_code="IS",
    )  # fmt: skip
    r = enrich.normalise(x, reservation_id="r1", ingest_id="i1")
    assert r is not None and r.country_code == "IS"


def test_flight_reads_airport_codes_from_its_locations() -> None:
    x = ExtractedReservation(
        kind=Kind.FLIGHT,
        title="BA 286",
        start_local="2027-01-20T16:30",
        end_local="2027-01-21T10:40",
        start_location="San Francisco International (SFO)",
        end_location="London Heathrow (LHR)",
    )
    r = enrich.normalise(x, reservation_id="r1", ingest_id="i1")
    assert r is not None
    assert (r.start_tz, r.end_tz) == ("America/Los_Angeles", "Europe/London")
    assert (r.start_location, r.end_location) == ("San Francisco (SFO)", "London (LHR)")


def test_fill_timezones_corrects_a_flight_from_its_airports() -> None:
    """A flight stored with its arrival zone at both ends gets its departure airport's zone."""
    r = Reservation(
        id="r",
        kind=Kind.FLIGHT,
        title="BA 286",
        start_local=datetime(2027, 1, 20, 16, 30),
        start_tz="Europe/London",
        end_local=datetime(2027, 1, 21, 10, 40),
        end_tz="Europe/London",
        start_location="San Francisco (SFO)",
        end_location="London (LHR)",
    )
    enrich.fill_timezones([r])
    assert (r.start_tz, r.end_tz) == ("America/Los_Angeles", "Europe/London")


def test_flight_without_airport_codes_takes_the_models_departure_zone() -> None:
    x = ExtractedReservation(
        kind=Kind.FLIGHT,
        title="CA 938",
        start_local="2026-11-12T21:00",
        end_local="2026-11-13T14:30",
        city="Somewhere",
        start_timezone="Europe/London",
        end_timezone="Asia/Shanghai",
    )
    r = enrich.normalise(x, reservation_id="r1", ingest_id="i1")
    assert r is not None
    assert (r.start_tz, r.end_tz) == ("Europe/London", "Asia/Shanghai")
    enrich.fill_timezones([r])
    assert (r.start_tz, r.end_tz) == ("Europe/London", "Asia/Shanghai")


def test_every_kind_keeps_two_zones() -> None:
    """A one-way car rental can end in another zone; a hotel the model gave one zone has it at both ends."""
    car = ExtractedReservation(
        kind=Kind.CAR,
        title="Hertz",
        start_local="2026-11-01T09:00",
        end_local="2026-11-03T18:00",
        start_timezone="America/Denver",
        end_timezone="America/Los_Angeles",
    )
    hotel = ExtractedReservation(
        kind=Kind.LODGING, title="Inn", start_local="2026-11-01T15:00", start_timezone="America/Denver"
    )
    rs = [enrich.normalise(x, reservation_id=x.title, ingest_id="i") for x in (car, hotel)]
    assert [(r.start_tz, r.end_tz) for r in rs if r] == [
        ("America/Denver", "America/Los_Angeles"),
        ("America/Denver", "America/Denver"),
    ]


def test_end_timezone_reads_the_old_timezone_key() -> None:
    x = ExtractedReservation.model_validate(
        {"kind": "lodging", "title": "Casa", "start_local": "2026-11-13T15:00", "timezone": "Europe/Lisbon"}
    )
    assert x.end_timezone == "Europe/Lisbon"


def test_normalise_rejects_unparseable_time_and_bad_tz() -> None:
    bad = ExtractedReservation(kind=Kind.OTHER, title="?", start_local="sometime next week")
    assert enrich.normalise(bad, reservation_id="r", ingest_id="i") is None
    x = ExtractedReservation(
        kind=Kind.ACTIVITY, title="Tour", start_local="2026-11-14 10:00", end_timezone="Mars/Olympus"
    )
    r = enrich.normalise(x, reservation_id="r", ingest_id="i")
    assert r is not None and r.start_tz is None


def test_normalise_found_drops_unreadable_and_keeps_the_rest(caplog: pytest.LogCaptureFixture) -> None:
    good = ExtractedReservation(kind=Kind.LODGING, title="Hotel Mermaid", start_local="2027-02-03T14:00")
    bad = ExtractedReservation(kind=Kind.OTHER, title="?", start_local="sometime next week")
    ids = iter(["r1", "r2"])
    rs = enrich.normalise_found([bad, good], lambda: next(ids), ingest_id="i")
    assert [(r.id, r.title) for r in rs] == [("r2", "Hotel Mermaid")]
    assert "sometime next week" in caplog.text


def test_normalise_found_with_nothing_found_is_no_travel() -> None:
    assert enrich.normalise_found([], lambda: "r", ingest_id="i") == []


def test_normalise_found_refuses_an_answer_with_nothing_readable() -> None:
    # What gemma4:26b-a4b-it-qat once made of a Trip.com hotel booking.
    junk = ExtractedReservation(
        kind=Kind.FLIGHT,
        title="hotel-self-cancel",
        provider="Trip.com",
        start_local="hotel-self-cancel",
        end_local="hotel-self-cancel",
        start_location="hotel-self-cancel",
        end_location="hotel-self-cancel",
        travelers=["hotel-self-cancel"],
    )
    with pytest.raises(enrich.NothingReadable, match="found 1 reservation but none"):
        enrich.normalise_found([junk], lambda: "r", ingest_id="i")


def test_ical_export() -> None:
    x = ExtractedReservation(
        kind=Kind.LODGING,
        title="Casa",
        start_local="2026-11-13T15:00",
        end_local="2026-11-17T11:00",
        end_timezone="Europe/Lisbon",
    )
    r = enrich.normalise(x, reservation_id="r1", ingest_id="i1")
    assert r is not None
    ics = calendar([Trip(id="t", owner="me", name="Lisbon", reservations=[r])], "test").decode()
    assert "DTSTART;VALUE=DATE:20261113" in ics and "UID:r1@triptych" in ics


def test_fill_timezones_from_arrival_flight() -> None:
    def r(kind: Kind, start: str, tz: str | None = None, end_tz: str | None = None) -> Reservation:
        return Reservation(
            id=start,
            kind=kind,
            title=kind.value,
            start_local=datetime.fromisoformat(start),
            start_tz=tz,
            end_tz=end_tz,
        )

    pre = r(Kind.RESTAURANT, "2026-11-11T19:00")
    out = r(Kind.FLIGHT, "2026-11-12T15:40", "America/Los_Angeles", "Europe/Lisbon")
    hotel = r(Kind.LODGING, "2026-11-13T15:00")
    rs = [pre, out, hotel]
    enrich.fill_timezones(rs)
    assert hotel.start_tz == "Europe/Lisbon"
    assert pre.start_tz == "America/Los_Angeles"


def _shanghai_trip() -> list[Reservation]:
    """A flight into China, then the G324 train as the model extracted it from a Trip.com
    confirmation: station names with no IATA codes, and no timezone."""
    flight = ExtractedReservation(
        kind=Kind.FLIGHT,
        title="MU 5401 PVG→CTU",
        start_local="2026-10-13T08:30",
        end_local="2026-10-13T11:50",
        start_iata="PVG",
        end_iata="CTU",
        service_number="MU5401",
    )
    train = ExtractedReservation(
        kind=Kind.RAIL,
        title="Chengdu East to Beijing West",
        provider="Trip.com",
        confirmation_code="1167733927549689",
        start_local="2026-10-15T15:02",
        end_local="2026-10-15T22:32",
        start_location="Chengdudong(Chengdu East)",
        end_location="Beijingxi(Beijing West)",
        service_number="G324",
    )
    rs = [enrich.normalise(x, reservation_id=x.title, ingest_id="i") for x in (flight, train)]
    assert all(rs)
    return [r for r in rs if r]


def test_train_without_timezone_departs_where_the_flight_arrived() -> None:
    rs = _shanghai_trip()
    train = rs[1]
    assert (train.start_tz, train.end_tz) == (None, None)
    enrich.fill_timezones(rs)
    assert (train.start_tz, train.end_tz) == ("Asia/Shanghai", "Asia/Shanghai")
    # The feed then says when it leaves in China time, not floating (shown in the viewer's zone).
    ics = calendar([Trip(id="t", owner="me", name="Shanghai", reservations=rs)], "test").decode()
    assert "DTSTART;TZID=Asia/Shanghai:20261015T150200" in ics
    assert "DTEND;TZID=Asia/Shanghai:20261015T223200" in ics


def test_lone_train_takes_its_city_timezone() -> None:
    train = ExtractedReservation(
        kind=Kind.RAIL,
        title="G324",
        start_local="2026-10-15T15:02",
        end_local="2026-10-15T22:32",
        city="Beijing",
    )
    r = enrich.normalise(train, reservation_id="r", ingest_id="i")
    assert r is not None
    enrich.fill_timezones([r])
    assert (r.start_tz, r.end_tz) == ("Asia/Shanghai", "Asia/Shanghai")


def test_cross_border_train_departs_from_previous_arrival() -> None:
    flight = ExtractedReservation(
        kind=Kind.FLIGHT, title="BA 286", start_local="2027-01-20T16:30", end_local="2027-01-21T10:40",
        start_iata="SFO", end_iata="LHR",
    )  # fmt: skip
    # The model's end_timezone is the city's, which for transport is where it arrives.
    eurostar = ExtractedReservation(
        kind=Kind.RAIL, title="Eurostar 9014", start_local="2027-01-22T08:31", end_local="2027-01-22T11:47",
        city="Paris", end_timezone="Europe/Paris",
    )  # fmt: skip
    rs = [enrich.normalise(x, reservation_id=x.title, ingest_id="i") for x in (flight, eurostar)]
    assert all(rs)
    rs = [r for r in rs if r]
    enrich.fill_timezones(rs)
    assert (rs[1].start_tz, rs[1].end_tz) == ("Europe/London", "Europe/Paris")


def test_hotel_takes_its_citys_timezone_over_the_models_guess() -> None:
    hotel = ExtractedReservation(
        kind=Kind.LODGING,
        title="Holiday Inn Express Shanghai Jing'an Temple by IHG",
        provider="Booking.com",
        confirmation_code="5424473414",
        start_local="2026-10-19T14:00",
        end_local="2026-10-21T12:00",
        address="No. 839 Yan an Middle Road, Jing'an, Shanghai, 200040, China",
        city="Shanghai",
        end_timezone="Asia/Hong_Kong",
    )
    r = enrich.normalise(hotel, reservation_id="r", ingest_id="i")
    assert r is not None
    enrich.fill_timezones([r])
    assert (r.start_tz, r.end_tz) == ("Asia/Shanghai", "Asia/Shanghai")
    # A city we can't place unambiguously keeps the model's zone.
    paris = r.model_copy(update={"city": "Paris", "start_tz": "Europe/Paris", "end_tz": "Europe/Paris"})
    enrich.fill_timezones([paris])
    assert paris.start_tz == "Europe/Paris"


def test_train_a_week_after_landing_departs_in_its_own_zone() -> None:
    """John's trip: BA031 lands in Hong Kong, then nothing until a train from Chengdu a week later."""
    flight = ExtractedReservation(
        kind=Kind.FLIGHT, title="BA031", start_local="2026-10-07T19:20", end_local="2026-10-08T15:25",
        start_iata="LHR", end_iata="HKG",
    )  # fmt: skip
    train = ExtractedReservation(
        kind=Kind.RAIL, title="Chengdu East to Beijing West", start_local="2026-10-15T15:02",
        end_local="2026-10-15T22:32", city="Beijing",
    )  # fmt: skip
    rs = [enrich.normalise(x, reservation_id=x.title, ingest_id="i") for x in (flight, train)]
    assert all(rs)
    rs = [r for r in rs if r]
    enrich.fill_timezones(rs)
    assert (rs[1].start_tz, rs[1].end_tz) == ("Asia/Shanghai", "Asia/Shanghai")


def test_country_codes_are_an_enum_in_the_schema() -> None:
    props = Extraction.model_json_schema()["$defs"]["ExtractedReservation"]["properties"]
    for key in ("country_code", "start_country_code"):
        enum = props[key]["anyOf"][0]["enum"]
        assert "CN" in enum and "GB" in enum and "Shanghai" not in enum
    x = ExtractedReservation(kind=Kind.RAIL, title="t", start_local="2026-10-15T15:02", country_code="ZZ")
    assert x.country_code is None


def test_timezones_are_canonical_iana_zones_in_the_schema() -> None:
    """The model once wrote Pacific/Wellington, which doesn't exist (it's Pacific/Auckland)."""
    props = Extraction.model_json_schema()["$defs"]["ExtractedReservation"]["properties"]
    for key in ("start_timezone", "end_timezone"):
        enum = props[key]["anyOf"][0]["enum"]
        assert "Pacific/Auckland" in enum and "Europe/Lisbon" in enum
        assert "Pacific/Wellington" not in enum and "US/Eastern" not in enum and "Etc/GMT+5" not in enum
    x = ExtractedReservation(
        kind=Kind.FLIGHT, title="t", start_local="2026-10-15T15:02",
        start_timezone="Pacific/Wellington", end_timezone="Pacific/Auckland",
    )  # fmt: skip
    assert (x.start_timezone, x.end_timezone) == (None, "Pacific/Auckland")


def test_airport_codes_are_three_letters_and_known() -> None:
    """A rail ticket's start_iata once came back as "na"."""
    props = Extraction.model_json_schema()["$defs"]["ExtractedReservation"]["properties"]
    for key in ("start_iata", "end_iata"):
        assert props[key]["anyOf"][0]["pattern"] == "^[A-Z]{3}$"
    for given, read in (("na", None), ("N/A", None), ("ZZZ", None), ("lhr", "LHR"), ("QQS", "QQS")):
        x = ExtractedReservation(kind=Kind.RAIL, title="t", start_local="2026-10-15T15:02", start_iata=given)
        assert x.start_iata == read, given


def test_train_departs_from_its_start_city() -> None:
    """Even after landing in Hong Kong the day before, a train that says it leaves Chengdu does."""
    flight = ExtractedReservation(
        kind=Kind.FLIGHT, title="BA031", start_local="2026-10-13T19:20", end_local="2026-10-14T15:25",
        start_iata="LHR", end_iata="HKG",
    )  # fmt: skip
    train = ExtractedReservation(
        kind=Kind.RAIL, title="G324", start_local="2026-10-15T15:02", end_local="2026-10-15T22:32",
        start_city="Chengdu", start_country_code="CN", city="Beijing", country_code="CN",
        end_timezone="Asia/Hong_Kong",
    )  # fmt: skip
    rs = [enrich.normalise(x, reservation_id=x.title, ingest_id="i") for x in (flight, train)]
    assert all(rs)
    rs = [r for r in rs if r]
    enrich.fill_timezones(rs)
    assert (rs[1].start_tz, rs[1].end_tz) == ("Asia/Shanghai", "Asia/Shanghai")


def test_cross_border_train_with_countries() -> None:
    eurostar = ExtractedReservation(
        kind=Kind.RAIL, title="Eurostar 9014", start_local="2027-01-22T08:31", end_local="2027-01-22T11:47",
        start_city="London", start_country_code="GB", city="Paris", country_code="FR",
    )  # fmt: skip
    r = enrich.normalise(eurostar, reservation_id="r", ingest_id="i")
    assert r is not None
    enrich.fill_timezones([r])
    assert (r.start_tz, r.end_tz) == ("Europe/London", "Europe/Paris")


def test_service_number_reads_the_old_flight_number_key() -> None:
    """Stored extraction runs and Restate journals from before the rename say flight_number."""
    x = ExtractedReservation.model_validate(
        {"kind": "rail", "title": "G324", "start_local": "2026-10-07T08:00", "flight_number": "G324"}
    )
    assert x.service_number == "G324"
    r = Reservation.model_validate(
        {
            "id": "r",
            "kind": "rail",
            "title": "G324",
            "start_local": "2026-10-07T08:00",
            "flight_number": "G324",
        }
    )
    assert r.service_number == "G324" and r.service_label == "Train"
    assert "service_number" in r.model_dump() and "flight_number" not in r.model_dump()


@pytest.mark.parametrize(
    ("provider", "title"),
    [
        ("LeShuttle", "LeShuttle"),
        ("Eurotunnel", "Folkestone → Calais"),
        (None, "Le Shuttle Folkestone to Calais"),
    ],
)
def test_le_shuttle_is_a_train_with_no_codes(provider: str | None, title: str) -> None:
    """Eurotunnel's LeShuttle carries cars through the Channel Tunnel: a train, though the model
    calls it a ferry. Its terminals have no codes, so Calais doesn't become its airport."""
    x = ExtractedReservation(
        kind=Kind.FERRY,
        title=title,
        provider=provider,
        confirmation_code="30873236",
        start_local="2026-12-05T11:22",
        end_local="2026-12-05T12:57",
        start_location="Folkestone",
        end_location="Calais",
        start_iata="LYX",
        end_iata="CQF",
        city="Calais",
        country_code="FR",
        start_city="Folkestone",
        start_country_code="GB",
    )
    assert (x.kind, x.start_iata, x.end_iata) == (Kind.RAIL, None, None)
    r = enrich.normalise(x, reservation_id="r", ingest_id="i")
    assert r is not None
    assert (r.kind, r.start_location, r.end_location, r.city) == (Kind.RAIL, "Folkestone", "Calais", "Calais")
    assert (r.start_tz, r.end_tz) == ("Europe/London", "Europe/Paris")


def test_other_ferries_stay_ferries() -> None:
    x = ExtractedReservation(
        kind=Kind.FERRY, title="Dover → Calais", provider="P&O Ferries", start_local="2026-12-05T11:00"
    )
    assert x.kind is Kind.FERRY


def test_ferry_keeps_its_ports_and_takes_city_timezones() -> None:
    """Ports have no IATA codes: one the model gives a ferry (Dublin's airport) is dropped, and the
    ports stay as written instead of becoming 'Dublin (DUB)'."""
    x = ExtractedReservation(
        kind=Kind.FERRY,
        title="Holyhead → Dublin",
        provider="Irish Ferries",
        start_local="2027-05-02T08:10",
        end_local="2027-05-02T11:25",
        start_location="Holyhead Port",
        end_location="Dublin Port",
        start_iata="HLY",
        end_iata="DUB",
        city="Dublin",
        country_code="IE",
        start_city="Holyhead",
        start_country_code="GB",
        service_number="W1",
    )
    assert (x.start_iata, x.end_iata) == (None, None)
    r = enrich.normalise(x, reservation_id="r", ingest_id="i")
    assert r is not None
    assert (r.start_location, r.end_location, r.city) == ("Holyhead Port", "Dublin Port", "Dublin")
    assert (r.start_tz, r.end_tz) == ("Europe/London", "Europe/Dublin")
    assert r.service_label == "Sailing"
    ics = calendar([Trip(id="t", owner="me", name="Dublin", reservations=[r])], "test").decode()
    assert "DTSTART;TZID=Europe/London:20270502T081000" in ics
    assert "DTEND;TZID=Europe/Dublin:20270502T112500" in ics
    assert "Sailing: W1" in ics


def test_ferry_without_timezone_departs_where_the_flight_arrived() -> None:
    flight = ExtractedReservation(
        kind=Kind.FLIGHT,
        title="A3 601 LHR→ATH",
        start_local="2027-07-10T07:00",
        end_local="2027-07-10T12:40",
        start_iata="LHR",
        end_iata="ATH",
    )
    ferry = ExtractedReservation(
        kind=Kind.FERRY,
        title="Piraeus → Santorini",
        start_local="2027-07-10T17:30",
        end_local="2027-07-10T22:15",
        start_location="Piraeus Port",
        end_location="Santorini (Thira) Port",
    )
    rs = [r for x in (flight, ferry) if (r := enrich.normalise(x, reservation_id=x.title, ingest_id="i"))]
    enrich.fill_timezones(rs)
    assert (rs[1].start_tz, rs[1].end_tz) == ("Europe/Athens", "Europe/Athens")


def test_a_zone_from_the_wrong_country_is_not_the_models_to_give() -> None:
    # Somewhere neither our places data nor its country's zones place (the US has many), so the
    # model's zone is all there is: unless it's another country's.
    def lodge(zone: str) -> Reservation | None:
        x = ExtractedReservation(
            kind=Kind.LODGING, title="Motel", start_local="2026-12-01T15:00", city="Smalltown",
            country_code="US", end_timezone=zone,
        )  # fmt: skip
        return enrich.normalise(x, reservation_id="r", ingest_id="i")

    kept, dropped = lodge("America/Denver"), lodge("Atlantic/South_Georgia")
    assert kept is not None and kept.start_tz == kept.end_tz == "America/Denver"
    assert dropped is not None and dropped.start_tz is dropped.end_tz is None  # fill_timezones' to find
    ferry = ExtractedReservation(
        kind=Kind.FERRY, title="Ferry", start_local="2026-12-03T09:00", start_city="Smalltown",
        start_country_code="US", start_timezone="Europe/London", city="Smalltown", country_code="US",
        end_timezone="America/Chicago",
    )  # fmt: skip
    r = enrich.normalise(ferry, reservation_id="f", ingest_id="i")
    assert r is not None and (r.start_tz, r.end_tz) == (None, "America/Chicago")  # where it lands


def test_fill_timezones_places_a_city_by_its_country() -> None:
    hotel = Reservation(
        id="h", kind=Kind.LODGING, title="Hotel", start_local=datetime(2026, 12, 1, 15), city="Paris",
        country_code="FR", start_tz="America/Chicago", end_tz="America/Chicago",
    )  # fmt: skip
    enrich.fill_timezones([hotel])
    assert hotel.start_tz == hotel.end_tz == "Europe/Paris"


def heic() -> bytes:
    """A small HEIC, like an iPhone photo."""
    buf = io.BytesIO()
    pillow_heif.from_pillow(Image.new("RGB", (64, 48), "red")).save(buf, format="HEIF")
    return buf.getvalue()


@pytest.mark.parametrize("content_type", ["image/heic", "application/octet-stream"])
def test_uploaded_heic_reaches_the_model_as_jpeg(content_type: str) -> None:
    req = IngestRequest(
        user="me@example.com",
        source="upload",
        filename="IMG_0001.HEIC",
        content_type=content_type,
        data_b64=base64.b64encode(heic()).decode(),
        received_at=datetime(2026, 10, 23, tzinfo=UTC),
    )
    [image] = parsing.parse(req).images_b64
    with Image.open(io.BytesIO(base64.b64decode(image))) as jpeg:
        assert (jpeg.format, jpeg.size) == ("JPEG", (64, 48))


def test_heic_attachment_reaches_the_model_as_jpeg() -> None:
    msg = EmailMessage()
    msg["Subject"] = "Boarding pass"
    msg.set_content("See attached.")
    msg.add_attachment(heic(), maintype="image", subtype="heic", filename="pass.heic")
    req = IngestRequest(
        user="me@example.com",
        source="email",
        data_b64=base64.b64encode(msg.as_bytes()).decode(),
        received_at=datetime(2026, 10, 23, tzinfo=UTC),
    )
    [image] = parsing.parse(req).images_b64
    assert base64.b64decode(image).startswith(b"\xff\xd8")  # JPEG


def test_other_images_go_to_the_model_as_they_are() -> None:
    buf = io.BytesIO()
    Image.new("RGB", (8, 8)).save(buf, format="PNG")
    data_b64 = base64.b64encode(buf.getvalue()).decode()
    req = IngestRequest(
        user="me@example.com",
        source="upload",
        content_type="image/png",
        data_b64=data_b64,
        received_at=datetime(2026, 10, 23, tzinfo=UTC),
    )
    assert parsing.parse(req).images_b64 == [data_b64]
