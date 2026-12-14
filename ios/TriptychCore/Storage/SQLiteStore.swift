import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public typealias BackgroundTaskHook = @Sendable (_ name: String) -> (@Sendable () -> Void)

public enum SQLiteStoreError: Error, LocalizedError, Sendable {
    case openFailed(String)
    case statementFailed(String)
    case stepFailed(String)
    case migrationFailed(String)
    case notFound(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let m): return "SQLite open failed: \(m)"
        case .statementFailed(let m): return "SQLite prepare failed: \(m)"
        case .stepFailed(let m): return "SQLite execution failed: \(m)"
        case .migrationFailed(let m): return "SQLite migration failed: \(m)"
        case .notFound(let m): return "Record not found: \(m)"
        }
    }
}

/// Single-process background-actor SQLite (WAL) store owned exclusively by `TriptychApp`.
/// NEVER instantiated in `TriptychShareExtension` (eliminates `0xdead10cc` shared-container locks).
public actor SQLiteStore {
    public static let currentSchemaVersion: Int32 = 1

    private let databasePath: String
    private let perfMonitor: PerfMonitor
    private let backgroundTaskHook: BackgroundTaskHook?
    nonisolated(unsafe) private var db: OpaquePointer?
    private let encoder = TriptychJSON.makeEncoder()
    private let decoder = TriptychJSON.makeDecoder()

    public init(
        databaseURL: URL? = nil,
        perfMonitor: PerfMonitor = .shared,
        backgroundTaskHook: BackgroundTaskHook? = nil
    ) {
        if let databaseURL {
            self.databasePath = databaseURL.path
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            self.databasePath = appSupport.appendingPathComponent("triptych.sqlite").path
        }
        self.perfMonitor = perfMonitor
        self.backgroundTaskHook = backgroundTaskHook
    }

    public init(
        inMemory: Bool,
        perfMonitor: PerfMonitor = .shared,
        backgroundTaskHook: BackgroundTaskHook? = nil
    ) {
        self.databasePath = inMemory ? ":memory:" : Self.defaultDatabaseURL().path
        self.perfMonitor = perfMonitor
        self.backgroundTaskHook = backgroundTaskHook
    }

    deinit {
        if let db {
            sqlite3_close_v2(db)
        }
    }

    public static func defaultDatabaseURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return appSupport.appendingPathComponent("triptych.sqlite")
    }

    // MARK: - Open & Migrate

    public func openIfNeeded() throws {
        assertOffMainThread()
        if db != nil { return }

        try perfMonitor.measure(.sqliteTransaction, detail: "open+migrate") {
            if databasePath != ":memory:" {
                let dir = URL(fileURLWithPath: databasePath).deletingLastPathComponent()
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }

            var handle: OpaquePointer?
            let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
            let rc = sqlite3_open_v2(databasePath, &handle, flags, nil)
            guard rc == SQLITE_OK, let handle else {
                let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
                if let handle { sqlite3_close_v2(handle) }
                throw SQLiteStoreError.openFailed(msg)
            }
            self.db = handle

            try exec("PRAGMA journal_mode = WAL;")
            try exec("PRAGMA synchronous = NORMAL;")
            try exec("PRAGMA busy_timeout = 5000;")
            try exec("PRAGMA foreign_keys = ON;")

            try migrateIfNeeded()
        }
    }

    public func schemaVersion() throws -> Int32 {
        assertOffMainThread()
        try openIfNeeded()
        return try queryInt32("PRAGMA user_version;")
    }

    public func journalMode() throws -> String {
        assertOffMainThread()
        try openIfNeeded()
        return try queryString("PRAGMA journal_mode;") ?? ""
    }

    private func migrateIfNeeded() throws {
        let current = try queryInt32("PRAGMA user_version;")
        if current >= Self.currentSchemaVersion {
            return
        }

        let endTask = backgroundTaskHook?("SQLiteMigration")
        defer { endTask?() }

        try exec("BEGIN EXCLUSIVE;")
        do {
            let lockedVersion = try queryInt32("PRAGMA user_version;")
            if lockedVersion < 1 {
                try exec("""
                CREATE TABLE IF NOT EXISTS trips (
                    id TEXT PRIMARY KEY,
                    owner TEXT NOT NULL,
                    name TEXT NOT NULL,
                    destination TEXT,
                    start_date TEXT NOT NULL,
                    end_date TEXT NOT NULL,
                    reservation_count INTEGER NOT NULL,
                    role TEXT NOT NULL,
                    shared_by TEXT,
                    in_feed INTEGER,
                    photo_json TEXT,
                    added_by_json TEXT NOT NULL,
                    sources_json TEXT NOT NULL,
                    members_json TEXT NOT NULL,
                    links_json TEXT NOT NULL
                );

                CREATE TABLE IF NOT EXISTS reservations (
                    id TEXT PRIMARY KEY,
                    trip_id TEXT NOT NULL REFERENCES trips(id) ON DELETE CASCADE,
                    kind TEXT NOT NULL,
                    title TEXT NOT NULL,
                    start_local TEXT NOT NULL,
                    payload_json TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_reservations_trip_start
                    ON reservations(trip_id, start_local);

                CREATE TABLE IF NOT EXISTS invites (
                    trip_id TEXT PRIMARY KEY,
                    payload_json TEXT NOT NULL
                );

                CREATE TABLE IF NOT EXISTS inbox_items (
                    ingest_id TEXT PRIMARY KEY,
                    received_at REAL NOT NULL,
                    payload_json TEXT NOT NULL
                );

                CREATE TABLE IF NOT EXISTS notifications (
                    id TEXT PRIMARY KEY,
                    at_ts REAL NOT NULL,
                    payload_json TEXT NOT NULL
                );

                CREATE TABLE IF NOT EXISTS mutation_queue (
                    seq INTEGER PRIMARY KEY AUTOINCREMENT,
                    mutation_id TEXT NOT NULL UNIQUE,
                    kind TEXT NOT NULL,
                    trip_id TEXT,
                    entity_id TEXT,
                    payload_json TEXT NOT NULL,
                    status TEXT NOT NULL,
                    created_at REAL NOT NULL,
                    attempt_count INTEGER NOT NULL DEFAULT 0,
                    last_error TEXT
                );

                CREATE TABLE IF NOT EXISTS pending_uploads (
                    upload_id TEXT PRIMARY KEY,
                    source TEXT NOT NULL,
                    text_body TEXT,
                    file_rel_path TEXT,
                    filename TEXT,
                    content_type TEXT NOT NULL,
                    status TEXT NOT NULL,
                    created_at REAL NOT NULL,
                    attempt_count INTEGER NOT NULL DEFAULT 0,
                    last_error TEXT
                );

                CREATE TABLE IF NOT EXISTS app_state (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    last_viewed_trip_id TEXT,
                    last_sync_etag TEXT,
                    last_sync_at REAL,
                    last_acked_seq INTEGER NOT NULL DEFAULT 0,
                    user_json TEXT,
                    inbound_address TEXT,
                    eval_sharing_available INTEGER NOT NULL DEFAULT 0
                );

                INSERT OR IGNORE INTO app_state (id, last_acked_seq, eval_sharing_available)
                VALUES (1, 0, 0);
                """)
                try exec("PRAGMA user_version = 1;")
            }
            try exec("COMMIT;")
        } catch {
            try? exec("ROLLBACK;")
            throw SQLiteStoreError.migrationFailed(error.localizedDescription)
        }
    }

    // MARK: - Reads

    public func loadCachedSnapshot() throws -> CachedSnapshotData {
        assertOffMainThread()
        try openIfNeeded()
        return try perfMonitor.measure(.sqliteQuery, detail: "loadCachedSnapshot") {
            let appState = try readAppStateLocked()
            let trips = try readAllTripsLocked()
            let invites = try readAllInvitesLocked()
            let inbox = try readAllInboxLocked()
            let notifications = try readAllNotificationsLocked()
            let mutations = try readAllMutationsLocked()
            let uploads = try readAllPendingUploadsLocked()
            return CachedSnapshotData(
                appState: appState,
                trips: trips,
                invites: invites,
                inbox: inbox,
                notifications: notifications,
                mutations: mutations,
                pendingUploads: uploads
            )
        }
    }

    public func loadAppState() throws -> AppStateRecord {
        assertOffMainThread()
        try openIfNeeded()
        return try perfMonitor.measure(.sqliteQuery, detail: "loadAppState") {
            try readAppStateLocked()
        }
    }

    public func loadTrip(id: String) throws -> TripEnvelope? {
        assertOffMainThread()
        try openIfNeeded()
        return try perfMonitor.measure(.sqliteQuery, detail: "loadTrip") {
            try readTripLocked(id: id)
        }
    }

    public func findTripId(containingReservationId reservationId: String) throws -> String? {
        assertOffMainThread()
        try openIfNeeded()
        return try perfMonitor.measure(.sqliteQuery, detail: "findTripForReservation") {
            let stmt = try prepare("SELECT trip_id FROM reservations WHERE id = ? LIMIT 1;")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, reservationId)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return columnText(stmt, 0)
        }
    }

    public func nextPendingMutation() throws -> QueuedMutation? {
        assertOffMainThread()
        try openIfNeeded()
        return try perfMonitor.measure(.sqliteQuery, detail: "nextPendingMutation") {
            let stmt = try prepare("""
                SELECT seq, mutation_id, kind, trip_id, entity_id, payload_json, status, created_at, attempt_count, last_error
                FROM mutation_queue
                WHERE status = 'pending'
                ORDER BY seq ASC
                LIMIT 1;
                """)
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return try decodeMutationRow(stmt)
        }
    }

    public func allMutations() throws -> [QueuedMutation] {
        assertOffMainThread()
        try openIfNeeded()
        return try perfMonitor.measure(.sqliteQuery, detail: "allMutations") {
            try readAllMutationsLocked()
        }
    }

    public func nextPendingUpload() throws -> PendingUpload? {
        assertOffMainThread()
        try openIfNeeded()
        return try perfMonitor.measure(.sqliteQuery, detail: "nextPendingUpload") {
            let stmt = try prepare("""
                SELECT upload_id, source, text_body, file_rel_path, filename, content_type, status, created_at, attempt_count, last_error
                FROM pending_uploads
                WHERE status = 'pending'
                ORDER BY created_at ASC
                LIMIT 1;
                """)
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return decodePendingUploadRow(stmt)
        }
    }

    public func allPendingUploads() throws -> [PendingUpload] {
        assertOffMainThread()
        try openIfNeeded()
        return try perfMonitor.measure(.sqliteQuery, detail: "allPendingUploads") {
            try readAllPendingUploadsLocked()
        }
    }

    // MARK: - App State Writes

    public func setLastViewedTripId(_ tripId: String?) throws {
        assertOffMainThread()
        try openIfNeeded()
        try inTransaction(name: "setLastViewedTripId") {
            let stmt = try prepare("UPDATE app_state SET last_viewed_trip_id = ? WHERE id = 1;")
            defer { sqlite3_finalize(stmt) }
            bindOptionalText(stmt, 1, tripId)
            try stepDone(stmt)
        }
    }

    public func setUserProfile(_ user: UserProfile?, inboundAddress: String? = nil, evalSharingAvailable: Bool? = nil) throws {
        assertOffMainThread()
        try openIfNeeded()
        try inTransaction(name: "setUserProfile") {
            let current = try readAppStateLocked()
            let userJson: String? = try user.map { try encodeJSONString($0) }
            let stmt = try prepare("""
                UPDATE app_state
                SET user_json = ?, inbound_address = ?, eval_sharing_available = ?
                WHERE id = 1;
                """)
            defer { sqlite3_finalize(stmt) }
            bindOptionalText(stmt, 1, userJson)
            bindOptionalText(stmt, 2, inboundAddress ?? current.inboundAddress)
            sqlite3_bind_int(stmt, 3, (evalSharingAvailable ?? current.evalSharingAvailable) ? 1 : 0)
            try stepDone(stmt)
        }
    }

    public func clearAllUserData() throws {
        assertOffMainThread()
        try openIfNeeded()
        try inTransaction(name: "clearAllUserData") {
            try exec("DELETE FROM reservations;")
            try exec("DELETE FROM trips;")
            try exec("DELETE FROM invites;")
            try exec("DELETE FROM inbox_items;")
            try exec("DELETE FROM notifications;")
            try exec("DELETE FROM mutation_queue;")
            try exec("DELETE FROM pending_uploads;")
            try exec("""
                UPDATE app_state
                SET last_viewed_trip_id = NULL,
                    last_sync_etag = NULL,
                    last_sync_at = NULL,
                    last_acked_seq = 0,
                    user_json = NULL,
                    inbound_address = NULL,
                    eval_sharing_available = 0
                WHERE id = 1;
                """)
        }
    }

    public func seedSnapshot(_ snapshot: SyncSnapshot, lastViewedTripId: String? = nil) throws {
        assertOffMainThread()
        try openIfNeeded()
        try inTransaction(name: "seedSnapshot") {
            try writeServerSnapshotLocked(snapshot, etag: nil, syncAt: snapshot.serverTime)
            if let lastViewedTripId {
                let stmt = try prepare("UPDATE app_state SET last_viewed_trip_id = ? WHERE id = 1;")
                defer { sqlite3_finalize(stmt) }
                bindText(stmt, 1, lastViewedTripId)
                try stepDone(stmt)
            }
        }
    }

    // MARK: - Atomic Snapshot + Pending-Mutation Rebase

    /// Atomically applies `snapshot` and rebases every `status = 'pending'` mutation in FIFO `seq` order.
    /// Returns `false` (discarding the snapshot without modifying DB) if `last_acked_seq != expectedAckedSeq`,
    /// preventing stale snapshots captured before an in-flight mutation ack from overwriting newer state.
    public func applySnapshotAndRebase(
        snapshot: SyncSnapshot,
        etag: String?,
        expectedAckedSeq: Int64,
        syncAt: Date = Date()
    ) throws -> Bool {
        assertOffMainThread()
        try openIfNeeded()
        return try inTransaction(name: "applySnapshotAndRebase") {
            let state = try readAppStateLocked()
            if state.lastAckedSeq != expectedAckedSeq {
                return false
            }

            try writeServerSnapshotLocked(snapshot, etag: etag, syncAt: syncAt)

            let pending = try readPendingMutationsLocked()
            for mutation in pending {
                try applyMutationLocallyLocked(mutation)
            }

            // Clear last_viewed_trip_id if that trip no longer exists locally.
            if let viewedId = state.lastViewedTripId, try readTripLocked(id: viewedId) == nil {
                let stmt = try prepare("UPDATE app_state SET last_viewed_trip_id = NULL WHERE id = 1;")
                defer { sqlite3_finalize(stmt) }
                try stepDone(stmt)
            }

            return true
        }
    }

    public func touchSyncTimestamp(_ date: Date = Date()) throws {
        assertOffMainThread()
        try openIfNeeded()
        try inTransaction(name: "touchSyncTimestamp") {
            let stmt = try prepare("UPDATE app_state SET last_sync_at = ? WHERE id = 1;")
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, date.timeIntervalSince1970)
            try stepDone(stmt)
        }
    }

    // MARK: - Optimistic Local Writes + Queueing

    /// Resolves any pending `merge_trips` chain so mutations queued AFTER a merge target the merged trip,
    /// while mutations queued BEFORE the merge retain their original `trip_id`.
    private func resolvePostMergeTripIdLocked(_ tripId: String) throws -> String {
        let pending = try readPendingMutationsLocked()
        var current = tripId
        var visited = Set<String>()
        while !visited.contains(current) {
            visited.insert(current)
            if let merge = pending.first(where: { $0.kind == .mergeTrips && $0.tripId == current }),
               let payload = try? decodeJSONString(MergeTripsMutationPayload.self, from: merge.payloadJson) {
                current = payload.into
            } else {
                break
            }
        }
        return current
    }

    @discardableResult
    public func enqueueAddReservation(
        tripId: String,
        reservationId: String = UUID().uuidString.lowercased(),
        fields: ReservationFields,
        ingestId: String? = nil,
        addedBy: String? = nil,
        mutationId: String = UUID().uuidString.lowercased()
    ) throws -> QueuedMutation {
        assertOffMainThread()
        try openIfNeeded()
        return try inTransaction(name: "enqueueAddReservation") {
            let targetTripId = try resolvePostMergeTripIdLocked(tripId)
            let payload = AddReservationMutationPayload(
                reservationId: reservationId,
                fields: fields,
                ingestId: ingestId,
                addedBy: addedBy
            )
            let mutation = try insertMutationLocked(
                mutationId: mutationId,
                kind: .addReservation,
                tripId: targetTripId,
                entityId: reservationId,
                payloadJson: try encodeJSONString(payload)
            )
            try applyMutationLocallyLocked(mutation)
            return mutation
        }
    }

    @discardableResult
    public func enqueuePatchReservation(
        tripId: String,
        reservationId: String,
        patch: ReservationPatch,
        mutationId: String = UUID().uuidString.lowercased()
    ) throws -> QueuedMutation {
        assertOffMainThread()
        try openIfNeeded()
        return try inTransaction(name: "enqueuePatchReservation") {
            let targetTripId = try resolvePostMergeTripIdLocked(tripId)
            let payload = PatchReservationMutationPayload(reservationId: reservationId, patch: patch)
            let mutation = try insertMutationLocked(
                mutationId: mutationId,
                kind: .patchReservation,
                tripId: targetTripId,
                entityId: reservationId,
                payloadJson: try encodeJSONString(payload)
            )
            try applyMutationLocallyLocked(mutation)
            return mutation
        }
    }

    @discardableResult
    public func enqueueDeleteReservation(
        tripId: String,
        reservationId: String,
        mutationId: String = UUID().uuidString.lowercased()
    ) throws -> QueuedMutation {
        assertOffMainThread()
        try openIfNeeded()
        return try inTransaction(name: "enqueueDeleteReservation") {
            let targetTripId = try resolvePostMergeTripIdLocked(tripId)
            let payload = DeleteReservationMutationPayload(reservationId: reservationId)
            let mutation = try insertMutationLocked(
                mutationId: mutationId,
                kind: .deleteReservation,
                tripId: targetTripId,
                entityId: reservationId,
                payloadJson: try encodeJSONString(payload)
            )
            try applyMutationLocallyLocked(mutation)
            return mutation
        }
    }

    @discardableResult
    public func enqueueRenameTrip(
        tripId: String,
        name: String,
        mutationId: String = UUID().uuidString.lowercased()
    ) throws -> QueuedMutation {
        assertOffMainThread()
        try openIfNeeded()
        return try inTransaction(name: "enqueueRenameTrip") {
            let targetTripId = try resolvePostMergeTripIdLocked(tripId)
            let payload = RenameTripMutationPayload(name: name)
            let mutation = try insertMutationLocked(
                mutationId: mutationId,
                kind: .renameTrip,
                tripId: targetTripId,
                entityId: nil,
                payloadJson: try encodeJSONString(payload)
            )
            try applyMutationLocallyLocked(mutation)
            return mutation
        }
    }

    @discardableResult
    public func enqueueMergeTrips(
        tripId: String,
        into targetId: String,
        mutationId: String = UUID().uuidString.lowercased()
    ) throws -> QueuedMutation {
        assertOffMainThread()
        try openIfNeeded()
        return try inTransaction(name: "enqueueMergeTrips") {
            let sourceTripId = try resolvePostMergeTripIdLocked(tripId)
            let destTripId = try resolvePostMergeTripIdLocked(targetId)
            let payload = MergeTripsMutationPayload(into: destTripId)
            let mutation = try insertMutationLocked(
                mutationId: mutationId,
                kind: .mergeTrips,
                tripId: sourceTripId,
                entityId: destTripId,
                payloadJson: try encodeJSONString(payload)
            )
            try applyMutationLocallyLocked(mutation)
            return mutation
        }
    }

    @discardableResult
    public func enqueueDeleteTrip(
        tripId: String,
        mutationId: String = UUID().uuidString.lowercased()
    ) throws -> QueuedMutation {
        assertOffMainThread()
        try openIfNeeded()
        return try inTransaction(name: "enqueueDeleteTrip") {
            let targetTripId = try resolvePostMergeTripIdLocked(tripId)
            let mutation = try insertMutationLocked(
                mutationId: mutationId,
                kind: .deleteTrip,
                tripId: targetTripId,
                entityId: nil,
                payloadJson: "{}"
            )
            try applyMutationLocallyLocked(mutation)
            return mutation
        }
    }

    @discardableResult
    public func enqueueAcceptInvite(
        tripId: String,
        mutationId: String = UUID().uuidString.lowercased()
    ) throws -> QueuedMutation {
        assertOffMainThread()
        try openIfNeeded()
        return try inTransaction(name: "enqueueAcceptInvite") {
            let mutation = try insertMutationLocked(
                mutationId: mutationId,
                kind: .acceptInvite,
                tripId: tripId,
                entityId: nil,
                payloadJson: "{}"
            )
            try applyMutationLocallyLocked(mutation)
            return mutation
        }
    }

    @discardableResult
    public func enqueueDeclineInvite(
        tripId: String,
        mutationId: String = UUID().uuidString.lowercased()
    ) throws -> QueuedMutation {
        assertOffMainThread()
        try openIfNeeded()
        return try inTransaction(name: "enqueueDeclineInvite") {
            let mutation = try insertMutationLocked(
                mutationId: mutationId,
                kind: .declineInvite,
                tripId: tripId,
                entityId: nil,
                payloadJson: "{}"
            )
            try applyMutationLocallyLocked(mutation)
            return mutation
        }
    }

    @discardableResult
    public func enqueueLeaveTrip(
        tripId: String,
        mutationId: String = UUID().uuidString.lowercased()
    ) throws -> QueuedMutation {
        assertOffMainThread()
        try openIfNeeded()
        return try inTransaction(name: "enqueueLeaveTrip") {
            let mutation = try insertMutationLocked(
                mutationId: mutationId,
                kind: .leaveTrip,
                tripId: tripId,
                entityId: nil,
                payloadJson: "{}"
            )
            try applyMutationLocallyLocked(mutation)
            return mutation
        }
    }

    @discardableResult
    public func enqueueSetFeedShown(
        tripId: String,
        shown: Bool,
        mutationId: String = UUID().uuidString.lowercased()
    ) throws -> QueuedMutation {
        assertOffMainThread()
        try openIfNeeded()
        return try inTransaction(name: "enqueueSetFeedShown") {
            let payload = SetFeedShownMutationPayload(shown: shown)
            let mutation = try insertMutationLocked(
                mutationId: mutationId,
                kind: .setFeedShown,
                tripId: tripId,
                entityId: nil,
                payloadJson: try encodeJSONString(payload)
            )
            try applyMutationLocallyLocked(mutation)
            return mutation
        }
    }

    @discardableResult
    public func enqueueDismissNotifications(
        upTo: Date?,
        mutationId: String = UUID().uuidString.lowercased()
    ) throws -> QueuedMutation {
        assertOffMainThread()
        try openIfNeeded()
        return try inTransaction(name: "enqueueDismissNotifications") {
            let payload = DismissNotificationsMutationPayload(upTo: upTo)
            let mutation = try insertMutationLocked(
                mutationId: mutationId,
                kind: .dismissNotifications,
                tripId: nil,
                entityId: nil,
                payloadJson: try encodeJSONString(payload)
            )
            try applyMutationLocallyLocked(mutation)
            return mutation
        }
    }

    @discardableResult
    public func enqueueReclassifyInbox(
        ingestId: String,
        mutationId: String = UUID().uuidString.lowercased()
    ) throws -> QueuedMutation {
        assertOffMainThread()
        try openIfNeeded()
        return try inTransaction(name: "enqueueReclassifyInbox") {
            let mutation = try insertMutationLocked(
                mutationId: mutationId,
                kind: .reclassifyInbox,
                tripId: nil,
                entityId: ingestId,
                payloadJson: "{}"
            )
            try applyMutationLocallyLocked(mutation)
            return mutation
        }
    }

    // MARK: - Queue Lifecycle (SyncEngine)

    public func acknowledgeMutation(seq: Int64, updatedTrip: TripEnvelope? = nil) throws {
        assertOffMainThread()
        try openIfNeeded()
        try inTransaction(name: "acknowledgeMutation") {
            let del = try prepare("DELETE FROM mutation_queue WHERE seq = ?;")
            defer { sqlite3_finalize(del) }
            sqlite3_bind_int64(del, 1, seq)
            try stepDone(del)

            let bump = try prepare("UPDATE app_state SET last_acked_seq = MAX(last_acked_seq, ?) WHERE id = 1;")
            defer { sqlite3_finalize(bump) }
            sqlite3_bind_int64(bump, 1, seq)
            try stepDone(bump)

            if let updatedTrip {
                try upsertTripEnvelopeLocked(updatedTrip)
                // Re-apply any remaining pending mutations targeting this trip so newer optimistic edits survive
                let remaining = try readPendingMutationsLocked()
                for m in remaining where m.tripId == updatedTrip.trip.id || m.entityId == updatedTrip.trip.id {
                    try applyMutationLocallyLocked(m)
                }
            }
        }
    }

    /// Handles HTTP 409 Conflict on `add_reservation`: pops the duplicate add, bumps `last_acked_seq`,
    /// clears `last_sync_etag` so the next pull reconverges, and quarantines (`status = 'failed'`)
    /// any subsequent queued `patch_reservation` or `delete_reservation` targeting that `reservation_id`.
    public func resolve409DuplicateAddReservation(seq: Int64, reservationId: String) throws {
        assertOffMainThread()
        try openIfNeeded()
        try inTransaction(name: "resolve409DuplicateAdd") {
            let delAdd = try prepare("DELETE FROM mutation_queue WHERE seq = ?;")
            defer { sqlite3_finalize(delAdd) }
            sqlite3_bind_int64(delAdd, 1, seq)
            try stepDone(delAdd)

            let quarantineCascade = try prepare("""
                UPDATE mutation_queue
                SET status = 'failed',
                    attempt_count = attempt_count + 1,
                    last_error = ?
                WHERE seq > ? AND entity_id = ? AND kind IN ('patch_reservation', 'delete_reservation');
                """)
            defer { sqlite3_finalize(quarantineCascade) }
            bindText(
                quarantineCascade,
                1,
                "Could not sync edit because the original reservation was already added (409 duplicate)."
            )
            sqlite3_bind_int64(quarantineCascade, 2, seq)
            bindText(quarantineCascade, 3, reservationId)
            try stepDone(quarantineCascade)

            let bump = try prepare("""
                UPDATE app_state
                SET last_acked_seq = MAX(last_acked_seq, ?),
                    last_sync_etag = NULL
                WHERE id = 1;
                """)
            defer { sqlite3_finalize(bump) }
            sqlite3_bind_int64(bump, 1, seq)
            try stepDone(bump)
        }
    }

    public func markMutationFailed(seq: Int64, error: String) throws {
        assertOffMainThread()
        try openIfNeeded()
        try inTransaction(name: "markMutationFailed") {
            let stmt = try prepare("""
                UPDATE mutation_queue
                SET status = 'failed', attempt_count = attempt_count + 1, last_error = ?
                WHERE seq = ?;
                """)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, error)
            sqlite3_bind_int64(stmt, 2, seq)
            try stepDone(stmt)

            try exec("UPDATE app_state SET last_sync_etag = NULL WHERE id = 1;")
        }
    }

    public func recordTransientMutationError(seq: Int64, error: String) throws {
        assertOffMainThread()
        try openIfNeeded()
        try inTransaction(name: "recordTransientMutationError") {
            let stmt = try prepare("""
                UPDATE mutation_queue
                SET attempt_count = attempt_count + 1, last_error = ?
                WHERE seq = ?;
                """)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, error)
            sqlite3_bind_int64(stmt, 2, seq)
            try stepDone(stmt)
        }
    }

    public func retryFailedMutation(seq: Int64) throws {
        assertOffMainThread()
        try openIfNeeded()
        try inTransaction(name: "retryFailedMutation") {
            let stmt = try prepare("UPDATE mutation_queue SET status = 'pending', last_error = NULL WHERE seq = ?;")
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, seq)
            try stepDone(stmt)
        }
    }

    public func discardMutation(seq: Int64) throws {
        assertOffMainThread()
        try openIfNeeded()
        try inTransaction(name: "discardMutation") {
            let stmt = try prepare("DELETE FROM mutation_queue WHERE seq = ?;")
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, seq)
            try stepDone(stmt)

            try exec("UPDATE app_state SET last_sync_etag = NULL WHERE id = 1;")
        }
    }

    public func rewriteMutationTripId(seq: Int64, newTripId: String) throws {
        assertOffMainThread()
        try openIfNeeded()
        try inTransaction(name: "rewriteMutationTripId") {
            let stmt = try prepare("UPDATE mutation_queue SET trip_id = ? WHERE seq = ?;")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, newTripId)
            sqlite3_bind_int64(stmt, 2, seq)
            try stepDone(stmt)
        }
    }

    // MARK: - Direct Domain Updates (Sharing / Inbox)

    public func updateTripMembers(tripId: String, members: [TripMember]) throws {
        assertOffMainThread()
        try openIfNeeded()
        try inTransaction(name: "updateTripMembers") {
            let stmt = try prepare("UPDATE trips SET members_json = ? WHERE id = ?;")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, try encodeJSONString(members))
            bindText(stmt, 2, tripId)
            try stepDone(stmt)
        }
    }

    public func updateTripLinks(tripId: String, links: [ShareLink]) throws {
        assertOffMainThread()
        try openIfNeeded()
        try inTransaction(name: "updateTripLinks") {
            let stmt = try prepare("UPDATE trips SET links_json = ? WHERE id = ?;")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, try encodeJSONString(links))
            bindText(stmt, 2, tripId)
            try stepDone(stmt)
        }
    }

    public func upsertInboxItems(_ items: [InboxItem]) throws {
        assertOffMainThread()
        try openIfNeeded()
        try inTransaction(name: "upsertInboxItems") {
            for item in items {
                let stmt = try prepare("""
                    INSERT INTO inbox_items (ingest_id, received_at, payload_json)
                    VALUES (?, ?, ?)
                    ON CONFLICT(ingest_id) DO UPDATE SET
                        received_at = excluded.received_at,
                        payload_json = excluded.payload_json;
                    """)
                defer { sqlite3_finalize(stmt) }
                bindText(stmt, 1, item.ingestId)
                sqlite3_bind_double(stmt, 2, item.receivedAt.timeIntervalSince1970)
                bindText(stmt, 3, try encodeJSONString(item))
                try stepDone(stmt)
            }
        }
    }

    // MARK: - Pending Uploads

    public func enqueuePendingUpload(_ upload: PendingUpload) throws {
        assertOffMainThread()
        try openIfNeeded()
        try inTransaction(name: "enqueuePendingUpload") {
            let stmt = try prepare("""
                INSERT OR IGNORE INTO pending_uploads
                    (upload_id, source, text_body, file_rel_path, filename, content_type, status, created_at, attempt_count, last_error)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                """)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, upload.uploadId)
            bindText(stmt, 2, upload.source.rawValue)
            bindOptionalText(stmt, 3, upload.textBody)
            bindOptionalText(stmt, 4, upload.fileRelPath)
            bindOptionalText(stmt, 5, upload.filename)
            bindText(stmt, 6, upload.contentType)
            bindText(stmt, 7, upload.status.rawValue)
            sqlite3_bind_double(stmt, 8, upload.createdAt.timeIntervalSince1970)
            sqlite3_bind_int(stmt, 9, Int32(upload.attemptCount))
            bindOptionalText(stmt, 10, upload.lastError)
            try stepDone(stmt)
        }
    }

    public func importStagedManifest(_ manifest: StagedUploadManifest) throws {
        let upload = PendingUpload(
            uploadId: manifest.uploadId,
            source: manifest.source,
            textBody: manifest.textBody,
            fileRelPath: manifest.fileRelPath,
            filename: manifest.filename,
            contentType: manifest.contentType,
            status: .pending,
            createdAt: manifest.createdAt
        )
        try enqueuePendingUpload(upload)
    }

    public func removePendingUpload(uploadId: String) throws {
        assertOffMainThread()
        try openIfNeeded()
        try inTransaction(name: "removePendingUpload") {
            let stmt = try prepare("DELETE FROM pending_uploads WHERE upload_id = ?;")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, uploadId)
            try stepDone(stmt)
        }
    }

    public func markPendingUploadFailed(uploadId: String, error: String) throws {
        assertOffMainThread()
        try openIfNeeded()
        try inTransaction(name: "markPendingUploadFailed") {
            let stmt = try prepare("""
                UPDATE pending_uploads
                SET status = 'failed', attempt_count = attempt_count + 1, last_error = ?
                WHERE upload_id = ?;
                """)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, error)
            bindText(stmt, 2, uploadId)
            try stepDone(stmt)
        }
    }

    public func recordTransientUploadError(uploadId: String, error: String) throws {
        assertOffMainThread()
        try openIfNeeded()
        try inTransaction(name: "recordTransientUploadError") {
            let stmt = try prepare("""
                UPDATE pending_uploads
                SET attempt_count = attempt_count + 1, last_error = ?
                WHERE upload_id = ?;
                """)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, error)
            bindText(stmt, 2, uploadId)
            try stepDone(stmt)
        }
    }

    public func retryPendingUpload(uploadId: String) throws {
        assertOffMainThread()
        try openIfNeeded()
        try inTransaction(name: "retryPendingUpload") {
            let stmt = try prepare("UPDATE pending_uploads SET status = 'pending', last_error = NULL WHERE upload_id = ?;")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, uploadId)
            try stepDone(stmt)
        }
    }

    // MARK: - Internal Local Mutation Application (Used by both Optimistic Enqueue & Rebase)

    private func applyMutationLocallyLocked(_ mutation: QueuedMutation) throws {
        switch mutation.kind {
        case .addReservation:
            guard let tripId = mutation.tripId,
                  var envelope = try readTripLocked(id: tripId) else { return }
            let payload = try decodeJSONString(AddReservationMutationPayload.self, from: mutation.payloadJson)
            let newRes = Reservation(
                id: payload.reservationId,
                fields: payload.fields,
                sourceIngestId: payload.ingestId,
                addedBy: payload.addedBy
            )
            envelope.trip.reservations.removeAll { $0.id == newRes.id }
            envelope.trip.reservations.append(newRes)
            envelope.summary = envelope.trip.computedSummary()
            try upsertTripEnvelopeLocked(envelope)

        case .patchReservation:
            guard let tripId = mutation.tripId,
                  var envelope = try readTripLocked(id: tripId) else { return }
            let payload = try decodeJSONString(PatchReservationMutationPayload.self, from: mutation.payloadJson)
            if let idx = envelope.trip.reservations.firstIndex(where: { $0.id == payload.reservationId }) {
                envelope.trip.reservations[idx] = payload.patch.applying(to: envelope.trip.reservations[idx])
                envelope.summary = envelope.trip.computedSummary()
                try upsertTripEnvelopeLocked(envelope)
            }

        case .deleteReservation:
            guard let tripId = mutation.tripId,
                  var envelope = try readTripLocked(id: tripId) else { return }
            let payload = try decodeJSONString(DeleteReservationMutationPayload.self, from: mutation.payloadJson)
            envelope.trip.reservations.removeAll { $0.id == payload.reservationId }
            if envelope.trip.reservations.isEmpty {
                // Mirrors server behavior: deleting the last reservation deletes the trip.
                try deleteTripLocked(id: tripId)
                try clearLastViewedIfMatchingLocked(tripId)
            } else {
                envelope.summary = envelope.trip.computedSummary()
                try upsertTripEnvelopeLocked(envelope)
            }

        case .renameTrip:
            guard let tripId = mutation.tripId,
                  var envelope = try readTripLocked(id: tripId) else { return }
            let payload = try decodeJSONString(RenameTripMutationPayload.self, from: mutation.payloadJson)
            envelope.trip.name = payload.name
            envelope.summary.name = payload.name
            try upsertTripEnvelopeLocked(envelope)

        case .mergeTrips:
            guard let sourceId = mutation.tripId else { return }
            let payload = try decodeJSONString(MergeTripsMutationPayload.self, from: mutation.payloadJson)
            guard let source = try readTripLocked(id: sourceId),
                  var target = try readTripLocked(id: payload.into) else { return }
            let existingIds = Set(target.trip.reservations.map(\.id))
            for r in source.trip.reservations where !existingIds.contains(r.id) {
                target.trip.reservations.append(r)
            }
            target.summary = target.trip.computedSummary()
            try deleteTripLocked(id: sourceId)
            try upsertTripEnvelopeLocked(target)
            try clearLastViewedIfMatchingLocked(sourceId)

        case .deleteTrip, .leaveTrip:
            guard let tripId = mutation.tripId else { return }
            try deleteTripLocked(id: tripId)
            try clearLastViewedIfMatchingLocked(tripId)

        case .acceptInvite, .declineInvite:
            guard let tripId = mutation.tripId else { return }
            let stmt = try prepare("DELETE FROM invites WHERE trip_id = ?;")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, tripId)
            try stepDone(stmt)

        case .setFeedShown:
            guard let tripId = mutation.tripId else { return }
            let payload = try decodeJSONString(SetFeedShownMutationPayload.self, from: mutation.payloadJson)
            let stmt = try prepare("UPDATE trips SET in_feed = ? WHERE id = ?;")
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, payload.shown ? 1 : 0)
            bindText(stmt, 2, tripId)
            try stepDone(stmt)

        case .dismissNotifications:
            let payload = try decodeJSONString(DismissNotificationsMutationPayload.self, from: mutation.payloadJson)
            if let upTo = payload.upTo {
                let stmt = try prepare("DELETE FROM notifications WHERE at_ts <= ?;")
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_double(stmt, 1, upTo.timeIntervalSince1970)
                try stepDone(stmt)
            } else {
                try exec("DELETE FROM notifications;")
            }

        case .reclassifyInbox:
            guard let ingestId = mutation.entityId else { return }
            let select = try prepare("SELECT payload_json FROM inbox_items WHERE ingest_id = ?;")
            defer { sqlite3_finalize(select) }
            bindText(select, 1, ingestId)
            if sqlite3_step(select) == SQLITE_ROW,
               let json = columnText(select, 0),
               var item = try? decodeJSONString(InboxItem.self, from: json) {
                item.state = .queued
                item.reclassifiable = false
                let upd = try prepare("UPDATE inbox_items SET payload_json = ? WHERE ingest_id = ?;")
                defer { sqlite3_finalize(upd) }
                bindText(upd, 1, try encodeJSONString(item))
                bindText(upd, 2, ingestId)
                try stepDone(upd)
            }
        }
    }

    // MARK: - Internal Locked SQL Helpers

    private func writeServerSnapshotLocked(_ snapshot: SyncSnapshot, etag: String?, syncAt: Date) throws {
        try exec("DELETE FROM reservations;")
        try exec("DELETE FROM trips;")
        try exec("DELETE FROM invites;")
        try exec("DELETE FROM inbox_items;")
        try exec("DELETE FROM notifications;")

        for env in snapshot.trips {
            try upsertTripEnvelopeLocked(env)
        }
        for invite in snapshot.invites {
            let stmt = try prepare("INSERT INTO invites (trip_id, payload_json) VALUES (?, ?);")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, invite.tripId)
            bindText(stmt, 2, try encodeJSONString(invite))
            try stepDone(stmt)
        }
        for item in snapshot.inbox {
            let stmt = try prepare("INSERT INTO inbox_items (ingest_id, received_at, payload_json) VALUES (?, ?, ?);")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, item.ingestId)
            sqlite3_bind_double(stmt, 2, item.receivedAt.timeIntervalSince1970)
            bindText(stmt, 3, try encodeJSONString(item))
            try stepDone(stmt)
        }
        for note in snapshot.notifications {
            let stmt = try prepare("INSERT INTO notifications (id, at_ts, payload_json) VALUES (?, ?, ?);")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, note.id)
            sqlite3_bind_double(stmt, 2, note.at.timeIntervalSince1970)
            bindText(stmt, 3, try encodeJSONString(note))
            try stepDone(stmt)
        }

        let stmt = try prepare("""
            UPDATE app_state
            SET last_sync_etag = ?,
                last_sync_at = ?,
                user_json = ?,
                inbound_address = ?,
                eval_sharing_available = ?
            WHERE id = 1;
            """)
        defer { sqlite3_finalize(stmt) }
        bindOptionalText(stmt, 1, etag)
        sqlite3_bind_double(stmt, 2, syncAt.timeIntervalSince1970)
        bindText(stmt, 3, try encodeJSONString(snapshot.user))
        bindOptionalText(stmt, 4, snapshot.inboundAddress)
        sqlite3_bind_int(stmt, 5, snapshot.evalSharingAvailable ? 1 : 0)
        try stepDone(stmt)
    }

    private func upsertTripEnvelopeLocked(_ env: TripEnvelope) throws {
        let stmt = try prepare("""
            INSERT INTO trips
                (id, owner, name, destination, start_date, end_date, reservation_count, role, shared_by, in_feed, photo_json, added_by_json, sources_json, members_json, links_json)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                owner = excluded.owner,
                name = excluded.name,
                destination = excluded.destination,
                start_date = excluded.start_date,
                end_date = excluded.end_date,
                reservation_count = excluded.reservation_count,
                role = excluded.role,
                shared_by = excluded.shared_by,
                in_feed = excluded.in_feed,
                photo_json = excluded.photo_json,
                added_by_json = excluded.added_by_json,
                sources_json = excluded.sources_json,
                members_json = excluded.members_json,
                links_json = excluded.links_json;
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, env.trip.id)
        bindText(stmt, 2, env.trip.owner)
        bindText(stmt, 3, env.trip.name)
        bindOptionalText(stmt, 4, env.trip.destination)
        bindText(stmt, 5, env.summary.startDate.isoString)
        bindText(stmt, 6, env.summary.endDate.isoString)
        sqlite3_bind_int(stmt, 7, Int32(env.trip.reservations.count))
        bindText(stmt, 8, env.role.rawValue)
        bindOptionalText(stmt, 9, env.sharedBy)
        if let inFeed = env.inFeed {
            sqlite3_bind_int(stmt, 10, inFeed ? 1 : 0)
        } else {
            sqlite3_bind_null(stmt, 10)
        }
        let photoJson = try (env.trip.photo ?? env.summary.photo).map { try encodeJSONString($0) }
        bindOptionalText(stmt, 11, photoJson)
        bindText(stmt, 12, try encodeJSONString(env.addedBy))
        bindText(stmt, 13, try encodeJSONString(env.sources))
        bindText(stmt, 14, try encodeJSONString(env.members))
        bindText(stmt, 15, try encodeJSONString(env.links))
        try stepDone(stmt)

        let delRes = try prepare("DELETE FROM reservations WHERE trip_id = ?;")
        defer { sqlite3_finalize(delRes) }
        bindText(delRes, 1, env.trip.id)
        try stepDone(delRes)

        if !env.trip.reservations.isEmpty {
            let insRes = try prepare("""
                INSERT OR REPLACE INTO reservations (id, trip_id, kind, title, start_local, payload_json)
                VALUES (?, ?, ?, ?, ?, ?);
                """)
            defer { sqlite3_finalize(insRes) }
            for r in env.trip.reservations {
                sqlite3_reset(insRes)
                sqlite3_clear_bindings(insRes)
                bindText(insRes, 1, r.id)
                bindText(insRes, 2, env.trip.id)
                bindText(insRes, 3, r.kind.rawValue)
                bindText(insRes, 4, r.title)
                bindText(insRes, 5, r.startLocal.isoString)
                bindText(insRes, 6, try encodeJSONString(r))
                try stepDone(insRes)
            }
        }
    }

    private func deleteTripLocked(id: String) throws {
        let stmt = try prepare("DELETE FROM trips WHERE id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id)
        try stepDone(stmt)
    }

    private func clearLastViewedIfMatchingLocked(_ tripId: String) throws {
        let stmt = try prepare("UPDATE app_state SET last_viewed_trip_id = NULL WHERE id = 1 AND last_viewed_trip_id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, tripId)
        try stepDone(stmt)
    }

    private func insertMutationLocked(
        mutationId: String,
        kind: MutationKind,
        tripId: String?,
        entityId: String?,
        payloadJson: String
    ) throws -> QueuedMutation {
        let now = Date()
        let stmt = try prepare("""
            INSERT INTO mutation_queue
                (mutation_id, kind, trip_id, entity_id, payload_json, status, created_at, attempt_count, last_error)
            VALUES (?, ?, ?, ?, ?, 'pending', ?, 0, NULL);
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, mutationId)
        bindText(stmt, 2, kind.rawValue)
        bindOptionalText(stmt, 3, tripId)
        bindOptionalText(stmt, 4, entityId)
        bindText(stmt, 5, payloadJson)
        sqlite3_bind_double(stmt, 6, now.timeIntervalSince1970)
        try stepDone(stmt)

        let seq = sqlite3_last_insert_rowid(db)
        return QueuedMutation(
            seq: seq,
            mutationId: mutationId,
            kind: kind,
            tripId: tripId,
            entityId: entityId,
            payloadJson: payloadJson,
            status: .pending,
            createdAt: now,
            attemptCount: 0,
            lastError: nil
        )
    }

    private func readAppStateLocked() throws -> AppStateRecord {
        let stmt = try prepare("""
            SELECT last_viewed_trip_id, last_sync_etag, last_sync_at, last_acked_seq, user_json, inbound_address, eval_sharing_available
            FROM app_state WHERE id = 1;
            """)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            return AppStateRecord()
        }
        let viewed = columnText(stmt, 0)
        let etag = columnText(stmt, 1)
        let syncAt: Date? = sqlite3_column_type(stmt, 2) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))
        let ackedSeq = sqlite3_column_int64(stmt, 3)
        let user: UserProfile? = try columnText(stmt, 4).map { try decodeJSONString(UserProfile.self, from: $0) }
        let inbound = columnText(stmt, 5)
        let evalAvail = sqlite3_column_int(stmt, 6) != 0
        return AppStateRecord(
            lastViewedTripId: viewed,
            lastSyncEtag: etag,
            lastSyncAt: syncAt,
            lastAckedSeq: ackedSeq,
            user: user,
            inboundAddress: inbound,
            evalSharingAvailable: evalAvail
        )
    }

    private func readAllTripsLocked() throws -> [TripEnvelope] {
        var resByTrip: [String: [Reservation]] = [:]
        do {
            let rStmt = try prepare("SELECT trip_id, payload_json FROM reservations ORDER BY trip_id, start_local ASC;")
            defer { sqlite3_finalize(rStmt) }
            while sqlite3_step(rStmt) == SQLITE_ROW {
                guard let tripId = columnText(rStmt, 0), let json = columnText(rStmt, 1) else { continue }
                let res = try decodeJSONString(Reservation.self, from: json)
                resByTrip[tripId, default: []].append(res)
            }
        }

        var envelopes: [TripEnvelope] = []
        let tStmt = try prepare("""
            SELECT id, owner, name, destination, start_date, end_date, reservation_count, role, shared_by, in_feed, photo_json, added_by_json, sources_json, members_json, links_json
            FROM trips
            ORDER BY start_date ASC, name ASC;
            """)
        defer { sqlite3_finalize(tStmt) }
        while sqlite3_step(tStmt) == SQLITE_ROW {
            if let env = try decodeTripRow(tStmt, reservations: resByTrip[columnText(tStmt, 0) ?? ""] ?? []) {
                envelopes.append(env)
            }
        }
        return envelopes
    }

    private func readTripLocked(id: String) throws -> TripEnvelope? {
        var reservations: [Reservation] = []
        do {
            let rStmt = try prepare("SELECT payload_json FROM reservations WHERE trip_id = ? ORDER BY start_local ASC;")
            defer { sqlite3_finalize(rStmt) }
            bindText(rStmt, 1, id)
            while sqlite3_step(rStmt) == SQLITE_ROW {
                if let json = columnText(rStmt, 0) {
                    reservations.append(try decodeJSONString(Reservation.self, from: json))
                }
            }
        }

        let tStmt = try prepare("""
            SELECT id, owner, name, destination, start_date, end_date, reservation_count, role, shared_by, in_feed, photo_json, added_by_json, sources_json, members_json, links_json
            FROM trips WHERE id = ? LIMIT 1;
            """)
        defer { sqlite3_finalize(tStmt) }
        bindText(tStmt, 1, id)
        guard sqlite3_step(tStmt) == SQLITE_ROW else { return nil }
        return try decodeTripRow(tStmt, reservations: reservations)
    }

    private func decodeTripRow(_ stmt: OpaquePointer, reservations: [Reservation]) throws -> TripEnvelope? {
        guard let id = columnText(stmt, 0),
              let owner = columnText(stmt, 1),
              let name = columnText(stmt, 2),
              let startStr = columnText(stmt, 4),
              let endStr = columnText(stmt, 5),
              let roleStr = columnText(stmt, 7) else {
            return nil
        }
        let destination = columnText(stmt, 3)
        let resCount = Int(sqlite3_column_int(stmt, 6))
        let role = TripRole(rawValue: roleStr) ?? .view
        let sharedBy = columnText(stmt, 8)
        let inFeed: Bool? = sqlite3_column_type(stmt, 9) == SQLITE_NULL ? nil : (sqlite3_column_int(stmt, 9) != 0)
        let photo: TripPhoto? = try columnText(stmt, 10).map { try decodeJSONString(TripPhoto.self, from: $0) }
        let addedBy: [String: String] = try columnText(stmt, 11).map { try decodeJSONString([String: String].self, from: $0) } ?? [:]
        let sources: [TripSource] = try columnText(stmt, 12).map { try decodeJSONString([TripSource].self, from: $0) } ?? []
        let members: [TripMember] = try columnText(stmt, 13).map { try decodeJSONString([TripMember].self, from: $0) } ?? []
        let links: [ShareLink] = try columnText(stmt, 14).map { try decodeJSONString([ShareLink].self, from: $0) } ?? []

        let trip = Trip(id: id, owner: owner, name: name, destination: destination, reservations: reservations, photo: photo)
        let startDate = LocalDate(isoString: startStr) ?? trip.computedSummary().startDate
        let endDate = LocalDate(isoString: endStr) ?? trip.computedSummary().endDate
        let summary = TripSummary(
            id: id,
            name: name,
            destination: destination,
            startDate: startDate,
            endDate: endDate,
            reservationCount: reservations.isEmpty ? resCount : reservations.count,
            photo: photo
        )
        return TripEnvelope(
            trip: trip,
            summary: summary,
            role: role,
            sharedBy: sharedBy,
            inFeed: inFeed,
            addedBy: addedBy,
            sources: sources,
            members: members,
            links: links
        )
    }

    private func readAllInvitesLocked() throws -> [TripInvite] {
        let stmt = try prepare("SELECT payload_json FROM invites;")
        defer { sqlite3_finalize(stmt) }
        var out: [TripInvite] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let json = columnText(stmt, 0) {
                out.append(try decodeJSONString(TripInvite.self, from: json))
            }
        }
        return out
    }

    private func readAllInboxLocked() throws -> [InboxItem] {
        let stmt = try prepare("SELECT payload_json FROM inbox_items ORDER BY received_at DESC;")
        defer { sqlite3_finalize(stmt) }
        var out: [InboxItem] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let json = columnText(stmt, 0) {
                out.append(try decodeJSONString(InboxItem.self, from: json))
            }
        }
        return out
    }

    private func readAllNotificationsLocked() throws -> [AppNotification] {
        let stmt = try prepare("SELECT payload_json FROM notifications ORDER BY at_ts DESC;")
        defer { sqlite3_finalize(stmt) }
        var out: [AppNotification] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let json = columnText(stmt, 0) {
                out.append(try decodeJSONString(AppNotification.self, from: json))
            }
        }
        return out
    }

    private func readPendingMutationsLocked() throws -> [QueuedMutation] {
        let stmt = try prepare("""
            SELECT seq, mutation_id, kind, trip_id, entity_id, payload_json, status, created_at, attempt_count, last_error
            FROM mutation_queue
            WHERE status = 'pending'
            ORDER BY seq ASC;
            """)
        defer { sqlite3_finalize(stmt) }
        var out: [QueuedMutation] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(try decodeMutationRow(stmt))
        }
        return out
    }

    private func readAllMutationsLocked() throws -> [QueuedMutation] {
        let stmt = try prepare("""
            SELECT seq, mutation_id, kind, trip_id, entity_id, payload_json, status, created_at, attempt_count, last_error
            FROM mutation_queue
            ORDER BY seq ASC;
            """)
        defer { sqlite3_finalize(stmt) }
        var out: [QueuedMutation] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(try decodeMutationRow(stmt))
        }
        return out
    }

    private func decodeMutationRow(_ stmt: OpaquePointer) throws -> QueuedMutation {
        let seq = sqlite3_column_int64(stmt, 0)
        let mutationId = columnText(stmt, 1) ?? ""
        let kindRaw = columnText(stmt, 2) ?? ""
        let kind = MutationKind(rawValue: kindRaw) ?? .renameTrip
        let tripId = columnText(stmt, 3)
        let entityId = columnText(stmt, 4)
        let payloadJson = columnText(stmt, 5) ?? "{}"
        let status = MutationStatus(rawValue: columnText(stmt, 6) ?? "pending") ?? .pending
        let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 7))
        let attempts = Int(sqlite3_column_int(stmt, 8))
        let lastError = columnText(stmt, 9)
        return QueuedMutation(
            seq: seq,
            mutationId: mutationId,
            kind: kind,
            tripId: tripId,
            entityId: entityId,
            payloadJson: payloadJson,
            status: status,
            createdAt: createdAt,
            attemptCount: attempts,
            lastError: lastError
        )
    }

    private func readAllPendingUploadsLocked() throws -> [PendingUpload] {
        let stmt = try prepare("""
            SELECT upload_id, source, text_body, file_rel_path, filename, content_type, status, created_at, attempt_count, last_error
            FROM pending_uploads
            ORDER BY created_at ASC;
            """)
        defer { sqlite3_finalize(stmt) }
        var out: [PendingUpload] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(decodePendingUploadRow(stmt))
        }
        return out
    }

    private func decodePendingUploadRow(_ stmt: OpaquePointer) -> PendingUpload {
        PendingUpload(
            uploadId: columnText(stmt, 0) ?? "",
            source: IngestSource(rawValue: columnText(stmt, 1) ?? "upload") ?? .upload,
            textBody: columnText(stmt, 2),
            fileRelPath: columnText(stmt, 3),
            filename: columnText(stmt, 4),
            contentType: columnText(stmt, 5) ?? "application/octet-stream",
            status: PendingUploadStatus(rawValue: columnText(stmt, 6) ?? "pending") ?? .pending,
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 7)),
            attemptCount: Int(sqlite3_column_int(stmt, 8)),
            lastError: columnText(stmt, 9)
        )
    }

    // MARK: - Low-Level SQLite Helpers

    private func assertOffMainThread() {
        #if DEBUG
        dispatchPrecondition(condition: .notOnQueue(.main))
        #endif
    }

    private func inTransaction<T>(name: String, _ body: () throws -> T) throws -> T {
        let endTask = backgroundTaskHook?(name)
        defer { endTask?() }
        return try perfMonitor.measure(.sqliteTransaction, detail: name) {
            try exec("BEGIN IMMEDIATE;")
            do {
                let result = try body()
                try exec("COMMIT;")
                return result
            } catch {
                try? exec("ROLLBACK;")
                throw error
            }
        }
    }

    private func exec(_ sql: String) throws {
        guard let db else { throw SQLiteStoreError.openFailed("Database not open") }
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let message = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            if let errMsg { sqlite3_free(errMsg) }
            throw SQLiteStoreError.stepFailed(message)
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        guard let db else { throw SQLiteStoreError.openFailed("Database not open") }
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw SQLiteStoreError.statementFailed(String(cString: sqlite3_errmsg(db)))
        }
        return stmt
    }

    private func stepDone(_ stmt: OpaquePointer) throws {
        let rc = sqlite3_step(stmt)
        if rc != SQLITE_DONE && rc != SQLITE_ROW {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            throw SQLiteStoreError.stepFailed(msg)
        }
    }

    private func queryInt32(_ sql: String) throws -> Int32 {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return sqlite3_column_int(stmt, 0)
    }

    private func queryString(_ sql: String) throws -> String? {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return columnText(stmt, 0)
    }

    private func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, SQLITE_TRANSIENT)
    }

    private func bindOptionalText(_ stmt: OpaquePointer, _ index: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(stmt, index, value, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, index) else {
            return nil
        }
        return String(cString: ptr)
    }

    private func encodeJSONString<T: Encodable>(_ value: T) throws -> String {
        let data = try encoder.encode(value)
        return String(decoding: data, as: UTF8.self)
    }

    private func decodeJSONString<T: Decodable>(_ type: T.Type, from string: String) throws -> T {
        try decoder.decode(type, from: Data(string.utf8))
    }
}
