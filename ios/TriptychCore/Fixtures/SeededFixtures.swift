import Foundation

/// Deterministic fixtures for DEBUG offline demo, XCUITests, and Simulator verification.
public enum SeededFixtures {
    public static let demoUser = UserProfile(
        id: "demo-user-0001",
        email: "david@example.com",
        waitlisted: false
    )

    public static let ongoingTripId = "trip-ongoing-japan"
    public static let upcomingTripId = "trip-upcoming-lisbon"
    public static let sharedTripId = "trip-shared-alps"
    public static let pastTripId = "trip-past-london"

    /// Builds a rich multi-trip snapshot anchored relative to `now` so the ongoing trip spans
    /// 14 days (`today - 4` through `today + 9`), making ongoing-trip resume and scroll-to-today
    /// clearly observable on a long multi-day timeline.
    public static func demoSnapshot(now: Date = Date(), timeZone: TimeZone = .current) -> SyncSnapshot {
        let londonTz = "Europe/London"
        let tokyoTz = "Asia/Tokyo"
        let tokyoZone = TimeZone(identifier: tokyoTz) ?? timeZone
        let today = LocalDate(date: now, timeZone: tokyoZone)

        // 1. Ongoing 14-day Japan trip (starts today - 4, ends today + 9)
        let dStart = today.addingDays(-4)
        var japanRes: [Reservation] = [
            // Connecting flight journey with airport change LHR -> LGW -> NRT
            Reservation(
                id: "res-jp-flight-1",
                kind: .flight,
                title: "BA 452 MAN → LHR",
                provider: "British Airways",
                confirmationCode: "JP84KQ",
                startLocal: LocalDateTime(date: dStart, hour: 8, minute: 15),
                startTz: londonTz,
                endLocal: LocalDateTime(date: dStart, hour: 9, minute: 30),
                endTz: londonTz,
                startLocation: "Manchester (MAN)",
                endLocation: "London (LHR)",
                city: "London",
                serviceNumber: "BA 452",
                seat: "12A",
                travelers: ["David"],
                notes: "Terminal 5 arrival"
            ),
            Reservation(
                id: "res-jp-flight-2",
                kind: .flight,
                title: "JL 44 LGW → NRT",
                provider: "Japan Airlines",
                confirmationCode: "JP84KQ",
                startLocal: LocalDateTime(date: dStart, hour: 13, minute: 45),
                startTz: londonTz,
                endLocal: LocalDateTime(date: dStart.addingDays(1), hour: 9, minute: 20),
                endTz: tokyoTz,
                startLocation: "London (LGW)",
                endLocation: "Tokyo (NRT)",
                city: "Tokyo",
                serviceNumber: "JL 44",
                seat: "22K",
                travelers: ["David"],
                notes: "Transfer from Heathrow to Gatwick"
            ),
            Reservation(
                id: "res-jp-hotel-tokyo",
                kind: .lodging,
                title: "Hotel Koe Tokyo",
                provider: "Hotel Koe",
                confirmationCode: "HTL-9912",
                startLocal: LocalDateTime(date: dStart.addingDays(1), hour: 15, minute: 0),
                startTz: tokyoTz,
                endLocal: LocalDateTime(date: today.addingDays(2), hour: 11, minute: 0),
                endTz: tokyoTz,
                address: "3-7 Udagawacho, Shibuya-ku, Tokyo",
                city: "Tokyo",
                travelers: ["David"],
                notes: "King room, breakfast included"
            ),
        ]

        // Populate intermediate days so the timeline is genuinely long & scrollable
        let dailyEvents: [(Int, ReservationKind, String, String?, Int, Int, String?)] = [
            (-2, .restaurant, "Afuri Ramen Harajuku", "Afuri", 12, 30, "Shibuya"),
            (-2, .activity, "Meiji Jingu Shrine Walk", nil, 15, 0, "Tokyo"),
            (-1, .activity, "teamLab Borderless", "teamLab", 10, 30, "Tokyo"),
            (-1, .restaurant, "Sushi Dai Toyosu", "Sushi Dai", 18, 30, "Tokyo"),
            (0, .activity, "Tsukiji Outer Market Tour", "Tokyo Walks", 9, 30, "Tokyo"),
            (0, .restaurant, "Narisawa Dinner", "Narisawa", 19, 0, "Tokyo"),
            (1, .activity, "Ghibli Museum", "Studio Ghibli", 11, 0, "Tokyo"),
            (2, .rail, "Nozomi 23 Tokyo → Kyoto", "JR Central", 12, 10, "Kyoto"),
            (2, .lodging, "Ace Hotel Kyoto", "Ace Hotel", 15, 0, "Kyoto"),
            (3, .activity, "Fushimi Inari Sunrise", nil, 7, 30, "Kyoto"),
            (4, .restaurant, "Kikunoi Honten", "Kikunoi", 18, 0, "Kyoto"),
            (5, .activity, "Arashiyama Bamboo Grove", nil, 9, 0, "Kyoto"),
            (6, .car, "Toyota Rent a Car Nara Daytrip", "Toyota", 8, 30, "Kyoto"),
            (7, .ferry, "Miyajima Ferry Crossing", "JR West Ferry", 10, 15, "Hiroshima"),
            (8, .activity, "Peace Memorial Museum", nil, 13, 0, "Hiroshima"),
            (9, .flight, "JL 43 HND → LHR", "Japan Airlines", 11, 20, "London"),
        ]

        for (idx, ev) in dailyEvents.enumerated() {
            let day = today.addingDays(ev.0)
            let isHotel = ev.1 == .lodging
            let isReturnFlight = ev.1 == .flight
            let endLocal: LocalDateTime?
            let endTz: String?
            if isHotel {
                endLocal = LocalDateTime(date: today.addingDays(7), hour: 11, minute: 0)
                endTz = tokyoTz
            } else if isReturnFlight {
                endLocal = LocalDateTime(date: day, hour: 15, minute: 40)
                endTz = londonTz
            } else if ev.1.isTransport {
                endLocal = LocalDateTime(date: day, hour: min(23, ev.4 + 2), minute: ev.5)
                endTz = tokyoTz
            } else {
                endLocal = nil
                endTz = nil
            }
            japanRes.append(Reservation(
                id: "res-jp-day-\(idx)",
                kind: ev.1,
                title: ev.2,
                provider: ev.3,
                confirmationCode: ev.1 == .restaurant || ev.1 == .lodging || ev.1.isTransport ? "CONF-\(100 + idx)" : nil,
                startLocal: LocalDateTime(date: day, hour: ev.4, minute: ev.5),
                startTz: tokyoTz,
                endLocal: endLocal,
                endTz: endTz,
                startLocation: ev.1 == .rail ? "Tokyo Station" : (isReturnFlight ? "Tokyo (HND)" : nil),
                endLocation: ev.1 == .rail ? "Kyoto Station" : (isReturnFlight ? "London (LHR)" : nil),
                city: ev.6,
                serviceNumber: ev.1 == .rail ? "Nozomi 23" : (isReturnFlight ? "JL 43" : nil)
            ))
        }

        let japanPhoto = TripPhoto(
            file: "File:Tokyo Tower at dusk.jpg",
            pageUrl: "https://commons.wikimedia.org/wiki/File:Tokyo_Tower_at_dusk.jpg",
            artist: "Kakidai",
            licence: "CC BY-SA 4.0",
            licenceUrl: "https://creativecommons.org/licenses/by-sa/4.0",
            version: "v1-japan",
            aspect: 1.5,
            subject: [0.35, 0.12, 0.65, 0.78]
        )

        let japanTrip = Trip(
            id: ongoingTripId,
            owner: demoUser.id,
            name: "Japan Autumn",
            destination: "Tokyo & Kyoto",
            reservations: japanRes,
            photo: japanPhoto
        )

        // 2. Upcoming Lisbon trip
        let lisbonStart = today.addingDays(28)
        let lisbonTrip = Trip(
            id: upcomingTripId,
            owner: demoUser.id,
            name: "Lisbon Long Weekend",
            destination: "Lisbon",
            reservations: [
                Reservation(
                    id: "res-lis-1",
                    kind: .flight,
                    title: "TP 1353 LHR → LIS",
                    provider: "TAP Air Portugal",
                    confirmationCode: "LIS442",
                    startLocal: LocalDateTime(date: lisbonStart, hour: 10, minute: 20),
                    startTz: "Europe/London",
                    endLocal: LocalDateTime(date: lisbonStart, hour: 13, minute: 5),
                    endTz: "Europe/Lisbon",
                    startLocation: "London (LHR)",
                    endLocation: "Lisbon (LIS)",
                    city: "Lisbon",
                    serviceNumber: "TP 1353",
                    seat: "8C"
                ),
                Reservation(
                    id: "res-lis-2",
                    kind: .lodging,
                    title: "Casa do Miradouro",
                    provider: "Casa do Miradouro",
                    confirmationCode: "MIR-882",
                    startLocal: LocalDateTime(date: lisbonStart, hour: 15, minute: 0),
                    startTz: "Europe/Lisbon",
                    endLocal: LocalDateTime(date: lisbonStart.addingDays(3), hour: 11, minute: 0),
                    endTz: "Europe/Lisbon",
                    address: "Rua da Rosa 112, Lisbon",
                    city: "Lisbon"
                ),
            ]
        )

        // 3. Shared Alps trip (role: edit)
        let alpsStart = today.addingDays(55)
        let alpsTrip = Trip(
            id: sharedTripId,
            owner: "other-owner-2",
            name: "Swiss Alps Rail",
            destination: "Zermatt",
            reservations: [
                Reservation(
                    id: "res-alps-1",
                    kind: .rail,
                    title: "Glacier Express",
                    provider: "SBB",
                    confirmationCode: "SBB-771",
                    startLocal: LocalDateTime(date: alpsStart, hour: 9, minute: 15),
                    startTz: "Europe/Zurich",
                    endLocal: LocalDateTime(date: alpsStart, hour: 13, minute: 40),
                    endTz: "Europe/Zurich",
                    startLocation: "Zurich HB",
                    endLocation: "Zermatt",
                    city: "Zermatt",
                    serviceNumber: "GEX 903"
                ),
            ]
        )

        // 4. Past London trip
        let pastStart = today.addingDays(-45)
        let pastTrip = Trip(
            id: pastTripId,
            owner: demoUser.id,
            name: "Edinburgh Fringe",
            destination: "Edinburgh",
            reservations: [
                Reservation(
                    id: "res-edi-1",
                    kind: .rail,
                    title: "LNER KGX → EDB",
                    provider: "LNER",
                    confirmationCode: "EDI-301",
                    startLocal: LocalDateTime(date: pastStart, hour: 9, minute: 0),
                    startTz: "Europe/London",
                    endLocal: LocalDateTime(date: pastStart, hour: 13, minute: 20),
                    endTz: "Europe/London",
                    startLocation: "London King's Cross",
                    endLocation: "Edinburgh Waverley",
                    city: "Edinburgh",
                    serviceNumber: "1S10"
                ),
            ]
        )

        return SyncSnapshot(
            user: demoUser,
            inboundAddress: "plans@purplehatstands.com",
            evalSharingAvailable: true,
            serverTime: now,
            trips: [
                TripEnvelope(
                    trip: japanTrip,
                    role: .owner,
                    sources: [TripSource(ingestId: "ing-jp-1", label: "JAL E-Ticket Confirmation")],
                    members: [TripMember(email: "alex@example.com", role: .edit, accepted: true)]
                ),
                TripEnvelope(trip: lisbonTrip, role: .owner),
                TripEnvelope(trip: alpsTrip, role: .edit, sharedBy: "alex@example.com", inFeed: true),
                TripEnvelope(trip: pastTrip, role: .owner),
            ],
            invites: [
                TripInvite(
                    tripId: "trip-invite-rome",
                    tripName: "Rome Spring Break",
                    role: .view,
                    invitedBy: "sam@example.com"
                ),
            ],
            inbox: [
                InboxItem(
                    ingestId: "ing-jp-1",
                    source: .email,
                    label: "JAL E-Ticket Confirmation",
                    receivedAt: now.addingTimeInterval(-3600 * 12),
                    state: .done,
                    tripIds: [ongoingTripId]
                ),
                InboxItem(
                    ingestId: "ing-newsletter",
                    source: .email,
                    label: "Hotel Deals Weekly",
                    receivedAt: now.addingTimeInterval(-3600 * 3),
                    state: .noTravel,
                    reclassifiable: true
                ),
            ],
            notifications: [
                AppNotification(
                    id: "notif-1",
                    at: now.addingTimeInterval(-1800),
                    tripId: ongoingTripId,
                    text: "Added Narisawa Dinner to Japan Autumn"
                ),
            ]
        )
    }
}
