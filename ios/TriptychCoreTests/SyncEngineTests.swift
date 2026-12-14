import Foundation
import XCTest
@testable import TriptychCore

private final class StubHTTPTransport: HTTPTransport, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) async throws -> HTTPResponseData
    private let handler: Handler
    private let recorded = LockBox<[URLRequest]>([])

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> HTTPResponseData {
        recorded.withLock { $0.append(request) }
        return try await handler(request)
    }

    var requests: [URLRequest] {
        recorded.withLock { $0 }
    }
}

final class SyncEngineTests: XCTestCase {
    private let serverURL = URL(string: "https://triptych.example.com")!
    private let encoder = TriptychJSON.makeEncoder()

    private static func makeTrip(id: String, name: String, reservations: [Reservation]) -> TripEnvelope {
        TripEnvelope(trip: Trip(id: id, owner: "u1", name: name, reservations: reservations), role: .owner)
    }

    private static func makeReservation(id: String, title: String, seat: String? = "12A", notes: String? = "Orig") -> Reservation {
        Reservation(
            id: id,
            kind: .flight,
            title: title,
            startLocal: LocalDateTime(year: 2026, month: 8, day: 1, hour: 10, minute: 0),
            startTz: "Europe/London",
            endLocal: LocalDateTime(year: 2026, month: 8, day: 1, hour: 12, minute: 0),
            endTz: "Europe/Paris",
            seat: seat,
            notes: notes
        )
    }

    private static func makeSnapshot(trips: [TripEnvelope]) -> SyncSnapshot {
        SyncSnapshot(
            user: UserProfile(id: "u1", email: "user@example.com"),
            inboundAddress: "plans@example.com",
            evalSharingAvailable: false,
            serverTime: Date(),
            trips: trips
        )
    }

    func testURLSessionTransportDisablesURLCache() {
        let transport = URLSessionHTTPTransport()
        XCTAssertNil(transport.session.configuration.urlCache)
        XCTAssertEqual(transport.session.configuration.requestCachePolicy, .reloadIgnoringLocalCacheData)
    }

    func testReservationPatchEncodesOnlyChangedAndExplicitNullClearedFields() throws {
        let original = Self.makeReservation(id: "r1", title: "BA 100", seat: "12A", notes: "Check bag").fields
        var edited = original
        edited.title = "BA 101"
        edited.seat = nil // explicitly cleared
        // notes untouched

        let patch = ReservationPatch.diff(from: original, to: edited)
        let data = try TriptychJSON.makeEncoder().encode(patch)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(json.keys.sorted(), ["seat", "title"])
        XCTAssertEqual(json["title"] as? String, "BA 101")
        XCTAssertTrue(json["seat"] is NSNull, "Cleared optional field must serialize as explicit JSON null")
        XCTAssertNil(json["notes"], "Unchanged fields must be omitted")
    }

    func testAtomicSnapshotRebasePreservesPendingOfflineEdits() async throws {
        let store = SQLiteStore(inMemory: true)
        let baseTrip = Self.makeTrip(id: "t1", name: "Paris", reservations: [Self.makeReservation(id: "r1", title: "AF 100")])
        try await store.seedSnapshot(Self.makeSnapshot(trips: [baseTrip]))

        // Queue offline edit
        _ = try await store.enqueuePatchReservation(
            tripId: "t1",
            reservationId: "r1",
            patch: ReservationPatch(seat: .set("1A"))
        )

        // Server returns a newer snapshot (e.g., server added another reservation r2, still has old seat 12A on r1)
        let serverTrip = Self.makeTrip(id: "t1", name: "Paris", reservations: [
            Self.makeReservation(id: "r1", title: "AF 100", seat: "12A"),
            Self.makeReservation(id: "r2", title: "Hotel Lutetia"),
        ])
        let applied = try await store.applySnapshotAndRebase(
            snapshot: Self.makeSnapshot(trips: [serverTrip]),
            etag: "W/\"abc\"",
            expectedAckedSeq: 0
        )
        XCTAssertTrue(applied)

        let cached = try await store.loadCachedSnapshot()
        let r1 = cached.trips[0].trip.reservations.first { $0.id == "r1" }
        let r2 = cached.trips[0].trip.reservations.first { $0.id == "r2" }
        XCTAssertEqual(r1?.seat, "1A", "Pending mutation must be rebased onto server snapshot")
        XCTAssertNotNil(r2, "New server reservation must be present")
        XCTAssertEqual(cached.appState.lastSyncEtag, "W/\"abc\"")
    }

