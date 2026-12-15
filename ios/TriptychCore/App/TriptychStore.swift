import AuthenticationServices
import CoreGraphics
import Foundation
import Observation

/// `@MainActor @Observable` facade over `SQLiteStore`, `SyncEngine`, `TimelineEngine`, `ImagePipeline`,
/// `AuthProviding`, and `PerfMonitor` for SwiftUI views in `TriptychApp`.
@MainActor
@Observable
public final class TriptychStore {
    // MARK: - Observable State

    public private(set) var isLoaded: Bool = false
    public private(set) var authState: AuthState = .signedOut
    public private(set) var serverURL: URL
    public private(set) var trips: [TripEnvelope] = []
    public private(set) var invites: [TripInvite] = []
    public private(set) var inbox: [InboxItem] = []
    public private(set) var notifications: [AppNotification] = []
    public private(set) var syncStatus: SyncStatusSnapshot = SyncStatusSnapshot()
    public private(set) var inboundAddress: String?
    public private(set) var evalSharingAvailable: Bool = false
    public private(set) var lastViewedTripId: String?
    public private(set) var accountInfo: AccountInfo?
    public private(set) var perfSnapshot: PerfSnapshot

    // MARK: - Dependencies

    public let sqliteStore: SQLiteStore
    public let syncEngine: SyncEngine
    public let timelineEngine: TimelineEngine
    public let imagePipeline: ImagePipeline
    public let authProvider: AuthProviding
    public let tokenStore: TokenStoring
    public let serverURLStore: ServerURLStore
    public let stager: ShareUploadStager
    public let perfMonitor: PerfMonitor
    public let dateProvider: DateProvider
    public let backgroundUploadReattacher: ShareBackgroundUploadReattacher

    public init(
        sqliteStore: SQLiteStore? = nil,
        apiClient: TriptychAPIClient = TriptychAPIClient(),
        authProvider: AuthProviding = PasskeyAuthService(),
        tokenStore: TokenStoring = KeychainStore.shared,
        serverURLStore: ServerURLStore = .shared,
        stager: ShareUploadStager = .shared,
        imagePipeline: ImagePipeline = .shared,
        timelineEngine: TimelineEngine = .shared,
        perfMonitor: PerfMonitor = .shared,
        dateProvider: DateProvider = SystemDateProvider(),
        backgroundTaskHook: BackgroundTaskHook? = nil
    ) {
        let initialURL = serverURLStore.currentURL
        let db = sqliteStore ?? SQLiteStore(perfMonitor: perfMonitor, backgroundTaskHook: backgroundTaskHook)
        let engine = SyncEngine(
            store: db,
            api: apiClient,
            tokenStore: tokenStore,
            stager: stager,
            imagePipeline: imagePipeline,
            perfMonitor: perfMonitor,
            serverURL: initialURL
        )

        self.serverURL = initialURL
        self.sqliteStore = db
        self.syncEngine = engine
        self.timelineEngine = timelineEngine
        self.imagePipeline = imagePipeline
        self.authProvider = authProvider
        self.tokenStore = tokenStore
        self.serverURLStore = serverURLStore
        self.stager = stager
        self.perfMonitor = perfMonitor
        self.dateProvider = dateProvider
        self.perfSnapshot = perfMonitor.snapshot()
        self.backgroundUploadReattacher = ShareBackgroundUploadReattacher { uploadId in
            Task { await engine.markBackgroundUploadCompleted(uploadId: uploadId) }
        }
    }

    // MARK: - Computed Helpers

    public var hasUnsyncedChanges: Bool {
        syncStatus.totalPendingCount > 0 || syncStatus.totalFailedCount > 0
    }

    public var activeInboxCount: Int {
        inbox.filter { $0.state.isActive }.count + syncStatus.pendingUploadCount
    }

    public func tripEnvelope(id: String) -> TripEnvelope? {
        trips.first { $0.trip.id == id }
    }

    // MARK: - Bootstrap & Lifecycle

