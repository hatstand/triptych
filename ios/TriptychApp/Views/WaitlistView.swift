import SwiftUI

/// Shown when the signed-in account is on the waitlist (`403 waitlisted` or `user.waitlisted == true`).
/// Protects any paused offline edits with the same unsynced-changes confirmation dialog as `AccountView`.
public struct WaitlistView: View {
    public let email: String
    public let isChecking: Bool
    public let isOnline: Bool
    public let pendingCount: Int
    public let failedCount: Int
    public let checkHasUnsyncedChanges: @MainActor @Sendable () async -> Bool
    public let onRefresh: @MainActor @Sendable () async -> Void
    public let onSignOut: @MainActor @Sendable (Bool) async -> Void

    @State private var showUnsyncedSignOutAlert: Bool = false
    @State private var showSignOutConfirm: Bool = false

    public init(
        email: String,
        isChecking: Bool = false,
        isOnline: Bool = true,
        pendingCount: Int = 0,
        failedCount: Int = 0,
        checkHasUnsyncedChanges: @escaping @MainActor @Sendable () async -> Bool = { false },
        onRefresh: @escaping @MainActor @Sendable () async -> Void,
        onSignOut: @escaping @MainActor @Sendable (Bool) async -> Void
    ) {
        self.email = email
        self.isChecking = isChecking
        self.isOnline = isOnline
        self.pendingCount = pendingCount
        self.failedCount = failedCount
        self.checkHasUnsyncedChanges = checkHasUnsyncedChanges
        self.onRefresh = onRefresh
        self.onSignOut = onSignOut
    }

    public var body: some View {
        ZStack {
            TriptychTheme.bg.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 24) {
                    VStack(spacing: 12) {
                        BrandMarkView(size: 48)
                        Text("Triptych")
                            .font(TriptychTheme.Typography.brandName)
                            .tracking(0.4)
                            .foregroundStyle(TriptychTheme.ink)
                    }
                    .padding(.top, 36)

                    VStack(alignment: .leading, spacing: 14) {
                        Text("You're on the waitlist")
                            .font(TriptychTheme.Typography.pageTitle)
                            .foregroundStyle(TriptychTheme.ink)

                        Text("Thanks for signing up as \(Text(email).fontWeight(.semibold)). Triptych is letting people in a few at a time, and yours is in the queue.")
                            .foregroundStyle(TriptychTheme.ink)

                        Text("There's no email when you're in: come back later and you'll land on your trips. Until then, bookings forwarded from your address are turned away.")
                            .font(TriptychTheme.Typography.body)
                            .foregroundStyle(TriptychTheme.muted)

                        HStack(spacing: 12) {
                            Button {
                                Task { await onRefresh() }
                            } label: {
                                HStack(spacing: 6) {
                                    if isChecking {
                                        ProgressView()
                                            .tint(.white)
                                    }
                                    Text("Check status")
                                }
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(TriptychPrimaryButtonStyle())
                            .disabled(isChecking)
                            .accessibilityIdentifier("waitlist.checkStatus")

                            Button("Sign out") {
                                Task {
                                    if await checkHasUnsyncedChanges() {
                                        showUnsyncedSignOutAlert = true
                                    } else {
                                        showSignOutConfirm = true
                                    }
                                }
                            }
                            .buttonStyle(TriptychSecondaryButtonStyle())
                            .accessibilityIdentifier("waitlist.signOut")
                        }
                        .padding(.top, 4)
                    }
                    .triptychCard()
                    .padding(.horizontal, 20)
                }
                .frame(maxWidth: 460)
                .frame(maxWidth: .infinity)
            }
        }
        .confirmationDialog(
            "You have unsynced offline changes",
            isPresented: $showUnsyncedSignOutAlert,
            titleVisibility: .visible
        ) {
            if isOnline {
                Button("Sync now") {
                    Task { await onSignOut(false) }
                }
            }
            Button("Sign out & discard unsynced changes", role: .destructive) {
                Task { await onSignOut(true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("There are \(pendingCount) pending and \(failedCount) failed offline changes. Signing out without syncing will discard them.")
        }
        .confirmationDialog("Sign out of Triptych?", isPresented: $showSignOutConfirm, titleVisibility: .visible) {
            Button("Sign out", role: .destructive) {
                Task { await onSignOut(true) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("waitlist.screen")
    }
}