    func testInFlightAckDiscardGuardRefetchesFreshSnapshot() async throws {
        let store = SQLiteStore(inMemory: true)
        let initial = Self.makeTrip(id: "t1", name: "Old Name", reservations: [Self.makeReservation(id: "r1", title: "F1")])
        try await store.seedSnapshot(Self.makeSnapshot(trips: [initial]))
        let m = try await store.enqueueRenameTrip(tripId: "t1", name: "New Name")

        let callCount = LockBox<Int>(0)
        let transport = StubHTTPTransport { [store, encoder] _ in
            let count = callCount.withLock { c -> Int in c += 1; return c }
            if count == 1 {
                // Simulate a mutation ack landing WHILE the first GET /api/v1/sync is in flight!
                try await store.acknowledgeMutation(seq: m.seq)
                let stale = Self.makeSnapshot(trips: [Self.makeTrip(id: "t1", name: "Old Name", reservations: [Self.makeReservation(id: "r1", title: "F1")])])
                return HTTPResponseData(statusCode: 200, headers: ["ETag": "W/\"stale\""], body: try encoder.encode(stale))
            } else {
                let fresh = Self.makeSnapshot(trips: [Self.makeTrip(id: "t1", name: "New Name", reservations: [Self.makeReservation(id: "r1", title: "F1")])])
                return HTTPResponseData(statusCode: 200, headers: ["ETag": "W/\"fresh\""], body: try encoder.encode(fresh))
            }
        }

        let tokenStore = InMemoryTokenStore(initialTokens: [serverURL: "tok"])
        let engine = SyncEngine(store: store, api: TriptychAPIClient(transport: transport), tokenStore: tokenStore, serverURL: serverURL)

        let ok = await engine.pullSnapshotWithInFlightGuard(token: "tok")
        XCTAssertTrue(ok)
        XCTAssertEqual(callCount.withLock { $0 }, 2, "Stale snapshot must be discarded and refetched")
        let cached = try await store.loadCachedSnapshot()
        XCTAssertEqual(cached.trips.first?.trip.name, "New Name")
        XCTAssertEqual(cached.appState.lastSyncEtag, "W/\"fresh\"")
    }