    /// Loads cached SQLite state off the main thread, records launch milestones, starts monitoring/SSE,
    /// and returns the ongoing `TripEnvelope` that should be auto-reopened (if any).
    @discardableResult
    public func bootstrap(launchArguments: [String] = ProcessInfo.processInfo.arguments) async -> TripEnvelope? {
        await syncEngine.setEventHandler { [weak self] event in
            Task { @MainActor [weak self] in
                await self?.handleSyncEvent(event)
            }
        }

        #if DEBUG
        if launchArguments.contains("--seed-demo-offline") || launchArguments.contains("--seed-last-viewed-ongoing") {
            let demo = SeededFixtures.demoSnapshot()
            let viewedId = launchArguments.contains("--seed-last-viewed-ongoing")
                ? SeededFixtures.ongoingTripId
                : nil
            try? await sqliteStore.clearAllUserData()
            try? await sqliteStore.seedSnapshot(demo, lastViewedTripId: viewedId)
            try? tokenStore.saveToken("debug-demo-token", forServerURL: serverURL)
        }
        if launchArguments.contains("--simulate-offline") || launchArguments.contains("--seed-demo-offline") {
            await syncEngine.setSimulatedOffline(true)
        }
        #endif

        let cached = (try? await sqliteStore.loadCachedSnapshot()) ?? CachedSnapshotData()
        perfMonitor.recordLaunchMilestone(.dbReady)

        applyCachedSnapshot(cached)
        if let token = tokenStore.token(forServerURL: serverURL), !token.isEmpty {
            if let user = cached.appState.user {
                authState = user.waitlisted ? .waitlisted(user) : .signedIn(user)
            } else {
                authState = .signedIn(UserProfile(id: "", email: "", waitlisted: false))
            }
        } else {
            authState = .signedOut
        }
        isLoaded = true
        perfMonitor.recordLaunchMilestone(.tripsRendered)

        let autoOpenTrip = OngoingTripPolicy.tripToAutoReopen(
            lastViewedTripId: cached.appState.lastViewedTripId,
            trips: cached.trips,
            now: dateProvider.now
        )
        if autoOpenTrip != nil {
            perfMonitor.record(category: .ongoingTripAutoOpen, durationMs: 0, detail: autoOpenTrip?.trip.id)
        }

        await syncEngine.startMonitoring()
        if case .signedIn = authState {
            Task.detached(priority: .utility) { [syncEngine] in
                await syncEngine.syncNow()
                await syncEngine.startSSE()
            }
        }
        refreshPerfSnapshot()
        return autoOpenTrip
    }

    public func handleForeground() async {
        _ = await syncEngine.importStagedUploads()
        if case .signedIn = authState {
            await syncEngine.syncNow()
            await syncEngine.startSSE()
        }
        refreshPerfSnapshot()
    }

    public func handleBackground() async {
        await syncEngine.stopSSE()
    }

    public func handleBackgroundURLSession(
        identifier: String,
        completionHandler: @escaping @Sendable () -> Void
    ) {
        backgroundUploadReattacher.handleEvents(forIdentifier: identifier, completionHandler: completionHandler)
    }

    // MARK: - Ongoing-Trip Navigation State

    public func recordOpenedTrip(_ tripId: String) {
        lastViewedTripId = tripId
        Task.detached(priority: .utility) { [sqliteStore] in
            try? await sqliteStore.setLastViewedTripId(tripId)
        }
    }

    public func clearLastViewedTrip() {
        lastViewedTripId = nil
        Task.detached(priority: .utility) { [sqliteStore] in
            try? await sqliteStore.setLastViewedTripId(nil)
        }
    }

    // MARK: - Auth & Server Origin

