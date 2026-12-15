import SwiftUI
import UIKit
import XCTest
@testable import TriptychApp
@testable import TriptychCore

@MainActor
final class TripsListSnapshotTests: SnapshotTestCase {
    func testTripsListPopulatedLight() {
        seedSignedInDemoState()
        let view = NavigationStack {
            TripsListView(model: model)
        }
        assertViewSnapshot(view, named: "tripsList_populated_light", style: .light)
    }

    func testTripsListPopulatedDark() {
        seedSignedInDemoState()
        let view = NavigationStack {
            TripsListView(model: model)
        }
        assertViewSnapshot(view, named: "tripsList_populated_dark", style: .dark)
    }

    func testTripsListEmptyLight() {
        store.seedStateForTesting(
            isLoaded: true,
            authState: .signedIn(demoSnapshot.user),
            trips: [],
            invites: [],
            inbox: [],
            notifications: [],
            syncStatus: SyncStatusSnapshot(isOnline: true, isSyncing: false),
            inboundAddress: demoSnapshot.inboundAddress,
            evalSharingAvailable: true
        )
        let view = NavigationStack {
            TripsListView(model: model)
        }
        assertViewSnapshot(view, named: "tripsList_empty_light", style: .light)
    }
}
