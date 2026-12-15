import AuthenticationServices
import CoreGraphics
import Foundation
import Observation
import SwiftUI
import TriptychCore
import UIKit

public struct TripRoute: Hashable, Sendable {
    public let tripId: String
    public let scrollToToday: Bool
    public let isColdStartAutoRestore: Bool
    public let targetReservationId: String?

    public init(
        tripId: String,
        scrollToToday: Bool = false,
        isColdStartAutoRestore: Bool = false,
        targetReservationId: String? = nil
    ) {
        self.tripId = tripId
        self.scrollToToday = scrollToToday
        self.isColdStartAutoRestore = isColdStartAutoRestore
        self.targetReservationId = targetReservationId
    }
}

public enum ActiveSheet: Identifiable, Hashable {
    case addPlans
    case inbox
    case account
    case syncIssues
    case performanceDiagnostics

    public var id: String {
        switch self {
        case .addPlans: "addPlans"
        case .inbox: "inbox"
        case .account: "account"
        case .syncIssues: "syncIssues"
        case .performanceDiagnostics: "performanceDiagnostics"
        }
    }
}

/// Top-level `@MainActor @Observable` coordinator connecting `TriptychStore`, navigation state,
/// active sheets, and transient toast/error notifications.
@MainActor
@Observable
public final class AppModel {
    public static let shared = AppModel()

    public let store: TriptychStore
    public let themePreferenceStore: ThemePreferenceStore
    public var themePreference: AppThemePreference
    public var navigationPath: [TripRoute] = []
    public var activeSheet: ActiveSheet?
    public var toast: ToastMessage?
    public var isSigningIn: Bool = false
    public var authErrorMessage: String?
    public var isCheckingWaitlist: Bool = false

    private var hasBootstrapped: Bool = false
    private var toastDismissTask: Task<Void, Never>?

    public init(
        store: TriptychStore? = nil,
        themePreferenceStore: ThemePreferenceStore = .shared
    ) {
        self.themePreferenceStore = themePreferenceStore
        self.themePreference = themePreferenceStore.currentPreference
        if let store {
            self.store = store
        } else {
            #if DEBUG && targetEnvironment(simulator)
            let tokenStore: TokenStoring = DebugSimulatorTokenStore()
            #else
            let tokenStore: TokenStoring = KeychainStore.shared
            #endif
            self.store = TriptychStore(
                tokenStore: tokenStore,
                backgroundTaskHook: Self.makeBackgroundTaskHook()
            )
        }
    }

    // MARK: - Launch & Lifecycle

    public func bootstrapIfNeeded() async {
        guard !hasBootstrapped else { return }
        hasBootstrapped = true

        PerfMonitor.shared.startHitchMonitoring()
        PerfMonitor.shared.startMetricKit()

        let args = ProcessInfo.processInfo.arguments
        let autoOpen = await store.bootstrap(launchArguments: args)

        #if DEBUG
        if args.contains("--seed-demo-offline") || args.contains("--seed-last-viewed-ongoing") {
            let pipeline = store.imagePipeline
            Task.detached(priority: .utility) {
                await Self.seedDemoHeroPhoto(into: pipeline)
            }
        }
        #endif

        if let autoOpen {
            navigationPath = [TripRoute(tripId: autoOpen.trip.id, scrollToToday: true, isColdStartAutoRestore: true)]
        }
    }

    public func handleNavigationChange(from oldPath: [TripRoute], to newPath: [TripRoute]) {
        guard store.isLoaded else { return }
        if let top = newPath.last {
            if oldPath.last?.tripId != top.tripId {
                store.recordOpenedTrip(top.tripId)
            }
        } else if !oldPath.isEmpty {
            store.clearLastViewedTrip()
        }
    }

    public func openTrip(
        _ tripId: String,
        scrollToToday: Bool = false,
        targetReservationId: String? = nil
    ) {
        let route = TripRoute(
            tripId: tripId,
            scrollToToday: targetReservationId == nil ? scrollToToday : false,
            targetReservationId: targetReservationId
        )
        if navigationPath.last == route { return }
        if navigationPath.last?.tripId == tripId {
            navigationPath[navigationPath.count - 1] = route
            return
        }
        navigationPath.append(route)
    }

    public func replaceOpenTrip(with tripId: String?) {
        if let tripId {
            navigationPath = [TripRoute(tripId: tripId, scrollToToday: false)]
            store.recordOpenedTrip(tripId)
        } else {
            navigationPath = []
            store.clearLastViewedTrip()
        }
    }

    // MARK: - Auth Flows

    public func signInWithPasskey(serverURLString: String) async {
        isSigningIn = true
        authErrorMessage = nil
        defer { isSigningIn = false }

        let updated = await store.updateServerURL(serverURLString)
        guard updated else {
            authErrorMessage = "Please enter a valid server URL."
            return
        }
        do {
            let anchor = Self.keyWindow()
            try await store.signInWithPasskey(anchor: anchor)
            showToast("Signed in")
        } catch let err as ASAuthorizationError where err.code == .canceled {
            // User dismissed the passkey sheet; do not show an error banner.
        } catch {
            authErrorMessage = error.localizedDescription
        }
    }

