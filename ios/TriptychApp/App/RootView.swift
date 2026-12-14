import SwiftUI
import TriptychCore

/// Root router switching cleanly between Sign In, Waitlist, and the offline-first Trips NavigationStack.
public struct RootView: View {
    @Bindable public var model: AppModel

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            Group {
                if !model.store.isLoaded {
                    launchPlaceholder
                } else {
                    switch model.store.authState {
                    case .signedOut:
                        SignInView(
                            initialServerURL: model.store.serverURL.absoluteString,
                            isReauthRequired: false,
                            pendingMutationCount: model.store.syncStatus.totalPendingCount,
                            isSigningIn: model.isSigningIn,
                            errorMessage: model.authErrorMessage,
                            onSignIn: { url in
                                await model.signInWithPasskey(serverURLString: url)
                            }
                        )
                    case .reauthRequired:
                        SignInView(
                            initialServerURL: model.store.serverURL.absoluteString,
                            isReauthRequired: true,
                            pendingMutationCount: model.store.syncStatus.totalPendingCount,
                            isSigningIn: model.isSigningIn,
                            errorMessage: model.authErrorMessage,
                            onSignIn: { url in
                                await model.signInWithPasskey(serverURLString: url)
                            }
                        )
                    case .waitlisted(let user):
                        WaitlistView(
                            email: user.email,
                            isChecking: model.isCheckingWaitlist,
                            isOnline: model.store.syncStatus.isOnline,
                            pendingCount: model.store.syncStatus.totalPendingCount,
                            failedCount: model.store.syncStatus.totalFailedCount,
                            checkHasUnsyncedChanges: { await model.checkHasUnsyncedChangesForSignOut() },
                            onRefresh: { await model.refreshWaitlistStatus() },
                            onSignOut: { discardUnsynced in
                                await model.performSignOut(discardUnsynced: discardUnsynced)
                            }
                        )
                    case .signedIn:
                        signedInStack
                    }
                }
            }

            if let toast = model.toast {
                ToastOverlayView(toast: toast)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 20)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .background(TriptychTheme.bg)
        .preferredColorScheme(model.themePreference.colorScheme)
        .onAppear {
            model.applyThemePreferenceToWindows()
        }
        .onChange(of: model.themePreference) { _, _ in
            model.applyThemePreferenceToWindows()
        }
    }

    private var launchPlaceholder: some View {
        ZStack {
            TriptychTheme.bg.ignoresSafeArea()
            VStack(spacing: 12) {
                BrandMarkView(size: 48)
                Text("Triptych")
                    .font(TriptychTheme.Typography.brandName)
                    .foregroundStyle(TriptychTheme.ink)
            }
        }
        .accessibilityIdentifier("root.launchPlaceholder")
    }

    private var signedInStack: some View {
        NavigationStack(path: $model.navigationPath) {
            TripsListView(model: model)
                .navigationDestination(for: TripRoute.self) { route in
                    TripDetailView(
                        model: model,
                        tripId: route.tripId,
                        scrollToTodayOnAppear: route.scrollToToday,
                        isColdStartAutoRestore: route.isColdStartAutoRestore,
                        targetReservationId: route.targetReservationId
                    )
                }
        }
        .onChange(of: model.navigationPath) { oldPath, newPath in
            model.handleNavigationChange(from: oldPath, to: newPath)
        }
        .sheet(item: $model.activeSheet) { sheet in
            Group {
                switch sheet {
                case .addPlans:
                    AddPlansSheet(model: model)
                case .inbox:
                    InboxSheet(model: model)
                case .account:
                    AccountView(model: model)
                case .syncIssues:
                    SyncIssuesSheet(model: model)
                case .performanceDiagnostics:
                    PerformanceDiagnosticsView(store: model.store)
                }
            }
            .preferredColorScheme(model.themePreference.colorScheme)
        }
    }
}
