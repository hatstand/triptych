import SwiftUI
import TriptychCore
import UIKit

private final class BackgroundSessionCompletionBox: @unchecked Sendable {
    private let handler: () -> Void

    init(_ handler: @escaping () -> Void) {
        self.handler = handler
    }

    func invokeOnMain() {
        DispatchQueue.main.async { [handler] in
            handler()
        }
    }
}

/// Bridges background `URLSession` events from `TriptychShareExtension` back into `TriptychStore`.
public final class TriptychAppDelegate: NSObject, UIApplicationDelegate {
    public func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        let box = BackgroundSessionCompletionBox(completionHandler)
        AppModel.shared.store.handleBackgroundURLSession(
            identifier: identifier,
            completionHandler: { box.invokeOnMain() }
        )
    }
}

@main
public struct TriptychApp: App {
    @UIApplicationDelegateAdaptor(TriptychAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var model: AppModel

    /// Performs ZERO synchronous I/O; starts monotonic launch timer and immediately presents `RootView`.
    public init() {
        PerfMonitor.shared.markLaunchStart()
        self._model = State(initialValue: AppModel.shared)
    }

    private var isSnapshotTestHost: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.environment["SNAPSHOT_TEST_HOST"] == "1"
        #else
        return false
        #endif
    }

    public var body: some Scene {
        WindowGroup {
            if isSnapshotTestHost {
                Color.clear
            } else {
                RootView(model: model)
                    .tint(TriptychTheme.accent)
                    .onAppear {
                        PerfMonitor.shared.recordLaunchMilestone(.firstFrame)
                    }
                    .task(priority: .userInitiated) {
                        await model.bootstrapIfNeeded()
                    }
                    .onChange(of: scenePhase) { _, newPhase in
                        switch newPhase {
                        case .active:
                            model.applyThemePreferenceToWindows()
                            Task { await model.store.handleForeground() }
                        case .background:
                            Task { await model.store.handleBackground() }
                        default:
                            break
                        }
                    }
            }
        }
    }
}