    /// Imports any staged Share Extension uploads first, then reports whether signing out
    /// or switching servers would risk discarding unsynced edits or uploads.
    public func checkHasUnsyncedChangesForSignOut() async -> Bool {
        _ = await store.syncEngine.importStagedUploads()
        let stagedRemaining = await Task.detached(priority: .utility) { [stager = store.stager] in
            !stager.listStagedManifests().isEmpty
        }.value
        return store.hasUnsyncedChanges || stagedRemaining
    }

    /// Signs out cleanly; when `discardUnsynced` is true, also clears any remaining Share Extension
    /// staged manifests so they never leak into a subsequent account.
    public func performSignOut(discardUnsynced: Bool) async {
        if discardUnsynced {
            await Task.detached(priority: .utility) { [stager = store.stager] in
                for manifest in stager.listStagedManifests() {
                    stager.removeAllFiles(uploadId: manifest.uploadId, fileRelPath: manifest.fileRelPath)
                }
            }.value
        }
        await store.signOut(discardUnsynced: discardUnsynced)
    }

    public func refreshWaitlistStatus() async {
        isCheckingWaitlist = true
        defer { isCheckingWaitlist = false }
        await store.syncNow()
    }

    // MARK: - Appearance

    public func setThemePreference(_ preference: AppThemePreference) {
        guard themePreference != preference else { return }
        themePreference = preference
        themePreferenceStore.setPreference(preference)
        applyThemePreferenceToWindows()
    }

    /// Applies the user's preferred interface style directly to all UIKit windows so sheets,
    /// alerts, confirmation dialogs, and reverting back to System stay in sync immediately.
    public func applyThemePreferenceToWindows() {
        let style = themePreference.userInterfaceStyle
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                if window.overrideUserInterfaceStyle != style {
                    window.overrideUserInterfaceStyle = style
                }
            }
        }
    }

    // MARK: - Feedback

    public func showToast(_ text: String, isError: Bool = false) {
        toastDismissTask?.cancel()
        withAnimation(.snappy(duration: 0.25)) {
            toast = ToastMessage(text: text, isError: isError)
        }
        toastDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(isError ? 3.5 : 2.2))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                self?.toast = nil
            }
        }
    }

    public static func keyWindow() -> ASPresentationAnchor? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
            ?? UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first?.windows.first
    }

    // MARK: - Background Task Hook for SQLite Commits

    private nonisolated static func makeBackgroundTaskHook() -> BackgroundTaskHook {
        { name in
            let idBox = LockBox<UIBackgroundTaskIdentifier>(.invalid)
            let endedBox = LockBox<Bool>(false)
            DispatchQueue.main.async {
                if endedBox.withLock({ $0 }) { return }
                let taskID = UIApplication.shared.beginBackgroundTask(withName: name) {
                    let current = idBox.withLock { v -> UIBackgroundTaskIdentifier in
                        let old = v
                        v = .invalid
                        return old
                    }
                    if current != .invalid {
                        UIApplication.shared.endBackgroundTask(current)
                    }
                }
                if endedBox.withLock({ $0 }) {
                    if taskID != .invalid {
                        UIApplication.shared.endBackgroundTask(taskID)
                    }
                } else {
                    idBox.withLock { $0 = taskID }
                }
            }
            return {
                endedBox.withLock { $0 = true }
                DispatchQueue.main.async {
                    let current = idBox.withLock { v -> UIBackgroundTaskIdentifier in
                        let old = v
                        v = .invalid
                        return old
                    }
                    if current != .invalid {
                        UIApplication.shared.endBackgroundTask(current)
                    }
                }
            }
        }
    }

    #if DEBUG
    /// Generates a crisp dusk-sky Tokyo Tower illustration `CGImage` so DEBUG offline verification
    /// and deterministic snapshot tests display realistic subject-cropped photos.
    public nonisolated static func makeDemoHeroCGImage() -> CGImage? {
        let width = 960
        let height = 640
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        // Warm twilight gradient sky (coral dusk to deep indigo)
        let skyColors = [
            CGColor(srgbRed: 0.14, green: 0.11, blue: 0.24, alpha: 1),
            CGColor(srgbRed: 0.45, green: 0.22, blue: 0.34, alpha: 1),
            CGColor(srgbRed: 0.96, green: 0.37, blue: 0.33, alpha: 1),
            CGColor(srgbRed: 0.99, green: 0.72, blue: 0.56, alpha: 1),
        ] as CFArray
        if let gradient = CGGradient(colorsSpace: colorSpace, colors: skyColors, locations: [0.0, 0.45, 0.78, 1.0]) {
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: 0, y: CGFloat(height)),
                end: CGPoint(x: 0, y: 0),
                options: []
            )
        }

        // Distant Mount Fuji silhouette
        ctx.setFillColor(CGColor(srgbRed: 0.24, green: 0.16, blue: 0.26, alpha: 0.85))
        ctx.beginPath()
        ctx.move(to: CGPoint(x: 60, y: 120))
        ctx.addLine(to: CGPoint(x: 250, y: 270))
        ctx.addLine(to: CGPoint(x: 310, y: 270))
        ctx.addLine(to: CGPoint(x: 500, y: 120))
        ctx.closePath()
        ctx.fillPath()

        // Stylized Tokyo Tower silhouette in the subject box [0.35..0.65, 0.12..0.78]
        ctx.setFillColor(CGColor(srgbRed: 0.96, green: 0.36, blue: 0.29, alpha: 0.95))
        ctx.beginPath()
        ctx.move(to: CGPoint(x: 410, y: 120))
        ctx.addLine(to: CGPoint(x: 472, y: 540))
        ctx.addLine(to: CGPoint(x: 488, y: 540))
        ctx.addLine(to: CGPoint(x: 550, y: 120))
        ctx.addLine(to: CGPoint(x: 515, y: 120))
        ctx.addLine(to: CGPoint(x: 480, y: 245))
        ctx.addLine(to: CGPoint(x: 445, y: 120))
        ctx.closePath()
        ctx.fillPath()

        // Observation decks
        ctx.setFillColor(CGColor(srgbRed: 1.0, green: 0.94, blue: 0.90, alpha: 0.95))
        ctx.fill(CGRect(x: 438, y: 290, width: 84, height: 18))
        ctx.fill(CGRect(x: 458, y: 405, width: 44, height: 14))

        // City skyline foreground
        ctx.setFillColor(CGColor(srgbRed: 0.12, green: 0.09, blue: 0.13, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: 125))
        let buildings: [(CGFloat, CGFloat, CGFloat)] = [
            (20, 70, 180), (105, 55, 160), (175, 80, 210), (280, 60, 175),
            (610, 75, 225), (700, 65, 185), (785, 85, 200), (885, 65, 170),
        ]
        for (x, w, h) in buildings {
            ctx.fill(CGRect(x: x, y: 0, width: w, height: h))
        }

        // Warm lit windows
        ctx.setFillColor(CGColor(srgbRed: 1.0, green: 0.85, blue: 0.58, alpha: 0.85))
        for (x, w, h) in buildings {
            var y: CGFloat = 135
            while y < h - 18 {
                var wx = x + 10
                while wx < x + w - 14 {
                    ctx.fill(CGRect(x: wx, y: y, width: 7, height: 9))
                    wx += 16
                }
                y += 20
            }
        }

        return ctx.makeImage()
    }

    private nonisolated static func seedDemoHeroPhoto(into pipeline: ImagePipeline) async {
        guard let cgImage = makeDemoHeroCGImage() else { return }
        let uiImage = UIImage(cgImage: cgImage)
        guard let pngData = uiImage.pngData() else { return }

        await pipeline.storeRawImageData(pngData, tripId: SeededFixtures.ongoingTripId, version: "v1-japan", size: .card)
        await pipeline.storeRawImageData(pngData, tripId: SeededFixtures.ongoingTripId, version: "v1-japan", size: .thumb)
        await pipeline.storeRawImageData(pngData, tripId: SeededFixtures.ongoingTripId, version: "v1-japan", size: .full)
    }
    #endif
}