    public func updateServerURL(_ rawURLString: String) async -> Bool {
        guard let normalized = ServerOrigin.normalizedBaseURL(from: rawURLString) else {
            return false
        }
        let oldOrigin = ServerOrigin.canonical(from: serverURL)
        let newOrigin = ServerOrigin.canonical(from: normalized)
        serverURL = normalized
        serverURLStore.setServerURL(normalized)
        await syncEngine.setServerURL(normalized)

        if oldOrigin != newOrigin {
            await syncEngine.stopSSE()
            try? await sqliteStore.clearAllUserData()
            stager.removeAllStaged()
            await imagePipeline.clearAllCaches()
            trips = []
            invites = []
            inbox = []
            notifications = []
            inboundAddress = nil
            evalSharingAvailable = false
            lastViewedTripId = nil
            accountInfo = nil
            if let existingToken = tokenStore.token(forServerURL: normalized), !existingToken.isEmpty {
                do {
                    let me = try await authProvider.fetchMe(serverURL: normalized, bearerToken: existingToken)
                    let profile = me.userProfile
                    try? await sqliteStore.setUserProfile(profile, inboundAddress: me.inboundAddress, evalSharingAvailable: me.evalSharingAvailable)
                    authState = profile.waitlisted ? .waitlisted(profile) : .signedIn(profile)
                    if !profile.waitlisted {
                        await syncEngine.resetForNewSession()
                        await syncEngine.startSSE()
                    }
                } catch {
                    authState = .signedOut
                }
            } else {
                authState = .signedOut
            }
            syncStatus = await syncEngine.currentStatus()
        }
        return true
    }

    public func signInWithPasskey(anchor: ASPresentationAnchor?) async throws {
        var wasReauth: Bool
        if case .reauthRequired = authState { wasReauth = true } else { wasReauth = false }

        let result = try await authProvider.signInWithPasskey(serverURL: serverURL, anchor: anchor)

        // Cross-account guard: if a different user signs in (e.g. during re-auth or after device backup restore),
        // wipe all cached trips, queued mutations, staged uploads, and cached photos so the previous account's
        // data is never replayed or leaked.
        let cachedUserId = (try? await sqliteStore.loadAppState().user?.id) ?? ""
        if !cachedUserId.isEmpty && cachedUserId != result.user.id {
            await syncEngine.stopSSE()
            try? await sqliteStore.clearAllUserData()
            stager.removeAllStaged()
            await imagePipeline.clearAllCaches()
            trips = []
            invites = []
            inbox = []
            notifications = []
            inboundAddress = nil
            evalSharingAvailable = false
            lastViewedTripId = nil
            accountInfo = nil
            wasReauth = false
        }

        try tokenStore.saveToken(result.token, forServerURL: serverURL)
        try? await sqliteStore.setUserProfile(result.user)

        if result.user.waitlisted {
            authState = .waitlisted(result.user)
        } else {
            authState = .signedIn(result.user)
            if wasReauth {
                await syncEngine.resumeAfterReauth()
            } else {
                await syncEngine.resetForNewSession()
            }
            await syncEngine.startSSE()
        }
        syncStatus = await syncEngine.currentStatus()
    }

    /// Signs out of the active server origin. Callers should check `hasUnsyncedChanges` first and warn the user.
    public func signOut(discardUnsynced: Bool) async {
        if !discardUnsynced && hasUnsyncedChanges {
            await syncEngine.syncNow()
            await reloadFromSQLite()
            if hasUnsyncedChanges {
                return
            }
        }
        await syncEngine.stopSSE()
        if let token = tokenStore.token(forServerURL: serverURL) {
            try? await authProvider.logout(serverURL: serverURL, bearerToken: token)
        }
        try? tokenStore.deleteToken(forServerURL: serverURL)
        try? await sqliteStore.clearAllUserData()
        stager.removeAllStaged()
        await imagePipeline.clearAllCaches()
        trips = []
        invites = []
        inbox = []
        notifications = []
        inboundAddress = nil
        evalSharingAvailable = false
        lastViewedTripId = nil
        accountInfo = nil
        authState = .signedOut
        syncStatus = await syncEngine.currentStatus()
    }

    // MARK: - Optimistic Offline-First Mutations

