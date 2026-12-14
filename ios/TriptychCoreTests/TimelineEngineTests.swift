import Foundation
import XCTest
@testable import TriptychCore

final class TimelineEngineTests: XCTestCase {
    private struct GoldenFile: Decodable {
        let version: Int
        let cases: [GoldenCase]
    }

    private struct GoldenCase: Decodable {
        let name: String
        let description: String
        let reservations: [Reservation]
        let expectedDays: [GoldenDay]
    }

    private struct GoldenDay: Decodable {
        let date: LocalDate
        let items: [GoldenItem]
    }

    private struct GoldenConnection: Decodable {
        let arrive: String
        let depart: String
        let waitMinutes: Int
        let waitFormatted: String
        let changes: Bool
        let label: String
        let `where`: String
        let warning: String?
    }

    private struct GoldenItem: Decodable {
        let type: String
        // reservation / stay
        let reservationId: String?
        // stay
        let checkout: Bool?
        let nights: Int?
        let date: LocalDate?
        let time: LocalDateTime?
        let tz: String?
        // journey
        let kind: ReservationKind?
        let legIds: [String]?
        let summary: String?
        let stops: [String]?
        let durationMinutes: Int?
        let durationFormatted: String?
        let connections: [GoldenConnection]?
    }

    private func loadGoldenFixture() throws -> GoldenFile {
        // Locate tests/fixtures/journeys_golden.json relative to this source file
        let thisFile = URL(fileURLWithPath: #filePath)
        let repoRoot = thisFile
            .deletingLastPathComponent() // TriptychCoreTests
            .deletingLastPathComponent() // ios
            .deletingLastPathComponent() // repo root
        let fixtureURL = repoRoot.appendingPathComponent("tests/fixtures/journeys_golden.json")
        let data = try Data(contentsOf: fixtureURL)
        return try TriptychJSON.makeDecoder().decode(GoldenFile.self, from: data)
    }

    func testGoldenFixtureParityAllCases() async throws {
        let golden = try loadGoldenFixture()
        XCTAssertEqual(golden.version, 1)
        XCTAssertGreaterThanOrEqual(golden.cases.count, 10, "Expected comprehensive golden fixture cases")

        let engine = TimelineEngine()
        for testCase in golden.cases {
            let days = await engine.buildAsync(reservations: testCase.reservations)
            XCTAssertEqual(
                days.count,
                testCase.expectedDays.count,
                "Day count mismatch in case '\(testCase.name)': \(testCase.description)"
            )

            for (actualDay, expectedDay) in zip(days, testCase.expectedDays) {
                XCTAssertEqual(actualDay.date, expectedDay.date, "Date mismatch in case '\(testCase.name)'")
                XCTAssertEqual(
                    actualDay.items.count,
                    expectedDay.items.count,
                    "Item count mismatch on \(expectedDay.date) in case '\(testCase.name)'"
                )

                for (actualItem, expectedItem) in zip(actualDay.items, expectedDay.items) {
                    switch (expectedItem.type, actualItem) {
                    case ("reservation", .reservation(let r)):
                        XCTAssertEqual(r.id, expectedItem.reservationId, "Reservation ID mismatch in '\(testCase.name)'")

                    case ("stay", .stay(let s)):
                        XCTAssertEqual(s.hotel.id, expectedItem.reservationId, "Stay hotel ID mismatch in '\(testCase.name)'")
                        XCTAssertEqual(s.isCheckout, expectedItem.checkout, "Stay checkout flag mismatch in '\(testCase.name)'")
                        XCTAssertEqual(s.nights, expectedItem.nights, "Stay nights mismatch in '\(testCase.name)'")
                        XCTAssertEqual(s.date, expectedItem.date, "Stay date mismatch in '\(testCase.name)'")
                        XCTAssertEqual(s.time, expectedItem.time, "Stay time mismatch in '\(testCase.name)'")
                        XCTAssertEqual(s.tz, expectedItem.tz, "Stay tz mismatch in '\(testCase.name)'")

                    case ("journey", .journey(let j)):
                        XCTAssertEqual(j.kind, expectedItem.kind, "Journey kind mismatch in '\(testCase.name)'")
                        XCTAssertEqual(j.legs.map(\.id), expectedItem.legIds, "Journey leg_ids mismatch in '\(testCase.name)'")
                        XCTAssertEqual(j.summary, expectedItem.summary, "Journey summary mismatch in '\(testCase.name)'")
                        XCTAssertEqual(j.stops, expectedItem.stops, "Journey stops mismatch in '\(testCase.name)'")
                        XCTAssertEqual(j.durationMinutes, expectedItem.durationMinutes, "Journey duration_minutes mismatch in '\(testCase.name)'")
                        XCTAssertEqual(j.durationFormatted, expectedItem.durationFormatted, "Journey duration_formatted mismatch in '\(testCase.name)'")

                        let expConns = expectedItem.connections ?? []
                        XCTAssertEqual(j.connections.count, expConns.count, "Connections count mismatch in '\(testCase.name)'")
                        for (ac, ec) in zip(j.connections, expConns) {
                            XCTAssertEqual(ac.arrive, ec.arrive, "Connection arrive mismatch in '\(testCase.name)'")
                            XCTAssertEqual(ac.depart, ec.depart, "Connection depart mismatch in '\(testCase.name)'")
                            XCTAssertEqual(ac.waitMinutes, ec.waitMinutes, "Connection wait_minutes mismatch in '\(testCase.name)'")
                            XCTAssertEqual(ac.waitFormatted, ec.waitFormatted, "Connection wait_formatted mismatch in '\(testCase.name)'")
                            XCTAssertEqual(ac.changes, ec.changes, "Connection changes mismatch in '\(testCase.name)'")
                            XCTAssertEqual(ac.label, ec.label, "Connection label mismatch in '\(testCase.name)'")
                            XCTAssertEqual(ac.whereDescription, ec.`where`, "Connection where mismatch in '\(testCase.name)'")
                            XCTAssertEqual(ac.warning, ec.warning, "Connection warning mismatch in '\(testCase.name)'")
                        }

                    default:
                        XCTFail("Type mismatch in '\(testCase.name)': expected \(expectedItem.type), got \(actualItem)")
                    }
                }
            }
        }
    }

    func testIATACityIndexLoadsAndMatchesSameCity() async {
        let result = await Task.detached {
            let idx = IATACityIndex.shared
            return (
                idx.count,
                idx.sameCity("LHR", "LGW"),
                idx.sameCity("LHR", "QQS"),
                idx.sameCity("JFK", "EWR"),
                idx.sameCity("LHR", "JFK"),
                idx.sameCity("ZZZ", "ZZZ")
            )
        }.value

        XCTAssertGreaterThan(result.0, 5000, "iata_cities.tsv should load thousands of IATA codes")
        XCTAssertTrue(result.1, "LHR and LGW share LON")
        XCTAssertTrue(result.2, "LHR and St Pancras (QQS) share LON")
        XCTAssertTrue(result.3, "JFK and EWR share NYC")
        XCTAssertFalse(result.4, "LHR and JFK are in different cities")
        XCTAssertFalse(result.5, "Unknown IATA codes must never match")
    }

    func testFormatDuration() {
        XCTAssertEqual(TimelineEngine.formatDuration(45 * 60), "45m")
        XCTAssertEqual(TimelineEngine.formatDuration((2 * 60 + 5) * 60), "2h 05m")
        XCTAssertEqual(TimelineEngine.formatDuration((27 * 60) * 60), "1d 3h")
        XCTAssertEqual(TimelineEngine.formatDuration(-100), "0m")
    }

    func testTzAbbreviationUsesPassedZoneIndependentOfSystemTimeZone() {
        let winter = LocalDateTime(year: 2026, month: 12, day: 14, hour: 9, minute: 30)
        let summer = LocalDateTime(year: 2026, month: 7, day: 14, hour: 9, minute: 30)

        XCTAssertEqual(TimelineEngine.tzAbbreviation(winter, tz: "Europe/London"), "GMT")
        XCTAssertEqual(TimelineEngine.tzAbbreviation(summer, tz: "Europe/London"), "BST")
        XCTAssertEqual(TimelineEngine.tzAbbreviation(winter, tz: "Asia/Tokyo"), "JST")
        XCTAssertEqual(TimelineEngine.tzAbbreviation(summer, tz: "Asia/Tokyo"), "JST")
        XCTAssertEqual(TimelineEngine.tzAbbreviation(winter, tz: "America/New_York"), "EST")
        XCTAssertEqual(TimelineEngine.tzAbbreviation(summer, tz: "America/New_York"), "EDT")
        XCTAssertEqual(TimelineEngine.tzAbbreviation(winter, tz: nil), "")
        XCTAssertEqual(TimelineEngine.tzAbbreviation(winter, tz: "Invalid/Zone"), "")

        // Also assert SeededFixtures Japan Autumn reservations carry Europe/London & Asia/Tokyo (never host TZ)
        let demo = SeededFixtures.demoSnapshot()
        let japan = demo.trips.first { $0.trip.id == SeededFixtures.ongoingTripId }?.trip
        let outbound1 = japan?.reservations.first { $0.id == "res-jp-flight-1" }
        let outbound2 = japan?.reservations.first { $0.id == "res-jp-flight-2" }
        let hotel = japan?.reservations.first { $0.id == "res-jp-hotel-tokyo" }
        XCTAssertEqual(outbound1?.startTz, "Europe/London")
        XCTAssertEqual(outbound1?.endTz, "Europe/London")
        XCTAssertEqual(outbound2?.startTz, "Europe/London")
        XCTAssertEqual(outbound2?.endTz, "Asia/Tokyo")
        XCTAssertEqual(hotel?.startTz, "Asia/Tokyo")
        XCTAssertEqual(hotel?.endTz, "Asia/Tokyo")
    }
}