#if DEBUG && targetEnvironment(simulator)
/// Simulator-only DEBUG token store that tries `KeychainStore.shared` first and falls back to
/// `UserDefaults` when running unsigned (`CODE_SIGNING_ALLOWED=NO`) in CI/Simulator UI tests.
private final class DebugSimulatorTokenStore: TokenStoring, Sendable {
    private let keychain = KeychainStore.shared
    private static let defaultsKey = "com.davidsansome.triptych.debug.simTokens"

    func token(forServerURL url: URL) -> String? {
        if let kc = keychain.token(forServerURL: url), !kc.isEmpty {
            return kc
        }
        let origin = ServerOrigin.canonical(from: url)
        let dict = UserDefaults.standard.dictionary(forKey: Self.defaultsKey) as? [String: String]
        return dict?[origin]
    }

    func saveToken(_ token: String, forServerURL url: URL) throws {
        do {
            try keychain.saveToken(token, forServerURL: url)
        } catch {
            // Fall through to UserDefaults fallback when unsigned on Simulator
        }
        let origin = ServerOrigin.canonical(from: url)
        var dict = (UserDefaults.standard.dictionary(forKey: Self.defaultsKey) as? [String: String]) ?? [:]
        dict[origin] = token
        UserDefaults.standard.set(dict, forKey: Self.defaultsKey)
    }

    func deleteToken(forServerURL url: URL) throws {
        try? keychain.deleteToken(forServerURL: url)
        let origin = ServerOrigin.canonical(from: url)
        var dict = (UserDefaults.standard.dictionary(forKey: Self.defaultsKey) as? [String: String]) ?? [:]
        dict.removeValue(forKey: origin)
        UserDefaults.standard.set(dict, forKey: Self.defaultsKey)
    }

    func deleteAllTokens() throws {
        try? keychain.deleteAllTokens()
        UserDefaults.standard.removeObject(forKey: Self.defaultsKey)
    }
}
#endif