    public func addReservation(
        tripId: String,
        fields: ReservationFields,
        ingestId: String? = nil
    ) async throws {
        let addedBy: String?
        if let env = tripEnvelope(id: tripId), env.role != .owner, case .signedIn(let user) = authState {
            addedBy = user.id
        } else {
            addedBy = nil
        }
        let effectiveIngest = tripEnvelope(id: tripId)?.role == .owner ? ingestId : nil
        _ = try await sqliteStore.enqueueAddReservation(
            tripId: tripId,
            fields: fields,
            ingestId: effectiveIngest,
            addedBy: addedBy
        )
        await reloadFromSQLite()
        triggerBackgroundSync()
    }

    public func patchReservation(
        tripId: String,
        reservationId: String,
        patch: ReservationPatch
    ) async throws {
        guard !patch.isEmpty else { return }
        _ = try await sqliteStore.enqueuePatchReservation(
            tripId: tripId,
            reservationId: reservationId,
            patch: patch
        )
        await reloadFromSQLite()
        triggerBackgroundSync()
    }

    public func deleteReservation(tripId: String, reservationId: String) async throws {
        _ = try await sqliteStore.enqueueDeleteReservation(tripId: tripId, reservationId: reservationId)
        await reloadFromSQLite()
        triggerBackgroundSync()
    }

