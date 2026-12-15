import CoreGraphics
import Foundation
import SnapshotTesting
import SwiftUI
import UIKit
import XCTest
@testable import TriptychApp
@testable import TriptychCore

/// Blocks any accidental `URLSession` network request during snapshot tests.
final class OfflineURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let error = NSError(
            domain: "OfflineURLProtocol",
            code: URLError.notConnectedToInternet.rawValue,
            userInfo: [
                NSLocalizedDescriptionKey: "Network requests are disabled in snapshot tests: \(request.url?.absoluteString ?? "unknown")",
            ]
        )
        client?.urlProtocol(self, didFailWithError: error)
    }

    override func stopLoading() {}
}

/// Offline `HTTPTransport` that immediately fails any unexpected API call.
struct OfflineHTTPTransport: HTTPTransport, Sendable {
    func send(_ request: URLRequest) async throws -> HTTPResponseData {
        throw URLError(.notConnectedToInternet)
    }
}

/// Base class for all deterministic visual snapshot tests.
@MainActor
class SnapshotTestCase: XCTestCase {
    /// Fixed UTC anchor date (`2026-11-10 10:00:00 UTC`) so every trip date, "Today" badge,
    /// alert timestamp, and passkey date renders identically on every machine and CI runner.
    static let fixedNow: Date = {
        let fmt = ISO8601DateFormatter()
        return fmt.date(from: "2026-11-10T10:00:00Z")!
    }()

    static let utcTimeZone = TimeZone(secondsFromGMT: 0)!

    var suiteName: String!
    var tempDir: URL!
    var dateProvider: FixedDateProvider!
    var store: TriptychStore!
    var model: AppModel!
    var demoSnapshot: SyncSnapshot!

    var isRecording: Bool {
        ProcessInfo.processInfo.environment["SNAPSHOT_RECORD"] == "1"
    }

    var platformTag: String {
        if let tag = ProcessInfo.processInfo.environment["SNAPSHOT_DEVICE_TAG"], !tag.isEmpty {
            return tag
        }
        return UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
    }

    override func setUp() async throws {
        try await super.setUp()

        URLProtocol.registerClass(OfflineURLProtocol.self)
        UIView.setAnimationsEnabled(false)

        suiteName = "com.davidsansome.triptych.snapshottests.\(UUID().uuidString)"
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("triptych-snapshots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        dateProvider = FixedDateProvider(
            now: Self.fixedNow,
            timeZone: Self.utcTimeZone,
            locale: Locale(identifier: "en_US_POSIX")
        )

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [OfflineURLProtocol.self]
        let offlineSession = URLSession(configuration: sessionConfig)

        let serverURLStore = ServerURLStore(suiteName: suiteName)
        let themeStore = ThemePreferenceStore(suiteName: suiteName)
        let tokenStore = InMemoryTokenStore(initialTokens: [
            serverURLStore.currentURL: "snapshot-test-token",
        ])
        let sqlite = SQLiteStore(inMemory: true)
        let stager = ShareUploadStager(baseDirectoryURL: tempDir.appendingPathComponent("staged", isDirectory: true))
        let imagePipeline = ImagePipeline(
            diskDirectory: tempDir.appendingPathComponent("photos", isDirectory: true),
            session: offlineSession
        )
        let apiClient = TriptychAPIClient(transport: OfflineHTTPTransport())

        store = TriptychStore(
            sqliteStore: sqlite,
            apiClient: apiClient,
            authProvider: MockAuthProvider(),
            tokenStore: tokenStore,
            serverURLStore: serverURLStore,
            stager: stager,
            imagePipeline: imagePipeline,
            dateProvider: dateProvider
        )

        model = AppModel(store: store, themePreferenceStore: themeStore)

        // Seed deterministic Tokyo Tower hero image synchronously for all size variants.
        if let hero = AppModel.makeDemoHeroCGImage() {
            ImagePipeline.setStubImage(hero, tripId: SeededFixtures.ongoingTripId, version: "v1-japan", size: .card)
            ImagePipeline.setStubImage(hero, tripId: SeededFixtures.ongoingTripId, version: "v1-japan", size: .thumb)
            ImagePipeline.setStubImage(hero, tripId: SeededFixtures.ongoingTripId, version: "v1-japan", size: .full)
        }

        demoSnapshot = SeededFixtures.demoSnapshot(now: Self.fixedNow, timeZone: Self.utcTimeZone)
    }

