import SwiftUI
import UIKit
import XCTest
@testable import TriptychApp
@testable import TriptychCore

@MainActor
final class TripDetailSnapshotTests: SnapshotTestCase {
    func testTripDetailOngoingJapanLight() async throws {
        seedSignedInDemoState()
        let japan = try XCTUnwrap(store.tripEnvelope(id: SeededFixtures.ongoingTripId)?.trip)
        let days = await store.buildTimeline(for: japan)
        let view = NavigationStack {
            TripDetailView(
                model: model,
                tripId: japan.id,
                scrollToTodayOnAppear: false,
                initialDays: days
            )
        }
        assertViewSnapshot(view, named: "tripDetail_japan_light", style: .light)
    }

    func testTripDetailOngoingJapanDark() async throws {
        seedSignedInDemoState()
        let japan = try XCTUnwrap(store.tripEnvelope(id: SeededFixtures.ongoingTripId)?.trip)
        let days = await store.buildTimeline(for: japan)
        let view = NavigationStack {
            TripDetailView(
                model: model,
                tripId: japan.id,
                scrollToTodayOnAppear: false,
                initialDays: days
            )
        }
        assertViewSnapshot(view, named: "tripDetail_japan_dark", style: .dark)
    }

    func testTripDetailUpcomingLisbonLight() async throws {
        seedSignedInDemoState()
        let lisbon = try XCTUnwrap(store.tripEnvelope(id: SeededFixtures.upcomingTripId)?.trip)
        let days = await store.buildTimeline(for: lisbon)
        let view = NavigationStack {
            TripDetailView(
                model: model,
                tripId: lisbon.id,
                scrollToTodayOnAppear: false,
                initialDays: days
            )
        }
        assertViewSnapshot(view, named: "tripDetail_lisbon_light", style: .light)
    }
}