    func test401PausesQueueWithoutDiscardingEdits() async throws {
        let store = SQLiteStore(inMemory: true)
        try await store.seedSnapshot(Self.makeSnapshot(trips: [Self.makeTrip(id: "t1", name: "Trip", reservations: [Self.makeReservation(id: "r1", title: "F1")])]))
        _ = try await store.enqueueRenameTrip(tripId: "t1", name: "Renamed")

        let transport = StubHTTPTransport { _ in
            HTTPResponseData(statusCode: 401, body: Data(#"{"error":"unauthorized"}"#.utf8))
        }
        let tokenStore = InMemoryTokenStore(initialTokens: [serverURL: "expired"])
        let engine = SyncEngine(store: store, api: TriptychAPIClient(transport: transport), tokenStore: tokenStore, serverURL: serverURL)

        let observedAuth = LockBox<AuthState?>(nil)
        await engine.setEventHandler { event in
            if case .authStateChanged(let state) = event {
                observedAuth.withLock { $0 = state }
            }
        }

        await engine.syncNow()

        let mutations = try await store.allMutations()
        XCTAssertEqual(mutations.count, 1, "401 must never discard queued mutations")
        XCTAssertEqual(mutations.first?.status, .pending)
        if case .reauthRequired = observedAuth.withLock({ $0 }) {
            // expected
        } else {
            XCTFail("Expected .reauthRequired auth state, got \(String(describing: observedAuth.withLock { $0 }))")
        }
    }

    func test409DuplicateAddReservationQuarantinesDependentEditsAndClearsETag() async throws {
        let store = SQLiteStore(inMemory: true)
        let trip = Self.makeTrip(id: "t1", name: "Trip", reservations: [Self.makeReservation(id: "r0", title: "Existing")])
        _ = try await store.applySnapshotAndRebase(snapshot: Self.makeSnapshot(trips: [trip]), etag: "W/\"before409\"", expectedAckedSeq: 0)

        let dupId = UUID().uuidString.lowercased()
        let fields = Self.makeReservation(id: dupId, title: "Dup Flight").fields
        _ = try await store.enqueueAddReservation(tripId: "t1", reservationId: dupId, fields: fields)
        _ = try await store.enqueuePatchReservation(tripId: "t1", reservationId: dupId, patch: ReservationPatch(seat: .set("9A")))
        _ = try await store.enqueueDeleteReservation(tripId: "t1", reservationId: dupId)
        _ = try await store.enqueueRenameTrip(tripId: "t1", name: "Still Syncs")

        let transport = StubHTTPTransport { [encoder] req in
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST" && path.hasSuffix("/reservations") {
                return HTTPResponseData(statusCode: 409, body: Data(#"{"error":"duplicate"}"#.utf8))
            }
            if req.httpMethod == "POST" && path.hasSuffix("/rename") {
                let updated = Self.makeTrip(id: "t1", name: "Still Syncs", reservations: [Self.makeReservation(id: "r0", title: "Existing")])
                return HTTPResponseData(statusCode: 200, body: try encoder.encode(updated))
            }
            return HTTPResponseData(statusCode: 304)
        }

        let tokenStore = InMemoryTokenStore(initialTokens: [serverURL: "tok"])
        let engine = SyncEngine(store: store, api: TriptychAPIClient(transport: transport), tokenStore: tokenStore, serverURL: serverURL)

        let flushed = await engine.flushMutationQueue(token: "tok")
        XCTAssertTrue(flushed)

        let remaining = try await store.allMutations()
        XCTAssertEqual(remaining.count, 2, "Dependent patch & delete must be quarantined (not deleted silently)")
        XCTAssertTrue(remaining.allSatisfy { $0.status == .failed && $0.entityId == dupId })
        XCTAssertTrue(remaining.allSatisfy { ($0.lastError ?? "").contains("409") })

        let appState = try await store.loadAppState()
        XCTAssertNil(appState.lastSyncEtag, "409 resolution must clear last_sync_etag so next pull reconverges")
        XCTAssertFalse(transport.requests.contains { $0.httpMethod == "PATCH" || $0.httpMethod == "DELETE" }, "Quarantined dependent patch/delete must not be sent")
    }

    func test404DeleteReservationRecoversAfterRemoteMerge() async throws {
        let store = SQLiteStore(inMemory: true)
        let t1 = Self.makeTrip(id: "t1", name: "Source", reservations: [Self.makeReservation(id: "r1", title: "Moved Flight")])
        try await store.seedSnapshot(Self.makeSnapshot(trips: [t1]))

        _ = try await store.enqueueDeleteReservation(tripId: "t1", reservationId: "r1")

        let deletedFromTarget = LockBox<Bool>(false)
        let transport = StubHTTPTransport { [encoder] req in
            let path = req.url?.path ?? ""
            if req.httpMethod == "DELETE" && path == "/api/v1/trips/t1/reservations/r1" {
                return HTTPResponseData(statusCode: 404, body: Data(#"{"error":"not found"}"#.utf8))
            }
            if req.httpMethod == "GET" && path == "/api/v1/sync" {
                // Server reveals r1 was merged into t2!
                let t2 = Self.makeTrip(id: "t2", name: "Merged Target", reservations: [
                    Self.makeReservation(id: "r1", title: "Moved Flight"),
                    Self.makeReservation(id: "r2", title: "Other"),
                ])
                return HTTPResponseData(statusCode: 200, body: try encoder.encode(Self.makeSnapshot(trips: [t2])))
            }
            if req.httpMethod == "DELETE" && path == "/api/v1/trips/t2/reservations/r1" {
                deletedFromTarget.withLock { $0 = true }
                let remaining = Self.makeTrip(id: "t2", name: "Merged Target", reservations: [Self.makeReservation(id: "r2", title: "Other")])
                let resp = DeleteReservationResult(tripStillExists: true, trip: remaining)
                return HTTPResponseData(statusCode: 200, body: try encoder.encode(resp))
            }
            return HTTPResponseData(statusCode: 500)
        }

        let tokenStore = InMemoryTokenStore(initialTokens: [serverURL: "tok"])
        let engine = SyncEngine(store: store, api: TriptychAPIClient(transport: transport), tokenStore: tokenStore, serverURL: serverURL)

        let flushed = await engine.flushMutationQueue(token: "tok")
        XCTAssertTrue(flushed)
        XCTAssertTrue(deletedFromTarget.withLock { $0 }, "Delete must be rewritten to merged trip t2 and executed")
        let remainingMutations = try await store.allMutations()
        XCTAssertTrue(remainingMutations.isEmpty)
    }

    func test404RenameTripQuarantinesAndNeverRetargets() async throws {
        let store = SQLiteStore(inMemory: true)
        let t1 = Self.makeTrip(id: "t1", name: "Old", reservations: [Self.makeReservation(id: "r1", title: "F1")])
        try await store.seedSnapshot(Self.makeSnapshot(trips: [t1]))

        _ = try await store.enqueueRenameTrip(tripId: "t1", name: "My Rename")

        let transport = StubHTTPTransport { [encoder] req in
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST" && path == "/api/v1/trips/t1/rename" {
                return HTTPResponseData(statusCode: 404, body: Data(#"{"error":"trip not found"}"#.utf8))
            }
            if req.httpMethod == "GET" && path == "/api/v1/sync" {
                let t2 = Self.makeTrip(id: "t2", name: "Merged Trip", reservations: [Self.makeReservation(id: "r1", title: "F1")])
                return HTTPResponseData(statusCode: 200, body: try encoder.encode(Self.makeSnapshot(trips: [t2])))
            }
            return HTTPResponseData(statusCode: 500)
        }

        let tokenStore = InMemoryTokenStore(initialTokens: [serverURL: "tok"])
        let engine = SyncEngine(store: store, api: TriptychAPIClient(transport: transport), tokenStore: tokenStore, serverURL: serverURL)

        _ = await engine.flushMutationQueue(token: "tok")

        let mutations = try await store.allMutations()
        XCTAssertEqual(mutations.count, 1)
        XCTAssertEqual(mutations[0].status, .failed, "404 renameTrip must quarantine into Couldn't sync tray")
        XCTAssertFalse(transport.requests.contains { $0.url?.path == "/api/v1/trips/t2/rename" }, "renameTrip must NEVER retarget onto merged trip t2")
    }

    func test429PausesWithoutMarkingFailed() async throws {
        let store = SQLiteStore(inMemory: true)
        try await store.seedSnapshot(Self.makeSnapshot(trips: [Self.makeTrip(id: "t1", name: "Trip", reservations: [Self.makeReservation(id: "r1", title: "F1")])]))
        _ = try await store.enqueueRenameTrip(tripId: "t1", name: "Renamed")

        let transport = StubHTTPTransport { _ in
            HTTPResponseData(statusCode: 429, headers: ["Retry-After": "12"], body: Data(#"{"error":"rate limited"}"#.utf8))
        }
        let tokenStore = InMemoryTokenStore(initialTokens: [serverURL: "tok"])
        let engine = SyncEngine(store: store, api: TriptychAPIClient(transport: transport), tokenStore: tokenStore, serverURL: serverURL)

        let flushed = await engine.flushMutationQueue(token: "tok")
        XCTAssertFalse(flushed)
        let mutations = try await store.allMutations()
        XCTAssertEqual(mutations.count, 1)
        XCTAssertEqual(mutations[0].status, .pending, "429 must not quarantine as permanently failed")
    }

    func testShareUploadStagerAtomicImportAndFlush() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("triptych-stage-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let stager = ShareUploadStager(baseDirectoryURL: tempDir)
        let fileData = Data("Booking confirmation PDF bytes".utf8)
        let manifest = try stager.stageFile(
            data: fileData,
            filename: "ticket.pdf",
            contentType: "application/pdf",
            notify: false
        )

        XCTAssertEqual(stager.listStagedManifests().count, 1)

        let store = SQLiteStore(inMemory: true)
        let uploadedId = LockBox<String?>(nil)
        let transport = StubHTTPTransport { [encoder] req in
            if req.url?.path == "/api/v1/plans" {
                let bodyStr = String(data: req.httpBody ?? Data(), encoding: .utf8) ?? ""
                if bodyStr.contains(manifest.uploadId) {
                    uploadedId.withLock { $0 = manifest.uploadId }
                }
                let items = [InboxItem(
                    ingestId: "ios-u1-\(manifest.uploadId)-0",
                    source: .upload,
                    label: "ticket.pdf",
                    receivedAt: Date(),
                    state: .queued
                )]
                return HTTPResponseData(statusCode: 202, body: try encoder.encode(items))
            }
            return HTTPResponseData(statusCode: 304)
        }

        let tokenStore = InMemoryTokenStore(initialTokens: [serverURL: "tok"])
        let engine = SyncEngine(store: store, api: TriptychAPIClient(transport: transport), tokenStore: tokenStore, stager: stager, serverURL: serverURL)

        await engine.syncNow()

        XCTAssertEqual(uploadedId.withLock { $0 }, manifest.uploadId)
        XCTAssertTrue(stager.listStagedManifests().isEmpty, "Manifest JSON must be removed after import")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stager.fileURL(forRelPath: manifest.fileRelPath!).path), "Staged .bin file must be cleaned up after 202 upload")
        let cached = try await store.loadCachedSnapshot()
        XCTAssertTrue(cached.pendingUploads.isEmpty)
        XCTAssertEqual(cached.inbox.count, 1)
    }

    func testConcurrentSyncNowDefersAndRunsFollowUpPass() async throws {
        let store = SQLiteStore(inMemory: true)
        let trip = Self.makeTrip(id: "t1", name: "Initial", reservations: [Self.makeReservation(id: "r1", title: "F1")])
        try await store.seedSnapshot(Self.makeSnapshot(trips: [trip]))

        let gateEntered = LockBox<CheckedContinuation<Void, Never>?>(nil)
        let gateRelease = LockBox<CheckedContinuation<Void, Never>?>(nil)
        let syncPullCount = LockBox<Int>(0)
        let renameCount = LockBox<Int>(0)

        let transport = StubHTTPTransport { [encoder] req in
            let path = req.url?.path ?? ""
            if req.httpMethod == "GET" && path == "/api/v1/sync" {
                let n = syncPullCount.withLock { c -> Int in c += 1; return c }
                if n == 1 {
                    // Signal test that pass #1 is currently in-flight, then pause until released
                    gateEntered.withLock { $0?.resume(); $0 = nil }
                    await withCheckedContinuation { cont in
                        gateRelease.withLock { $0 = cont }
                    }
                }
                return HTTPResponseData(statusCode: 304)
            }
            if req.httpMethod == "POST" && path == "/api/v1/trips/t1/rename" {
                renameCount.withLock { $0 += 1 }
                let updated = Self.makeTrip(id: "t1", name: "Mid-Sync Edit", reservations: [Self.makeReservation(id: "r1", title: "F1")])
                return HTTPResponseData(statusCode: 200, body: try encoder.encode(updated))
            }
            return HTTPResponseData(statusCode: 304)
        }

        let tokenStore = InMemoryTokenStore(initialTokens: [serverURL: "tok"])
        let engine = SyncEngine(store: store, api: TriptychAPIClient(transport: transport), tokenStore: tokenStore, serverURL: serverURL)

        // Start sync pass #1 (which will pause in GET /api/v1/sync)
        let firstSync = Task { await engine.syncNow() }
        await withCheckedContinuation { cont in
            if syncPullCount.withLock({ $0 }) >= 1 {
                cont.resume()
            } else {
                gateEntered.withLock { $0 = cont }
            }
        }

        // Queue a new edit AND call syncNow() concurrently while pass #1 is still in-flight!
        _ = try await store.enqueueRenameTrip(tripId: "t1", name: "Mid-Sync Edit")
        await engine.syncNow()

        // Release pass #1 -> pass #2 must automatically execute and flush the mid-sync rename!
        gateRelease.withLock { $0?.resume(); $0 = nil }
        await firstSync.value

        XCTAssertEqual(renameCount.withLock { $0 }, 1, "Deferred follow-up pass must flush mid-sync mutation")
        XCTAssertGreaterThanOrEqual(syncPullCount.withLock { $0 }, 2, "Follow-up pass must also complete its sync pull")
        let remaining = try await store.allMutations()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testQuarantineAndDiscardClearETagAndReconvergeLocalState() async throws {
        let store = SQLiteStore(inMemory: true)
        let serverTrip = Self.makeTrip(id: "t1", name: "Server Name", reservations: [Self.makeReservation(id: "r1", title: "F1")])
        _ = try await store.applySnapshotAndRebase(
            snapshot: Self.makeSnapshot(trips: [serverTrip]),
            etag: "W/\"etag-v1\"",
            expectedAckedSeq: 0
        )

        // Optimistically rename locally; server rejects with 400 validation error
        let m = try await store.enqueueRenameTrip(tripId: "t1", name: "Bad Local Name")
        let optimisticName = try await store.loadTrip(id: "t1")?.trip.name
        XCTAssertEqual(optimisticName, "Bad Local Name")

        let seenIfNoneMatch = LockBox<[String?]>([])
        let transport = StubHTTPTransport { [encoder] req in
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST" && path == "/api/v1/trips/t1/rename" {
                return HTTPResponseData(statusCode: 400, body: Data(#"{"error":"invalid name"}"#.utf8))
            }
            if req.httpMethod == "GET" && path == "/api/v1/sync" {
                let inm = req.value(forHTTPHeaderField: "If-None-Match")
                seenIfNoneMatch.withLock { $0.append(inm) }
                if inm == "W/\"etag-v1\"" {
                    return HTTPResponseData(statusCode: 304, headers: ["ETag": "W/\"etag-v1\""])
                }
                return HTTPResponseData(statusCode: 200, headers: ["ETag": "W/\"etag-v1\""], body: try encoder.encode(Self.makeSnapshot(trips: [serverTrip])))
            }
            return HTTPResponseData(statusCode: 500)
        }

        let tokenStore = InMemoryTokenStore(initialTokens: [serverURL: "tok"])
        let engine = SyncEngine(store: store, api: TriptychAPIClient(transport: transport), tokenStore: tokenStore, serverURL: serverURL)

        await engine.syncNow()

        // 1. After 400 quarantine, If-None-Match must have been nil (preventing 304) and local trip must revert to "Server Name"
        XCTAssertEqual(seenIfNoneMatch.withLock { $0.first ?? "missing" }, nil, "Clearing last_sync_etag must prevent If-None-Match / 304 after quarantine")
        let reconvergedName = try await store.loadTrip(id: "t1")?.trip.name
        XCTAssertEqual(reconvergedName, "Server Name", "Local state must reconverge to server state after quarantine")

        // 2. Also verify discardMutation clears last_sync_etag before re-syncing
        let etagBeforeDiscard = try await store.loadAppState().lastSyncEtag
        XCTAssertEqual(etagBeforeDiscard, "W/\"etag-v1\"")
        try await store.discardMutation(seq: m.seq)
        let etagAfterDiscard = try await store.loadAppState().lastSyncEtag
        XCTAssertNil(etagAfterDiscard, "discardMutation must clear last_sync_etag")
    }

    @MainActor
    func testCrossAccountSignInFrom401ReauthUnpausesAndWipesCacheQueueAndStagedUploads() async throws {
        let dbStore = SQLiteStore(inMemory: true)
        let stageDir = FileManager.default.temporaryDirectory.appendingPathComponent("triptych-xacct-stage-\(UUID().uuidString)", isDirectory: true)
        let photoDir = FileManager.default.temporaryDirectory.appendingPathComponent("triptych-xacct-photos-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: stageDir)
            try? FileManager.default.removeItem(at: photoDir)
        }

        let stager = ShareUploadStager(baseDirectoryURL: stageDir)
        let imagePipeline = ImagePipeline(diskDirectory: photoDir)

        let userA = UserProfile(id: "user-A", email: "alice@example.com")
        let userB = UserProfile(id: "user-B", email: "bob@example.com")
        let aliceTrip = TripEnvelope(
            trip: Trip(id: "alice-trip", owner: userA.id, name: "Alice Secret Trip", reservations: [Self.makeReservation(id: "r-a", title: "Alice Flight")]),
            role: .owner
        )
        let aliceSnap = SyncSnapshot(user: userA, inboundAddress: "alice@example.com", serverTime: Date(), trips: [aliceTrip])
        try await dbStore.seedSnapshot(aliceSnap, lastViewedTripId: "alice-trip")
        _ = try await dbStore.enqueueRenameTrip(tripId: "alice-trip", name: "Alice Pending Edit")

        // Stage a Share Extension file belonging to Alice before cross-account sign-in
        _ = try stager.stageFile(data: Data("Alice boarding pass".utf8), filename: "alice.pdf", contentType: "application/pdf", notify: false)
        XCTAssertEqual(stager.listStagedManifests().count, 1)

        let replayedAliceMutation = LockBox<Bool>(false)
        let uploadedAliceStaged = LockBox<Bool>(false)
        let bobSyncedWithToken = LockBox<Bool>(false)

        let transport = StubHTTPTransport { [encoder] req in
            let path = req.url?.path ?? ""
            let auth = req.value(forHTTPHeaderField: "Authorization") ?? ""

            if auth == "Bearer alice-expired-token" {
                return HTTPResponseData(statusCode: 401, body: Data(#"{"error":"unauthorized"}"#.utf8))
            }

            if path.contains("alice-trip") {
                replayedAliceMutation.withLock { $0 = true }
            }
            if path == "/api/v1/plans" {
                uploadedAliceStaged.withLock { $0 = true }
            }
            if req.httpMethod == "GET" && path == "/api/v1/sync" && auth == "Bearer bob-token" {
                bobSyncedWithToken.withLock { $0 = true }
                let bobTrip = TripEnvelope(
                    trip: Trip(id: "bob-trip", owner: userB.id, name: "Bob Trip", reservations: [Self.makeReservation(id: "r-b", title: "Bob Train")]),
                    role: .owner
                )
                let bobSnap = SyncSnapshot(user: userB, inboundAddress: "bob@example.com", serverTime: Date(), trips: [bobTrip])
                return HTTPResponseData(statusCode: 200, headers: ["ETag": "W/\"bob\""], body: try encoder.encode(bobSnap))
            }
            return HTTPResponseData(statusCode: 200)
        }

        let tokenStore = InMemoryTokenStore(initialTokens: [serverURL: "alice-expired-token"])
        let urlStore = ServerURLStore(suiteName: "test-cross-account-\(UUID().uuidString)")
        urlStore.setServerURL(serverURL)
        let mockAuth = MockAuthProvider(user: userB, token: "bob-token")

        let appStore = TriptychStore(
            sqliteStore: dbStore,
            apiClient: TriptychAPIClient(transport: transport),
            authProvider: mockAuth,
            tokenStore: tokenStore,
            serverURLStore: urlStore,
            stager: stager,
            imagePipeline: imagePipeline
        )

        // 1. Trigger a 401 on Alice so SyncEngine transitions to pausedForAuth == true (.reauthRequired)
        await appStore.syncEngine.syncNow()

        // 2. Sign in as Bob on the same server origin from paused/reauth state
        try await appStore.signInWithPasskey(anchor: nil)

        XCTAssertTrue(bobSyncedWithToken.withLock { $0 }, "SyncEngine must unpause (resetForNewSession) and sync under Bob's new token")
        XCTAssertFalse(replayedAliceMutation.withLock { $0 }, "Old account's queued mutations must NEVER be replayed under new account")
        XCTAssertFalse(uploadedAliceStaged.withLock { $0 }, "Old account's staged uploads must NEVER be uploaded under new account")
        XCTAssertTrue(stager.listStagedManifests().isEmpty, "Staged Share Extension files must be deleted on cross-account sign-in")
        let remainingFiles = (try? FileManager.default.contentsOfDirectory(atPath: stageDir.path)) ?? []
        XCTAssertTrue(remainingFiles.isEmpty, "All staged files (.json/.bin/.uploadbody) must be deleted on account wipe")

        let remainingMutations = try await dbStore.allMutations()
        XCTAssertTrue(remainingMutations.isEmpty, "Old account's mutation queue must be wiped on cross-account sign-in")
        let cached = try await dbStore.loadCachedSnapshot()
        XCTAssertEqual(cached.trips.map(\.trip.id), ["bob-trip"], "Old account's cached trips must be wiped and replaced by new account's trips")
        XCTAssertEqual(cached.appState.user?.id, userB.id)
    }
}