    override func tearDown() async throws {
        ImagePipeline.clearStubImages()
        if let suiteName {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        model = nil
        store = nil
        demoSnapshot = nil
        UIView.setAnimationsEnabled(true)
        URLProtocol.unregisterClass(OfflineURLProtocol.self)

        try await super.tearDown()
    }

    // MARK: - Seed Helpers

    func seedSignedInDemoState(
        isOnline: Bool = true,
        pendingMutationCount: Int = 0,
        pendingUploadCount: Int = 0,
        failedMutations: [QueuedMutation] = [],
        failedUploads: [PendingUpload] = [],
        accountInfo: AccountInfo? = nil
    ) {
        let syncStatus = SyncStatusSnapshot(
            isOnline: isOnline,
            isSyncing: false,
            pendingMutationCount: pendingMutationCount,
            pendingUploadCount: pendingUploadCount,
            failedMutations: failedMutations,
            failedUploads: failedUploads,
            lastSyncAt: Self.fixedNow.addingTimeInterval(-300),
            lastError: failedMutations.isEmpty ? nil : "Server returned 503 Service Unavailable"
        )
        store.seedStateForTesting(
            isLoaded: true,
            authState: .signedIn(demoSnapshot.user),
            trips: demoSnapshot.trips,
            invites: demoSnapshot.invites,
            inbox: demoSnapshot.inbox,
            notifications: demoSnapshot.notifications,
            syncStatus: syncStatus,
            inboundAddress: demoSnapshot.inboundAddress,
            evalSharingAvailable: demoSnapshot.evalSharingAvailable,
            lastViewedTripId: nil,
            accountInfo: accountInfo
        )
    }

    // MARK: - Snapshot Assertion

    /// Renders a SwiftUI view inside a `UIHostingController` using the active simulator's real
    /// screen dimensions and safe area insets, applying the requested `UIUserInterfaceStyle`.
    func assertViewSnapshot<V: View>(
        _ view: V,
        named name: String,
        style: UIUserInterfaceStyle = .light,
        precision: Float = 0.99,
        perceptualPrecision: Float = 0.98,
        file: StaticString = #filePath,
        testName: String = #function,
        line: UInt = #line
    ) {
        let colorScheme: ColorScheme = style == .dark ? .dark : .light
        let styledView = view
            .tint(TriptychTheme.accent)
            .environment(\.colorScheme, colorScheme)

        let vc = UIHostingController(rootView: styledView)
        vc.overrideUserInterfaceStyle = style
        vc.view.tintColor = UIColor(TriptychTheme.accent)

        let resolvedConfig = currentDeviceConfig(style: style)

        assertSnapshot(
            of: vc,
            as: .image(
                on: resolvedConfig,
                precision: precision,
                perceptualPrecision: perceptualPrecision,
                traits: resolvedConfig.traits
            ),
            named: "\(platformTag)_\(name)",
            record: isRecording,
            file: file,
            testName: testName,
            line: line
        )
    }

    private func currentDeviceConfig(style: UIUserInterfaceStyle) -> ViewImageConfig {
        let windowScene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first
        let keyWindow = windowScene?.windows.first(where: \.isKeyWindow)
            ?? windowScene?.windows.first

        let size = keyWindow?.bounds.size ?? UIScreen.main.bounds.size
        let safeArea = keyWindow?.safeAreaInsets ?? UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
        let idiom = UIDevice.current.userInterfaceIdiom
        let horizontalSizeClass: UIUserInterfaceSizeClass = idiom == .pad ? .regular : .compact
        let verticalSizeClass: UIUserInterfaceSizeClass = .regular
        #if targetEnvironment(macCatalyst)
        let displayScale: CGFloat = 2.0
        #else
        let displayScale: CGFloat = keyWindow?.screen.scale ?? UIScreen.main.scale
        #endif

        let traits = UITraitCollection(traitsFrom: [
            UITraitCollection(userInterfaceIdiom: idiom),
            UITraitCollection(horizontalSizeClass: horizontalSizeClass),
            UITraitCollection(verticalSizeClass: verticalSizeClass),
            UITraitCollection(userInterfaceStyle: style),
            UITraitCollection(preferredContentSizeCategory: .large),
            UITraitCollection(displayScale: displayScale),
        ])

        return ViewImageConfig(
            safeArea: safeArea,
            size: size,
            traits: traits
        )
    }
}
