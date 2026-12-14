import Foundation
import Network

public enum SyncEngineEvent: Sendable {
    case dataChanged
    case statusChanged(SyncStatusSnapshot)
    case authStateChanged(AuthState)
}

/// Offline-first sync engine with FIFO mutation flushing, atomic snapshot rebase + in-flight-ack guard,
/// strict HTTP error classification, Share Extension manifest import, NWPathMonitor, and SSE live updates.
public actor SyncEngine {
    public let store: SQLiteStore
    public let api: TriptychAPIClient
    public let tokenStore: TokenStoring
    public let stager: ShareUploadStager
    public let imagePipeline: ImagePipeline
    public let perfMonitor: PerfMonitor

    private var serverURL: URL
    private var isOnline: Bool = true
    private var simulatedOffline: Bool = false
    private var isSyncing: Bool = false
    private var needsAnotherPass: Bool = false
    private var pendingForcePull: Bool = false
    private var pausedForAuth: Bool = false
    private var pausedUntil: Date?
    private var backoffSeconds: TimeInterval = 2
    private var lastError: String?

    private var pathMonitor: NWPathMonitor?
    private var darwinObserver: DarwinPendingUploadObserver?
    private var sseTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var sseDebounceTask: Task<Void, Never>?
    private let decoder = TriptychJSON.makeDecoder()
    private var eventHandler: (@Sendable (SyncEngineEvent) -> Void)?

    public init(
        store: SQLiteStore,
        api: TriptychAPIClient = TriptychAPIClient(),
        tokenStore: TokenStoring = KeychainStore.shared,
        stager: ShareUploadStager = .shared,
        imagePipeline: ImagePipeline = .shared,
        perfMonitor: PerfMonitor = .shared,
        serverURL: URL = TriptychConstants.defaultServerURL
    ) {
        self.store = store
        self.api = api
        self.tokenStore = tokenStore
        self.stager = stager
        self.imagePipeline = imagePipeline
        self.perfMonitor = perfMonitor
        self.serverURL = serverURL
    }

    public func setEventHandler(_ handler: (@Sendable (SyncEngineEvent) -> Void)?) {
        self.eventHandler = handler
    }

    public func setServerURL(_ url: URL) {
        self.serverURL = url
        self.pausedForAuth = false
        self.pausedUntil = nil
        self.backoffSeconds = 2
        self.lastError = nil
    }

    public func setSimulatedOffline(_ offline: Bool) async {
        self.simulatedOffline = offline
        if offline {
            stopSSE()
        } else {
            await syncNow()
        }
        await emitStatus()
    }

    public func resumeAfterReauth() async {
        pausedForAuth = false
        pausedUntil = nil
        backoffSeconds = 2
        lastError = nil
        await syncNow()
    }

    /// Resets pause/backoff state after a fresh or cross-account sign-in and performs a forced pull.
    public func resetForNewSession() async {
        pausedForAuth = false
        pausedUntil = nil
        backoffSeconds = 2
        lastError = nil
        retryTask?.cancel()
        retryTask = nil
        await syncNow(forcePull: true)
    }

    // MARK: - Lifecycle & Reachability

    public func startMonitoring() {
        if pathMonitor == nil {
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                let satisfied = path.status == .satisfied
                Task { await self?.handleConnectivityChange(isConnected: satisfied) }
            }
            let queue = DispatchQueue(label: "com.davidsansome.triptych.netmonitor", qos: .utility)
            monitor.start(queue: queue)
            self.pathMonitor = monitor
        }

        if darwinObserver == nil {
            self.darwinObserver = DarwinPendingUploadObserver { [weak self] in
                Task {
                    await self?.importStagedUploads()
                    await self?.syncNow()
                }
            }
        }
    }

    public func stopMonitoring() {
        pathMonitor?.cancel()
        pathMonitor = nil
        darwinObserver = nil
        stopSSE()
        retryTask?.cancel()
        retryTask = nil
    }

    public func handleConnectivityChange(isConnected: Bool) async {
        let wasOffline = !isOnline
        isOnline = isConnected
        await emitStatus()
        if isConnected && wasOffline && !simulatedOffline {
            backoffSeconds = 2
            pausedUntil = nil
            await syncNow()
        }
    }

    public var effectivelyOnline: Bool {
        isOnline && !simulatedOffline
    }

    // MARK: - Share Extension Manifest Import

    @discardableResult
    public func importStagedUploads() async -> Int {
        let manifests = stager.listStagedManifests()
        guard !manifests.isEmpty else { return 0 }
        var imported = 0
        for manifest in manifests {
            do {
                try await store.importStagedManifest(manifest)
                stager.removeManifest(uploadId: manifest.uploadId)
                imported += 1
            } catch {
                // Keep manifest on disk to retry next time
            }
        }
        if imported > 0 {
            eventHandler?(.dataChanged)
            await emitStatus()
        }
        return imported
    }

    /// Called by `ShareBackgroundUploadReattacher` when a Share Extension background `URLSession` upload completes.
    public func markBackgroundUploadCompleted(uploadId: String) async {
        try? await store.removePendingUpload(uploadId: uploadId)
        stager.removeAllFiles(uploadId: uploadId)
        eventHandler?(.dataChanged)
        await emitStatus()
        await syncNow()
    }

    // MARK: - Main Sync Cycle

    /// Full sync cycle: import Share Extension manifests -> flush mutations -> flush uploads -> conditional GET /api/v1/sync + atomic rebase.
    /// If already syncing, marks `needsAnotherPass = true` so mid-sync edits and SSE pings are never dropped.
    public func syncNow(forcePull: Bool = false) async {
        if isSyncing {
            needsAnotherPass = true
            if forcePull {
                pendingForcePull = true
            }
            return
        }

        isSyncing = true
        lastError = nil
        await emitStatus()

        var currentForcePull = forcePull
        while true {
            needsAnotherPass = false
            pendingForcePull = false

            _ = await importStagedUploads()

            guard effectivelyOnline, !pausedForAuth else {
                break
            }
            if let pausedUntil, !currentForcePull, Date() < pausedUntil {
                break
            }
            guard let token = tokenStore.token(forServerURL: serverURL), !token.isEmpty else {
                break
            }

            await perfMonitor.measureAsync(.syncCycle) {
                let flushedAll = await flushMutationQueue(token: token)
                if pausedForAuth || !effectivelyOnline {
                    return
                }

                await flushPendingUploads(token: token)
                if pausedForAuth || !effectivelyOnline {
                    return
                }

                if flushedAll || currentForcePull {
                    await pullSnapshotWithInFlightGuard(token: token)
                }
            }

            if !needsAnotherPass || pausedForAuth || !effectivelyOnline {
                break
            }
            currentForcePull = pendingForcePull
        }

        isSyncing = false
        await emitStatus()
    }

    /// Exposed for unit testing: performs conditional `GET /api/v1/sync` with `start_acked_seq` in-flight-ack guard.
    @discardableResult
    public func pullSnapshotWithInFlightGuard(token: String, maxAttempts: Int = 3) async -> Bool {
        for _ in 0..<maxAttempts {
            do {
                let appState = try await store.loadAppState()
                let startAckedSeq = appState.lastAckedSeq
                let result = try await api.fetchSync(
                    serverURL: serverURL,
                    token: token,
                    ifNoneMatch: appState.lastSyncEtag
                )
                switch result {
                case .notModified:
                    backoffSeconds = 2
                    lastError = nil
                    return true
                case .snapshot(let snapshot, let etag):
                    let applied = try await store.applySnapshotAndRebase(
                        snapshot: snapshot,
                        etag: etag,
                        expectedAckedSeq: startAckedSeq
                    )
                    if applied {
                        backoffSeconds = 2
                        lastError = nil
                        eventHandler?(.dataChanged)
                        if snapshot.user.waitlisted {
                            pausedForAuth = true
                            eventHandler?(.authStateChanged(.waitlisted(snapshot.user)))
                        } else {
                            eventHandler?(.authStateChanged(.signedIn(snapshot.user)))
                        }
                        await imagePipeline.prefetchThumbnails(
                            for: snapshot.trips,
                            serverURL: serverURL,
                            bearerToken: token
                        )
                        return true
                    } else {
                        // In-flight ack happened while snapshot was in flight: discard stale snapshot and retry fresh!
                        continue
                    }
                }
            } catch let error as APIError {
                await handlePullError(error)
                return false
            } catch {
                lastError = error.localizedDescription
                scheduleBackoffRetry()
                return false
            }
        }
        return false
    }

    // MARK: - FIFO Mutation Flush & Strict Error Classification

    /// Flushes all pending mutations in FIFO `seq` order. Returns `true` if the queue is clear of retryable pending items.
    @discardableResult
    public func flushMutationQueue(token: String) async -> Bool {
        var retriedAfter404 = Set<Int64>()

        while effectivelyOnline && !pausedForAuth {
            guard let mutation = try? await store.nextPendingMutation() else {
                return true
            }

            do {
                let updatedTrip = try await executeMutation(mutation, token: token)
                try await store.acknowledgeMutation(seq: mutation.seq, updatedTrip: updatedTrip)
                backoffSeconds = 2
                lastError = nil
                eventHandler?(.dataChanged)
            } catch let apiError as APIError {
                let shouldContinue = await classifyMutationError(
                    apiError,
                    mutation: mutation,
                    token: token,
                    retriedAfter404: &retriedAfter404
                )
                if !shouldContinue {
                    return false
                }
            } catch {
                try? await store.recordTransientMutationError(seq: mutation.seq, error: error.localizedDescription)
                lastError = error.localizedDescription
                scheduleBackoffRetry()
                return false
            }
        }
        return false
    }

    private func executeMutation(_ mutation: QueuedMutation, token: String) async throws -> TripEnvelope? {
        switch mutation.kind {
        case .addReservation:
            guard let tripId = mutation.tripId else { throw APIError.decoding("Missing trip_id") }
            let payload = try decoder.decode(AddReservationMutationPayload.self, from: Data(mutation.payloadJson.utf8))
            return try await api.addReservation(
                serverURL: serverURL,
                token: token,
                tripId: tripId,
                payload: payload,
                idempotencyKey: mutation.mutationId
            )

        case .patchReservation:
            guard let tripId = mutation.tripId else { throw APIError.decoding("Missing trip_id") }
            let payload = try decoder.decode(PatchReservationMutationPayload.self, from: Data(mutation.payloadJson.utf8))
            return try await api.patchReservation(
                serverURL: serverURL,
                token: token,
                tripId: tripId,
                reservationId: payload.reservationId,
                patch: payload.patch,
                idempotencyKey: mutation.mutationId
            )

        case .deleteReservation:
            guard let tripId = mutation.tripId else { throw APIError.decoding("Missing trip_id") }
            let payload = try decoder.decode(DeleteReservationMutationPayload.self, from: Data(mutation.payloadJson.utf8))
            let result = try await api.deleteReservation(
                serverURL: serverURL,
                token: token,
                tripId: tripId,
                reservationId: payload.reservationId,
                idempotencyKey: mutation.mutationId
            )
            return result.trip

        case .renameTrip:
            guard let tripId = mutation.tripId else { throw APIError.decoding("Missing trip_id") }
            let payload = try decoder.decode(RenameTripMutationPayload.self, from: Data(mutation.payloadJson.utf8))
            return try await api.renameTrip(
                serverURL: serverURL,
                token: token,
                tripId: tripId,
                name: payload.name,
                idempotencyKey: mutation.mutationId
            )

        case .mergeTrips:
            guard let tripId = mutation.tripId else { throw APIError.decoding("Missing trip_id") }
            let payload = try decoder.decode(MergeTripsMutationPayload.self, from: Data(mutation.payloadJson.utf8))
            return try await api.mergeTrips(
                serverURL: serverURL,
                token: token,
                tripId: tripId,
                into: payload.into,
                idempotencyKey: mutation.mutationId
            )

        case .deleteTrip:
            guard let tripId = mutation.tripId else { throw APIError.decoding("Missing trip_id") }
            try await api.deleteTrip(
                serverURL: serverURL,
                token: token,
                tripId: tripId,
                idempotencyKey: mutation.mutationId
            )
            return nil

        case .acceptInvite:
            guard let tripId = mutation.tripId else { throw APIError.decoding("Missing trip_id") }
            return try await api.acceptInvite(serverURL: serverURL, token: token, tripId: tripId)

        case .declineInvite:
            guard let tripId = mutation.tripId else { throw APIError.decoding("Missing trip_id") }
            try await api.declineInvite(serverURL: serverURL, token: token, tripId: tripId)
            return nil

        case .leaveTrip:
            guard let tripId = mutation.tripId else { throw APIError.decoding("Missing trip_id") }
            try await api.leaveTrip(serverURL: serverURL, token: token, tripId: tripId)
            return nil

        case .setFeedShown:
            guard let tripId = mutation.tripId else { throw APIError.decoding("Missing trip_id") }
            let payload = try decoder.decode(SetFeedShownMutationPayload.self, from: Data(mutation.payloadJson.utf8))
            try await api.setFeedShown(serverURL: serverURL, token: token, tripId: tripId, shown: payload.shown)
            return nil

        case .dismissNotifications:
            let payload = try decoder.decode(DismissNotificationsMutationPayload.self, from: Data(mutation.payloadJson.utf8))
            try await api.dismissNotifications(serverURL: serverURL, token: token, upTo: payload.upTo)
            return nil

        case .reclassifyInbox:
            guard let ingestId = mutation.entityId else { throw APIError.decoding("Missing ingest_id") }
            try await api.reclassifyInbox(serverURL: serverURL, token: token, ingestId: ingestId)
            return nil
        }
    }

    /// Returns `true` if flushing should continue to the next mutation, `false` if flushing should pause.
    private func classifyMutationError(
        _ error: APIError,
        mutation: QueuedMutation,
        token: String,
        retriedAfter404: inout Set<Int64>
    ) async -> Bool {
        switch error {
        case .http(let statusCode, _, let message, let retryAfter):
            switch statusCode {
            case 401:
                // Pause queue WITHOUT discarding anything; require passkey re-auth.
                pausedForAuth = true
                lastError = "Session expired. Sign in again to resume syncing."
                let cachedUser = try? await store.loadAppState().user
                eventHandler?(.authStateChanged(.reauthRequired(cachedUser)))
                return false

            case 403 where error.isWaitlisted:
                pausedForAuth = true
                lastError = "Your account is currently on the waitlist."
                if let cachedUser = try? await store.loadAppState().user {
                    let waitlistedUser = UserProfile(id: cachedUser.id, email: cachedUser.email, waitlisted: true)
                    eventHandler?(.authStateChanged(.waitlisted(waitlistedUser)))
                }
                return false

            case 409 where mutation.kind == .addReservation:
                // Treat duplicate addReservation as resolved AND discard later queued PATCH/DELETE targeting it.
                let resId = mutation.entityId ?? ""
                try? await store.resolve409DuplicateAddReservation(seq: mutation.seq, reservationId: resId)
                eventHandler?(.dataChanged)
                return true

            case 429:
                let delay = retryAfter ?? Double.random(in: 5...15)
                pausedUntil = Date().addingTimeInterval(max(1, delay))
                lastError = "Rate limited; retrying in \(Int(ceil(max(1, delay))))s."
                scheduleRetry(after: max(1, delay))
                return false

            case 404:
                return await handle404(
                    mutation: mutation,
                    message: message,
                    token: token,
                    retriedAfter404: &retriedAfter404
                )

            case 400...499:
                // Quarantine validation/client error into "Couldn't sync" tray so unrelated edits keep syncing.
                try? await store.markMutationFailed(seq: mutation.seq, error: message)
                eventHandler?(.dataChanged)
                return true

            default:
                // 5xx: transient server error -> exponential backoff
                try? await store.recordTransientMutationError(seq: mutation.seq, error: message)
                lastError = message
                scheduleBackoffRetry()
                return false
            }

        case .network(let message):
            try? await store.recordTransientMutationError(seq: mutation.seq, error: message)
            lastError = message
            scheduleBackoffRetry()
            return false

        case .decoding(let message):
            try? await store.markMutationFailed(seq: mutation.seq, error: message)
            eventHandler?(.dataChanged)
            return true

        case .missingAuth:
            pausedForAuth = true
            let cachedUser = try? await store.loadAppState().user
            eventHandler?(.authStateChanged(.reauthRequired(cachedUser)))
            return false
        }
    }

    private func handle404(
        mutation: QueuedMutation,
        message: String,
        token: String,
        retriedAfter404: inout Set<Int64>
    ) async -> Bool {
        switch mutation.kind {
        case .deleteTrip, .leaveTrip, .declineInvite:
            // Already removed on server -> pop as resolved.
            try? await store.acknowledgeMutation(seq: mutation.seq)
            eventHandler?(.dataChanged)
            return true

        case .deleteReservation:
            // Re-sync first and check if the reservation moved to another trip (e.g., another device merged the trip).
            _ = await pullSnapshotWithInFlightGuard(token: token)
            if let resId = mutation.entityId,
               let newTripId = try? await store.findTripId(containingReservationId: resId) {
                if newTripId != mutation.tripId && !retriedAfter404.contains(mutation.seq) {
                    retriedAfter404.insert(mutation.seq)
                    try? await store.rewriteMutationTripId(seq: mutation.seq, newTripId: newTripId)
                    return true
                }
                // Still exists but delete failed twice -> quarantine
                try? await store.markMutationFailed(seq: mutation.seq, error: message)
                eventHandler?(.dataChanged)
                return true
            }
            // Reservation itself is gone -> pop as resolved.
            try? await store.acknowledgeMutation(seq: mutation.seq)
            eventHandler?(.dataChanged)
            return true

        case .addReservation, .patchReservation:
            // Re-sync and check if the reservation now lives under another trip_id (IDs survive merges).
            _ = await pullSnapshotWithInFlightGuard(token: token)
            if let resId = mutation.entityId,
               let newTripId = try? await store.findTripId(containingReservationId: resId),
               newTripId != mutation.tripId,
               !retriedAfter404.contains(mutation.seq) {
                retriedAfter404.insert(mutation.seq)
                try? await store.rewriteMutationTripId(seq: mutation.seq, newTripId: newTripId)
                return true
            }
            // Otherwise quarantine into "Couldn't sync" tray — never silently drop user edits.
            try? await store.markMutationFailed(seq: mutation.seq, error: "Trip or reservation no longer exists on server (\(message)).")
            eventHandler?(.dataChanged)
            return true

        case .renameTrip:
            // Re-sync and quarantine — NEVER retarget a rename onto a merged target trip.
            _ = await pullSnapshotWithInFlightGuard(token: token)
            try? await store.markMutationFailed(seq: mutation.seq, error: "Trip was deleted or merged on another device (\(message)).")
            eventHandler?(.dataChanged)
            return true

        case .mergeTrips, .acceptInvite, .setFeedShown, .dismissNotifications, .reclassifyInbox:
            try? await store.markMutationFailed(seq: mutation.seq, error: message)
            eventHandler?(.dataChanged)
            return true
        }
    }

    // MARK: - Pending Uploads Flush

    private func flushPendingUploads(token: String) async {
        while effectivelyOnline && !pausedForAuth {
            guard let upload = try? await store.nextPendingUpload() else {
                return
            }
            do {
                let items: [InboxItem]
                if let text = upload.textBody {
                    items = try await api.uploadPlanText(
                        serverURL: serverURL,
                        token: token,
                        text: text,
                        uploadId: upload.uploadId
                    )
                } else if let relPath = upload.fileRelPath {
                    let fileURL = stager.fileURL(forRelPath: relPath)
                    guard let data = try? Data(contentsOf: fileURL) else {
                        try? await store.markPendingUploadFailed(uploadId: upload.uploadId, error: "Staged attachment file is missing.")
                        eventHandler?(.dataChanged)
                        continue
                    }
                    items = try await api.uploadPlanFile(
                        serverURL: serverURL,
                        token: token,
                        data: data,
                        filename: upload.filename ?? "attachment",
                        contentType: upload.contentType,
                        uploadId: upload.uploadId
                    )
                } else {
                    try? await store.markPendingUploadFailed(uploadId: upload.uploadId, error: "Empty pending upload.")
                    eventHandler?(.dataChanged)
                    continue
                }

                try? await store.upsertInboxItems(items)
                try? await store.removePendingUpload(uploadId: upload.uploadId)
                stager.removeAllFiles(uploadId: upload.uploadId, fileRelPath: upload.fileRelPath)
                backoffSeconds = 2
                lastError = nil
                eventHandler?(.dataChanged)
            } catch let apiError as APIError {
                switch apiError {
                case .http(let status, _, let msg, let retryAfter):
                    if status == 401 {
                        pausedForAuth = true
                        let cachedUser = try? await store.loadAppState().user
                        eventHandler?(.authStateChanged(.reauthRequired(cachedUser)))
                        return
                    } else if status == 403 && apiError.isWaitlisted {
                        pausedForAuth = true
                        if let u = try? await store.loadAppState().user {
                            eventHandler?(.authStateChanged(.waitlisted(UserProfile(id: u.id, email: u.email, waitlisted: true))))
                        }
                        return
                    } else if status == 429 {
                        let delay = retryAfter ?? Double.random(in: 5...15)
                        pausedUntil = Date().addingTimeInterval(max(1, delay))
                        scheduleRetry(after: max(1, delay))
                        return
                    } else if (400...499).contains(status) {
                        try? await store.markPendingUploadFailed(uploadId: upload.uploadId, error: msg)
                        eventHandler?(.dataChanged)
                    } else {
                        try? await store.recordTransientUploadError(uploadId: upload.uploadId, error: msg)
                        scheduleBackoffRetry()
                        return
                    }
                case .network(let msg):
                    try? await store.recordTransientUploadError(uploadId: upload.uploadId, error: msg)
                    scheduleBackoffRetry()
                    return
                case .decoding(let msg):
                    try? await store.markPendingUploadFailed(uploadId: upload.uploadId, error: msg)
                    eventHandler?(.dataChanged)
                case .missingAuth:
                    pausedForAuth = true
                    return
                }
            } catch {
                try? await store.recordTransientUploadError(uploadId: upload.uploadId, error: error.localizedDescription)
                scheduleBackoffRetry()
                return
            }
        }
    }

    // MARK: - SSE Live Updates

    public func startSSE() {
        stopSSE()
        guard effectivelyOnline, !pausedForAuth,
              let token = tokenStore.token(forServerURL: serverURL), !token.isEmpty else {
            return
        }
        let url = serverURL.appendingPathComponent("api/v1/events")
        sseTask = Task.detached(priority: .utility) { [weak self] in
            let config = URLSessionConfiguration.default
            config.urlCache = nil
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.timeoutIntervalForRequest = 300
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }

            var delay: TimeInterval = 2
            while !Task.isCancelled {
                var req = URLRequest(url: url)
                req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                do {
                    let (bytes, response) = try await session.bytes(for: req)
                    guard let http = response as? HTTPURLResponse else { break }
                    if http.statusCode == 401 {
                        await self?.handleSSEUnauthorized()
                        break
                    }
                    guard (200...299).contains(http.statusCode) else {
                        try await Task.sleep(for: .seconds(delay))
                        delay = min(delay * 2, 60)
                        continue
                    }
                    delay = 2
                    for try await line in bytes.lines {
                        if Task.isCancelled { break }
                        if line.hasPrefix("event:") || line.hasPrefix("data:") {
                            await self?.scheduleDebouncedSSESync()
                        }
                    }
                } catch {
                    if Task.isCancelled { break }
                    try? await Task.sleep(for: .seconds(delay))
                    delay = min(delay * 2, 60)
                }
            }
        }
    }

    public func stopSSE() {
        sseTask?.cancel()
        sseTask = nil
        sseDebounceTask?.cancel()
        sseDebounceTask = nil
    }

    private func handleSSEUnauthorized() async {
        pausedForAuth = true
        let cachedUser = try? await store.loadAppState().user
        eventHandler?(.authStateChanged(.reauthRequired(cachedUser)))
    }

    private func scheduleDebouncedSSESync() {
        sseDebounceTask?.cancel()
        sseDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            await self?.syncNow()
        }
    }

    // MARK: - Error & Backoff Helpers

    private func handlePullError(_ error: APIError) async {
        switch error {
        case .http(let status, _, let msg, let retryAfter):
            if status == 401 {
                pausedForAuth = true
                lastError = "Session expired. Sign in again."
                let cachedUser = try? await store.loadAppState().user
                eventHandler?(.authStateChanged(.reauthRequired(cachedUser)))
            } else if status == 403 && error.isWaitlisted {
                pausedForAuth = true
                if let u = try? await store.loadAppState().user {
                    eventHandler?(.authStateChanged(.waitlisted(UserProfile(id: u.id, email: u.email, waitlisted: true))))
                }
            } else if status == 429 {
                let delay = retryAfter ?? Double.random(in: 5...15)
                pausedUntil = Date().addingTimeInterval(max(1, delay))
                lastError = "Rate limited; retrying shortly."
                scheduleRetry(after: max(1, delay))
            } else {
                lastError = msg
                scheduleBackoffRetry()
            }
        case .network(let msg):
            lastError = msg
            scheduleBackoffRetry()
        case .decoding(let msg):
            lastError = msg
        case .missingAuth:
            pausedForAuth = true
        }
    }

    private func scheduleBackoffRetry() {
        let delay = backoffSeconds
        backoffSeconds = min(backoffSeconds * 2, 60)
        scheduleRetry(after: delay)
    }

    private func scheduleRetry(after seconds: TimeInterval) {
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            await self?.syncNow()
        }
    }

    public func currentStatus() async -> SyncStatusSnapshot {
        let mutations = (try? await store.allMutations()) ?? []
        let uploads = (try? await store.allPendingUploads()) ?? []
        let appState = try? await store.loadAppState()
        return SyncStatusSnapshot(
            isOnline: effectivelyOnline,
            isSyncing: isSyncing,
            pendingMutationCount: mutations.filter { $0.status == .pending }.count,
            pendingUploadCount: uploads.filter { $0.status == .pending }.count,
            failedMutations: mutations.filter { $0.status == .failed },
            failedUploads: uploads.filter { $0.status == .failed },
            lastSyncAt: appState?.lastSyncAt,
            lastError: lastError
        )
    }

    private func emitStatus() async {
        let snap = await currentStatus()
        eventHandler?(.statusChanged(snap))
    }
}
