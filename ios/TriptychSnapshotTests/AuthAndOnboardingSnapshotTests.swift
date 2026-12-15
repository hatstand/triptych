import SwiftUI
import UIKit
import XCTest
@testable import TriptychApp
@testable import TriptychCore

@MainActor
final class AuthAndOnboardingSnapshotTests: SnapshotTestCase {
    func testSignInLight() {
        let view = SignInView(
            initialServerURL: "https://triptych.purplehatstands.com",
            isReauthRequired: false,
            pendingMutationCount: 0,
            isSigningIn: false,
            errorMessage: nil,
            onSignIn: { _ in }
        )
        assertViewSnapshot(view, named: "signIn_light", style: .light)
    }

    func testSignInDark() {
        let view = SignInView(
            initialServerURL: "https://triptych.purplehatstands.com",
            isReauthRequired: false,
            pendingMutationCount: 0,
            isSigningIn: false,
            errorMessage: nil,
            onSignIn: { _ in }
        )
        assertViewSnapshot(view, named: "signIn_dark", style: .dark)
    }

    func testSignInReauthRequired() {
        let view = SignInView(
            initialServerURL: "https://triptych.purplehatstands.com",
            isReauthRequired: true,
            pendingMutationCount: 3,
            isSigningIn: false,
            errorMessage: "Your session expired. Sign in again to resume syncing.",
            onSignIn: { _ in }
        )
        assertViewSnapshot(view, named: "signIn_reauth", style: .light)
    }

    func testWaitlistLight() {
        let view = WaitlistView(
            email: "david@example.com",
            isChecking: false,
            isOnline: true,
            pendingCount: 0,
            failedCount: 0,
            checkHasUnsyncedChanges: { false },
            onRefresh: {},
            onSignOut: { _ in }
        )
        assertViewSnapshot(view, named: "waitlist_light", style: .light)
    }

    func testWaitlistDark() {
        let view = WaitlistView(
            email: "david@example.com",
            isChecking: false,
            isOnline: true,
            pendingCount: 0,
            failedCount: 0,
            checkHasUnsyncedChanges: { false },
            onRefresh: {},
            onSignOut: { _ in }
        )
        assertViewSnapshot(view, named: "waitlist_dark", style: .dark)
    }
}
