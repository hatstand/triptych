import SwiftUI
import UIKit
import XCTest
@testable import TriptychApp
@testable import TriptychCore

@MainActor
final class SheetsAndSettingsSnapshotTests: SnapshotTestCase {
    func testInboxSheetLight() {
        seedSignedInDemoState()
        assertViewSnapshot(InboxSheet(model: model), named: "inbox_light", style: .light)
    }

    func testInboxSheetDark() {
        seedSignedInDemoState()
        assertViewSnapshot(InboxSheet(model: model), named: "inbox_dark", style: .dark)
    }

    func testAddPlansSheetLight() {
        seedSignedInDemoState()
        assertViewSnapshot(AddPlansSheet(model: model), named: "addPlans_light", style: .light)
    }

    func testAccountViewLight() {
        seedSignedInDemoState(accountInfo: sampleAccountInfo())
        assertViewSnapshot(AccountView(model: model, skipInitialRefresh: true), named: "account_light", style: .light)
    }

    func testAccountViewDark() {
        seedSignedInDemoState(accountInfo: sampleAccountInfo())
        assertViewSnapshot(AccountView(model: model, skipInitialRefresh: true), named: "account_dark", style: .dark)
    }

    func testSyncIssuesSheetLight() {
        let failedMutation = QueuedMutation(
            seq: 1,
            mutationId: "mut-1",
            kind: .renameTrip,
            tripId: SeededFixtures.ongoingTripId,
            payloadJson: "{}",
            status: .failed,
            createdAt: Self.fixedNow.addingTimeInterval(-900),
            attemptCount: 3,
            lastError: "HTTP 503: upstream unavailable"
        )
        let failedUpload = PendingUpload(
            uploadId: "up-1",
            source: .upload,
            filename: "hotel-confirmation.pdf",
            contentType: "application/pdf",
            status: .failed,
            createdAt: Self.fixedNow.addingTimeInterval(-600),
            attemptCount: 2,
            lastError: "Connection timed out"
        )
        seedSignedInDemoState(
            isOnline: false,
            pendingMutationCount: 1,
            pendingUploadCount: 1,
            failedMutations: [failedMutation],
            failedUploads: [failedUpload]
        )
        assertViewSnapshot(SyncIssuesSheet(model: model), named: "syncIssues_light", style: .light)
    }

    func testShareTripSheetLight() {
        var trips = demoSnapshot.trips
        if let idx = trips.firstIndex(where: { $0.trip.id == SeededFixtures.ongoingTripId }) {
            let original = trips[idx]
            trips[idx] = TripEnvelope(
                trip: original.trip,
                role: original.role,
                sharedBy: original.sharedBy,
                inFeed: original.inFeed,
                sources: original.sources,
                members: [
                    TripMember(email: "alex@example.com", role: .edit, accepted: true),
                    TripMember(email: "sam@example.com", role: .view, accepted: false),
                ],
                links: [
                    ShareLink(
                        id: "link-1",
                        label: "Parents",
                        createdAt: Self.fixedNow.addingTimeInterval(-86400 * 5),
                        expiresAt: Self.fixedNow.addingTimeInterval(86400 * 14),
                        lastUsedAt: Self.fixedNow.addingTimeInterval(-86400),
                        token: "abc123sharetoken"
                    ),
                ]
            )
        }
        store.seedStateForTesting(
            isLoaded: true,
            authState: .signedIn(demoSnapshot.user),
            trips: trips,
            invites: demoSnapshot.invites,
            inbox: demoSnapshot.inbox,
            notifications: demoSnapshot.notifications,
            syncStatus: SyncStatusSnapshot(isOnline: true, isSyncing: false),
            inboundAddress: demoSnapshot.inboundAddress,
            evalSharingAvailable: demoSnapshot.evalSharingAvailable
        )
        assertViewSnapshot(
            ShareTripSheet(model: model, tripId: SeededFixtures.ongoingTripId),
            named: "shareTrip_light",
            style: .light
        )
    }

    private func sampleAccountInfo() -> AccountInfo {
        AccountInfo(
            email: demoSnapshot.user.email,
            inboundAddress: demoSnapshot.inboundAddress,
            passkeys: [
                PasskeyInfo(
                    id: "pk-1",
                    name: "iPhone 17 Pro",
                    backedUp: true,
                    createdAt: Self.fixedNow.addingTimeInterval(-86400 * 60),
                    lastUsedAt: Self.fixedNow.addingTimeInterval(-86400 * 2)
                ),
                PasskeyInfo(
                    id: "pk-2",
                    name: "MacBook Pro",
                    backedUp: true,
                    createdAt: Self.fixedNow.addingTimeInterval(-86400 * 30),
                    lastUsedAt: nil
                ),
            ],
            senders: [
                SenderInfo(
                    email: "david@example.com",
                    createdAt: Self.fixedNow.addingTimeInterval(-86400 * 60),
                    verifiedAt: Self.fixedNow.addingTimeInterval(-86400 * 59)
                ),
            ],
            pendingSenders: [
                PendingSenderInfo(
                    email: "travel@work.example.com",
                    expiresAt: Self.fixedNow.addingTimeInterval(3600 * 18)
                ),
            ],
            evalSharing: EvalSharingInfo(
                since: Self.fixedNow.addingTimeInterval(-86400 * 14),
                copied: 12,
                total: 15
            ),
            evalSharingAvailable: true
        )
    }
}
