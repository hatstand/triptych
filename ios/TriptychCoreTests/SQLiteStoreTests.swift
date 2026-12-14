import Foundation
import XCTest
@testable import TriptychCore

final class SQLiteStoreTests: XCTestCase {
    private func makeTempDBURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("triptych-test-\(UUID().uuidString).sqlite")
    }

    private func sampleReservation(id: String, title: String, day: Int = 10) -> Reservation {
        Reservation(
            id: id,
            kind: .activity,
            title: title,
            startLocal: LocalDateTime(year: 2026, month: 6, day: day, hour: 10, minute: 0),
            startTz: "Europe/London",
            city: "London"
        )
    }

    private func sampleSnapshot(trips: [TripEnvelope], notifications: [AppNotification] = []) -> SyncSnapshot {
        SyncSnapshot(
            user: UserProfile(id: "u1", email: "me@example.com"),
            inboundAddress: "plans@example.com",
            evalSharingAvailable: true,
            serverTime: Date(),
            trips: trips,
            invites: [TripInvite(tripId: "inv-1", tripName: "Rome", role: .view, invitedBy: "a@b.com")],
            inbox: [InboxItem(ingestId: "ing-1", source: .email, label: "Hotel", receivedAt: Date(), state: .noTravel, reclassifiable: true)],
            notifications: notifications
        )
    }

    func testWALModeMigrationsAndPersistenceAcrossReopen() async throws {
        let dbURL = makeTempDBURL()
        defer {
            try? FileManager.default.removeItem(at: dbURL)
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: dbURL.path + "-wal"))
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: dbURL.path + "-shm"))
        }

        let hookCalls = LockBox<Int>(0)
        let store1 = SQLiteStore(databaseURL: dbURL) { _ in
            hookCalls.withLock { $0 += 1 }
            return {}
        }

        try await store1.openIfNeeded()
        let mode = try await store1.journalMode()
        let version = try await store1.schemaVersion()
        XCTAssertEqual(mode.lowercased(), "wal")
        XCTAssertEqual(version, SQLiteStore.currentSchemaVersion)

        let trip = Trip(id: "t1", owner: "u1", name: "London", reservations: [sampleReservation(id: "r1", title: "Museum")])
        let snap = sampleSnapshot(trips: [TripEnvelope(trip: trip, role: .owner)])
        try await store1.seedSnapshot(snap, lastViewedTripId: "t1")
        XCTAssertGreaterThan(hookCalls.withLock { $0 }, 0, "Background task hook should wrap write transactions")

        // Re-open with a brand-new SQLiteStore instance
        let store2 = SQLiteStore(databaseURL: dbURL)
        let cached = try await store2.loadCachedSnapshot()
        XCTAssertEqual(cached.trips.count, 1)
        XCTAssertEqual(cached.trips.first?.trip.name, "London")
        XCTAssertEqual(cached.trips.first?.trip.reservations.first?.title, "Museum")
        XCTAssertEqual(cached.appState.lastViewedTripId, "t1")
    }

    func testDeletingLastReservationRemovesTripAndClearsLastViewed() async throws {
        let store = SQLiteStore(inMemory: true)
        let trip = Trip(id: "t1", owner: "u1", name: "Solo", reservations: [sampleReservation(id: "r1", title: "Only Item")])
        try await store.seedSnapshot(sampleSnapshot(trips: [TripEnvelope(trip: trip, role: .owner)]), lastViewedTripId: "t1")

        _ = try await store.enqueueDeleteReservation(tripId: "t1", reservationId: "r1")

        let cached = try await store.loadCachedSnapshot()
        XCTAssertTrue(cached.trips.isEmpty, "Deleting the last reservation must remove the trip locally")
        XCTAssertNil(cached.appState.lastViewedTripId, "Deleting the viewed trip must clear last_viewed_trip_id")
        XCTAssertEqual(cached.mutations.count, 1)
        XCTAssertEqual(cached.mutations.first?.kind, .deleteReservation)
    }

    func testPostMergeOnlyTripIdRedirectPreservesPreMergeOrder() async throws {
        let store = SQLiteStore(inMemory: true)
        let t1 = Trip(id: "t1", owner: "u1", name: "Trip A", reservations: [sampleReservation(id: "r1", title: "Flight A")])
        let t2 = Trip(id: "t2", owner: "u1", name: "Trip B", reservations: [sampleReservation(id: "r2", title: "Flight B", day: 12)])
        try await store.seedSnapshot(sampleSnapshot(trips: [
            TripEnvelope(trip: t1, role: .owner),
            TripEnvelope(trip: t2, role: .owner),
        ]))

        // 1. Pre-merge edit on t1
        let m1 = try await store.enqueuePatchReservation(
            tripId: "t1",
            reservationId: "r1",
            patch: ReservationPatch(title: "Flight A Edited")
        )
        // 2. Merge t1 into t2
        let m2 = try await store.enqueueMergeTrips(tripId: "t1", into: "t2")
        // 3. Post-merge edit referencing old t1 must redirect to t2!
        let m3 = try await store.enqueuePatchReservation(
            tripId: "t1",
            reservationId: "r1",
            patch: ReservationPatch(notes: .set("Window seat"))
        )

        XCTAssertEqual(m1.tripId, "t1", "Pre-merge mutation must retain original trip_id")
        XCTAssertEqual(m2.tripId, "t1")
        XCTAssertEqual(m3.tripId, "t2", "Post-merge mutation must redirect to merge target trip_id")

        // Verify local state has merged trip t2 with both edits applied
        let cached = try await store.loadCachedSnapshot()
        XCTAssertEqual(cached.trips.count, 1)
        XCTAssertEqual(cached.trips[0].trip.id, "t2")
        let r1 = cached.trips[0].trip.reservations.first { $0.id == "r1" }
        XCTAssertEqual(r1?.title, "Flight A Edited")
        XCTAssertEqual(r1?.notes, "Window seat")
    }

    func testDismissNotificationsUpToPreservesNewerAlerts() async throws {
        let store = SQLiteStore(inMemory: true)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let n1 = AppNotification(id: "n1", at: t0, text: "Old alert")
        let n2 = AppNotification(id: "n2", at: t0.addingTimeInterval(600), text: "Newer alert")
        try await store.seedSnapshot(sampleSnapshot(trips: [], notifications: [n1, n2]))

        _ = try await store.enqueueDismissNotifications(upTo: t0)
        let cached = try await store.loadCachedSnapshot()
        XCTAssertEqual(cached.notifications.map(\.id), ["n2"])
    }
}