    public func renameTrip(tripId: String, name: String) async throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        _ = try await sqliteStore.enqueueRenameTrip(tripId: tripId, name: trimmed)
        await reloadFromSQLite()
        triggerBackgroundSync()
    }

    public func mergeTrips(tripId: String, into targetTripId: String) async throws {
        _ = try await sqliteStore.enqueueMergeTrips(tripId: tripId, into: targetTripId)
        await reloadFromSQLite()
        triggerBackgroundSync()
    }

    public func deleteTrip(tripId: String) async throws {
        _ = try await sqliteStore.enqueueDeleteTrip(tripId: tripId)
        await reloadFromSQLite()
        triggerBackgroundSync()
    }

    public func acceptInvite(tripId: String) async throws {
        _ = try await sqliteStore.enqueueAcceptInvite(tripId: tripId)
        await reloadFromSQLite()
        triggerBackgroundSync()
    }

    public func declineInvite(tripId: String) async throws {
        _ = try await sqliteStore.enqueueDeclineInvite(tripId: tripId)
        await reloadFromSQLite()
        triggerBackgroundSync()
    }

    public func leaveTrip(tripId: String) async throws {
        _ = try await sqliteStore.enqueueLeaveTrip(tripId: tripId)
        await reloadFromSQLite()
        triggerBackgroundSync()
    }

    public func setFeedShown(tripId: String, shown: Bool) async throws {
        _ = try await sqliteStore.enqueueSetFeedShown(tripId: tripId, shown: shown)
        await reloadFromSQLite()
        triggerBackgroundSync()
    }

    public func dismissNotifications(upTo: Date?) async throws {
        _ = try await sqliteStore.enqueueDismissNotifications(upTo: upTo)
        await reloadFromSQLite()
        triggerBackgroundSync()
    }

    public func reclassifyInbox(ingestId: String) async throws {
        _ = try await sqliteStore.enqueueReclassifyInbox(ingestId: ingestId)
        await reloadFromSQLite()
        triggerBackgroundSync()
    }

    // MARK: - Plans / Uploads (Offline-Queueable)

    public func submitPlanText(_ text: String) async throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ShareStagingError.emptyPayload }
        let upload = PendingUpload(
            uploadId: UUID().uuidString.lowercased(),
            source: .paste,
            textBody: trimmed,
            contentType: "text/plain"
        )
        try await sqliteStore.enqueuePendingUpload(upload)
        await reloadFromSQLite()
        triggerBackgroundSync()
    }

    public func submitPlanFile(data: Data, filename: String, contentType: String) async throws {
        let manifest = try stager.stageFile(
            data: data,
            filename: filename,
            contentType: contentType,
            source: .upload,
            notify: false
        )
        try await sqliteStore.importStagedManifest(manifest)
        stager.removeManifest(uploadId: manifest.uploadId)
        await reloadFromSQLite()
        triggerBackgroundSync()
    }

    // MARK: - Sync & Failed Tray Actions

    public func syncNow() async {
        await syncEngine.syncNow(forcePull: true)
        await reloadFromSQLite()
        refreshPerfSnapshot()
    }

    public func retryFailedMutation(seq: Int64) async {
        try? await sqliteStore.retryFailedMutation(seq: seq)
        await reloadFromSQLite()
        triggerBackgroundSync()
    }

    public func discardFailedMutation(seq: Int64) async {
        try? await sqliteStore.discardMutation(seq: seq)
        await reloadFromSQLite()
        await syncNow()
    }

    public func retryFailedUpload(uploadId: String) async {
        try? await sqliteStore.retryPendingUpload(uploadId: uploadId)
        await reloadFromSQLite()
        triggerBackgroundSync()
    }

    public func discardFailedUpload(uploadId: String) async {
        try? await sqliteStore.removePendingUpload(uploadId: uploadId)
        stager.removeAllFiles(uploadId: uploadId)
        await reloadFromSQLite()
    }

    // MARK: - Online-Only Actions (Ask Gemma, Sharing, Account)

    public func askTrip(tripId: String, question: String) async throws -> String {
        let token = try requireToken()
        return try await syncEngine.api.askTrip(serverURL: serverURL, token: token, tripId: tripId, question: question)
    }

    public func inviteMember(tripId: String, email: String, role: TripRole) async throws -> [TripMember] {
        let token = try requireToken()
        let members = try await syncEngine.api.inviteMember(serverURL: serverURL, token: token, tripId: tripId, email: email, role: role)
        try? await sqliteStore.updateTripMembers(tripId: tripId, members: members)
        await reloadFromSQLite()
        return members
    }

    public func removeMember(tripId: String, email: String) async throws -> [TripMember] {
        let token = try requireToken()
        let members = try await syncEngine.api.removeMember(serverURL: serverURL, token: token, tripId: tripId, email: email)
        try? await sqliteStore.updateTripMembers(tripId: tripId, members: members)
        await reloadFromSQLite()
        return members
    }

    public func createShareLink(tripId: String, label: String, expire: Bool) async throws -> [ShareLink] {
        let token = try requireToken()
        let links = try await syncEngine.api.createShareLink(serverURL: serverURL, token: token, tripId: tripId, label: label, expire: expire)
        try? await sqliteStore.updateTripLinks(tripId: tripId, links: links)
        await reloadFromSQLite()
        return links
    }

    public func revokeShareLink(tripId: String, linkId: String) async throws -> [ShareLink] {
        let token = try requireToken()
        let links = try await syncEngine.api.revokeShareLink(serverURL: serverURL, token: token, tripId: tripId, linkId: linkId)
        try? await sqliteStore.updateTripLinks(tripId: tripId, links: links)
        await reloadFromSQLite()
        return links
    }

    @discardableResult
    public func loadAccountInfo() async throws -> AccountInfo {
        let token = try requireToken()
        let info = try await syncEngine.api.fetchAccount(serverURL: serverURL, token: token)
        self.accountInfo = info
        return info
    }

    @discardableResult
    public func registerPasskey(name: String, anchor: ASPresentationAnchor?) async throws -> PasskeyInfo {
        let token = try requireToken()
        let created = try await authProvider.registerPasskey(serverURL: serverURL, bearerToken: token, name: name, anchor: anchor)
        if var info = accountInfo {
            info.passkeys.append(created)
            accountInfo = info
        }
        return created
    }

    public func deletePasskey(id: String) async throws {
        let token = try requireToken()
        try await syncEngine.api.deletePasskey(serverURL: serverURL, token: token, passkeyId: id)
        if var info = accountInfo {
            info.passkeys.removeAll { $0.id == id }
            accountInfo = info
        }
    }

    public func addSender(email: String) async throws -> SenderVerificationResponse {
        let token = try requireToken()
        let resp = try await syncEngine.api.addSender(serverURL: serverURL, token: token, email: email)
        _ = try? await loadAccountInfo()
        return resp
    }

    public func removeSender(email: String) async throws {
        let token = try requireToken()
        try await syncEngine.api.removeSender(serverURL: serverURL, token: token, email: email)
        _ = try? await loadAccountInfo()
    }

    public func setEvalSharing(_ share: Bool) async throws {
        let token = try requireToken()
        let updated = try await syncEngine.api.setEvalSharing(serverURL: serverURL, token: token, share: share)
        if var info = accountInfo {
            info.evalSharing = updated
            accountInfo = info
        }
    }

    // MARK: - Timeline, Images & Performance

    public func buildTimeline(for trip: Trip) async -> [TimelineDay] {
        await timelineEngine.buildAsync(reservations: trip.reservations)
    }

    public func loadPhoto(
        tripId: String,
        version: String,
        size: PhotoSizeVariant,
        maxPixelSize: Int
    ) async -> CGImage? {
        let token = tokenStore.token(forServerURL: serverURL)
        return await imagePipeline.image(
            tripId: tripId,
            version: version,
            size: size,
            maxPixelSize: maxPixelSize,
            serverURL: serverURL,
            bearerToken: token
        )
    }

    public func refreshPerfSnapshot() {
        perfSnapshot = perfMonitor.snapshot()
    }

    #if DEBUG
    /// Populates observable state synchronously in memory for deterministic snapshot & UI tests
    /// without starting network monitoring, SSE streams, or disk SQLite I/O.
    public func seedStateForTesting(
        isLoaded: Bool = true,
        authState: AuthState,
        trips: [TripEnvelope] = [],
        invites: [TripInvite] = [],
        inbox: [InboxItem] = [],
        notifications: [AppNotification] = [],
        syncStatus: SyncStatusSnapshot = SyncStatusSnapshot(isOnline: true, isSyncing: false),
        inboundAddress: String? = nil,
        evalSharingAvailable: Bool = false,
        lastViewedTripId: String? = nil,
        accountInfo: AccountInfo? = nil
    ) {
        self.isLoaded = isLoaded
        self.authState = authState
        self.trips = trips
        self.invites = invites
        self.inbox = inbox
        self.notifications = notifications
        self.syncStatus = syncStatus
        self.inboundAddress = inboundAddress
        self.evalSharingAvailable = evalSharingAvailable
        self.lastViewedTripId = lastViewedTripId
        self.accountInfo = accountInfo
    }
    #endif

    // MARK: - Internal

    private func requireToken() throws -> String {
        guard let token = tokenStore.token(forServerURL: serverURL), !token.isEmpty else {
            throw APIError.missingAuth
        }
        return token
    }

    private func triggerBackgroundSync() {
        Task.detached(priority: .utility) { [syncEngine] in
            await syncEngine.syncNow()
        }
    }

    private func reloadFromSQLite() async {
        if let cached = try? await sqliteStore.loadCachedSnapshot() {
            applyCachedSnapshot(cached)
        }
        syncStatus = await syncEngine.currentStatus()
        refreshPerfSnapshot()
    }

    private func applyCachedSnapshot(_ cached: CachedSnapshotData) {
        trips = cached.trips
        invites = cached.invites
        inbox = cached.inbox
        notifications = cached.notifications
        inboundAddress = cached.appState.inboundAddress
        evalSharingAvailable = cached.appState.evalSharingAvailable
        lastViewedTripId = cached.appState.lastViewedTripId
        syncStatus = SyncStatusSnapshot(
            isOnline: syncStatus.isOnline,
            isSyncing: syncStatus.isSyncing,
            pendingMutationCount: cached.mutations.filter { $0.status == .pending }.count,
            pendingUploadCount: cached.pendingUploads.filter { $0.status == .pending }.count,
            failedMutations: cached.mutations.filter { $0.status == .failed },
            failedUploads: cached.pendingUploads.filter { $0.status == .failed },
            lastSyncAt: cached.appState.lastSyncAt,
            lastError: syncStatus.lastError
        )
    }

    private func handleSyncEvent(_ event: SyncEngineEvent) async {
        switch event {
        case .dataChanged:
            await reloadFromSQLite()
        case .statusChanged(let status):
            syncStatus = status
            refreshPerfSnapshot()
        case .authStateChanged(let state):
            authState = state
        }
    }
}
