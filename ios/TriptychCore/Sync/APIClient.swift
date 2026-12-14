import Foundation

public struct HTTPResponseData: Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: Data

    public init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }

    public func header(_ name: String) -> String? {
        let lower = name.lowercased()
        for (k, v) in headers where k.lowercased() == lower {
            return v
        }
        return nil
    }
}

public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> HTTPResponseData
}

/// Default HTTP transport configured with `urlCache = nil` and `.reloadIgnoringLocalCacheData`
/// so `URLCache` never intercepts `304 Not Modified` responses behind `SyncEngine`.
public final class URLSessionHTTPTransport: HTTPTransport, Sendable {
    public let session: URLSession

    public init(configuration: URLSessionConfiguration? = nil) {
        let cfg = configuration ?? URLSessionConfiguration.default
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 60
        self.session = URLSession(configuration: cfg)
    }

    public func send(_ request: URLRequest) async throws -> HTTPResponseData {
        var req = request
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw APIError.network("Non-HTTP response")
        }
        var headers: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            headers[String(describing: k)] = String(describing: v)
        }
        return HTTPResponseData(statusCode: http.statusCode, headers: headers, body: data)
    }
}

public enum APIError: Error, LocalizedError, Sendable {
    case http(statusCode: Int, errorCode: String?, message: String, retryAfterSeconds: TimeInterval?)
    case network(String)
    case decoding(String)
    case missingAuth

    public var errorDescription: String? {
        switch self {
        case .http(_, _, let message, _): return message
        case .network(let message): return message
        case .decoding(let message): return "Failed to parse server response: \(message)"
        case .missingAuth: return "Not signed in."
        }
    }

    public var isWaitlisted: Bool {
        if case .http(let status, let code, let msg, _) = self, status == 403 {
            return code == "waitlisted" || msg.lowercased().contains("waitlist")
        }
        return false
    }
}

public enum SyncFetchResult: Sendable {
    case notModified(etag: String?)
    case snapshot(SyncSnapshot, etag: String?)
}

public struct DeleteReservationResult: Sendable, Codable {
    public let tripStillExists: Bool
    public let trip: TripEnvelope?
}

public final class TriptychAPIClient: Sendable {
    public let transport: HTTPTransport
    private let decoder: JSONDecoder
    private let encoder: JSONEncoder

    public init(transport: HTTPTransport = URLSessionHTTPTransport()) {
        self.transport = transport
        self.decoder = TriptychJSON.makeDecoder()
        self.encoder = TriptychJSON.makeEncoder()
    }

    // MARK: - Sync

    public func fetchSync(serverURL: URL, token: String, ifNoneMatch: String?) async throws -> SyncFetchResult {
        var req = makeRequest(serverURL: serverURL, path: "api/v1/sync", method: "GET", token: token)
        if let ifNoneMatch, !ifNoneMatch.isEmpty {
            req.setValue(ifNoneMatch, forHTTPHeaderField: "If-None-Match")
        }
        let resp = try await perform(req)
        if resp.statusCode == 304 {
            return .notModified(etag: resp.header("ETag") ?? ifNoneMatch)
        }
        try checkStatus(resp)
        let snapshot = try decode(SyncSnapshot.self, from: resp.body)
        return .snapshot(snapshot, etag: resp.header("ETag"))
    }

    // MARK: - Trip & Reservation Writes (Idempotency-Key protected)

    public func addReservation(
        serverURL: URL,
        token: String,
        tripId: String,
        payload: AddReservationMutationPayload,
        idempotencyKey: String
    ) async throws -> TripEnvelope {
        struct Body: Encodable {
            let reservationId: String
            let ingestId: String?
            let kind: ReservationKind
            let title: String
            let provider: String?
            let confirmationCode: String?
            let startLocal: LocalDateTime
            let startTz: String?
            let endLocal: LocalDateTime?
            let endTz: String?
            let startLocation: String?
            let endLocation: String?
            let address: String?
            let city: String?
            let serviceNumber: String?
            let seat: String?
            let travelers: [String]
            let notes: String?
        }
        let f = payload.fields
        let body = Body(
            reservationId: payload.reservationId,
            ingestId: payload.ingestId,
            kind: f.kind,
            title: f.title,
            provider: f.provider,
            confirmationCode: f.confirmationCode,
            startLocal: f.startLocal,
            startTz: f.startTz,
            endLocal: f.endLocal,
            endTz: f.endTz,
            startLocation: f.startLocation,
            endLocation: f.endLocation,
            address: f.address,
            city: f.city,
            serviceNumber: f.serviceNumber,
            seat: f.seat,
            travelers: f.travelers,
            notes: f.notes
        )
        var req = makeRequest(serverURL: serverURL, path: "api/v1/trips/\(tripId)/reservations", method: "POST", token: token, idempotencyKey: idempotencyKey)
        req.httpBody = try encoder.encode(body)
        let resp = try await perform(req)
        try checkStatus(resp)
        return try decode(TripEnvelope.self, from: resp.body)
    }

    public func patchReservation(
        serverURL: URL,
        token: String,
        tripId: String,
        reservationId: String,
        patch: ReservationPatch,
        idempotencyKey: String
    ) async throws -> TripEnvelope {
        var req = makeRequest(
            serverURL: serverURL,
            path: "api/v1/trips/\(tripId)/reservations/\(reservationId)",
            method: "PATCH",
            token: token,
            idempotencyKey: idempotencyKey
        )
        req.httpBody = try encoder.encode(patch)
        let resp = try await perform(req)
        try checkStatus(resp)
        return try decode(TripEnvelope.self, from: resp.body)
    }

    public func deleteReservation(
        serverURL: URL,
        token: String,
        tripId: String,
        reservationId: String,
        idempotencyKey: String
    ) async throws -> DeleteReservationResult {
        let req = makeRequest(
            serverURL: serverURL,
            path: "api/v1/trips/\(tripId)/reservations/\(reservationId)",
            method: "DELETE",
            token: token,
            idempotencyKey: idempotencyKey
        )
        let resp = try await perform(req)
        try checkStatus(resp)
        return try decode(DeleteReservationResult.self, from: resp.body)
    }

    public func renameTrip(
        serverURL: URL,
        token: String,
        tripId: String,
        name: String,
        idempotencyKey: String
    ) async throws -> TripEnvelope {
        var req = makeRequest(serverURL: serverURL, path: "api/v1/trips/\(tripId)/rename", method: "POST", token: token, idempotencyKey: idempotencyKey)
        req.httpBody = try encoder.encode(["name": name])
        let resp = try await perform(req)
        try checkStatus(resp)
        return try decode(TripEnvelope.self, from: resp.body)
    }

    public func mergeTrips(
        serverURL: URL,
        token: String,
        tripId: String,
        into: String,
        idempotencyKey: String
    ) async throws -> TripEnvelope {
        var req = makeRequest(serverURL: serverURL, path: "api/v1/trips/\(tripId)/merge", method: "POST", token: token, idempotencyKey: idempotencyKey)
        req.httpBody = try encoder.encode(["into": into])
        let resp = try await perform(req)
        try checkStatus(resp)
        return try decode(TripEnvelope.self, from: resp.body)
    }

    public func deleteTrip(
        serverURL: URL,
        token: String,
        tripId: String,
        idempotencyKey: String
    ) async throws {
        let req = makeRequest(serverURL: serverURL, path: "api/v1/trips/\(tripId)", method: "DELETE", token: token, idempotencyKey: idempotencyKey)
        let resp = try await perform(req)
        try checkStatus(resp)
    }

    // MARK: - Invites, Feed, Notifications, Inbox

    public func acceptInvite(serverURL: URL, token: String, tripId: String) async throws -> TripEnvelope {
        let req = makeRequest(serverURL: serverURL, path: "api/v1/trips/\(tripId)/accept", method: "POST", token: token)
        let resp = try await perform(req)
        try checkStatus(resp)
        return try decode(TripEnvelope.self, from: resp.body)
    }

    public func declineInvite(serverURL: URL, token: String, tripId: String) async throws {
        let req = makeRequest(serverURL: serverURL, path: "api/v1/trips/\(tripId)/decline", method: "POST", token: token)
        let resp = try await perform(req)
        try checkStatus(resp)
    }

    public func leaveTrip(serverURL: URL, token: String, tripId: String) async throws {
        let req = makeRequest(serverURL: serverURL, path: "api/v1/trips/\(tripId)/leave", method: "POST", token: token)
        let resp = try await perform(req)
        try checkStatus(resp)
    }

    public func setFeedShown(serverURL: URL, token: String, tripId: String, shown: Bool) async throws {
        var req = makeRequest(serverURL: serverURL, path: "api/v1/trips/\(tripId)/feed", method: "PUT", token: token)
        req.httpBody = try encoder.encode(["shown": shown])
        let resp = try await perform(req)
        try checkStatus(resp)
    }

    public func dismissNotifications(serverURL: URL, token: String, upTo: Date?) async throws {
        struct Body: Encodable { let upTo: Date? }
        var req = makeRequest(serverURL: serverURL, path: "api/v1/notifications/dismiss", method: "POST", token: token)
        req.httpBody = try encoder.encode(Body(upTo: upTo))
        let resp = try await perform(req)
        try checkStatus(resp)
    }

    public func reclassifyInbox(serverURL: URL, token: String, ingestId: String) async throws {
        let req = makeRequest(serverURL: serverURL, path: "api/v1/inbox/\(ingestId)/booking", method: "POST", token: token)
        let resp = try await perform(req)
        try checkStatus(resp)
    }

    // MARK: - Plans Upload (JSON text or Multipart file)

    public func uploadPlanText(serverURL: URL, token: String, text: String, uploadId: String) async throws -> [InboxItem] {
        struct Body: Encodable {
            let text: String
            let uploadId: String
        }
        var req = makeRequest(serverURL: serverURL, path: "api/v1/plans", method: "POST", token: token)
        req.httpBody = try encoder.encode(Body(text: text, uploadId: uploadId))
        let resp = try await perform(req)
        try checkStatus(resp)
        return try decode([InboxItem].self, from: resp.body)
    }

    public func uploadPlanFile(
        serverURL: URL,
        token: String,
        data: Data,
        filename: String,
        contentType: String,
        uploadId: String
    ) async throws -> [InboxItem] {
        let boundary = "Boundary-\(uploadId)"
        var req = makeRequest(serverURL: serverURL, path: "api/v1/plans", method: "POST", token: token)
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let filenameParams = MultipartHeaderEncoding.contentDispositionFilenameParameters(for: filename)
        let safeContentType = MultipartHeaderEncoding.sanitizedHeaderValue(contentType)
        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"upload_id\"\r\n\r\n".data(using: .utf8)!)
        body.append("\(uploadId)\r\n".data(using: .utf8)!)
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"files\"; \(filenameParams)\r\n".data(using: .utf8)!)
        body.append("Content-Type: \(safeContentType)\r\n\r\n".data(using: .utf8)!)
        body.append(data)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        req.httpBody = body

        let resp = try await perform(req)
        try checkStatus(resp)
        return try decode([InboxItem].self, from: resp.body)
    }

    // MARK: - Assistant, Sharing & Account (Online-Only)

    public func askTrip(serverURL: URL, token: String, tripId: String, question: String) async throws -> String {
        struct AnswerResp: Decodable { let answer: String }
        var req = makeRequest(serverURL: serverURL, path: "api/v1/trips/\(tripId)/ask", method: "POST", token: token)
        req.httpBody = try encoder.encode(["question": question])
        let resp = try await perform(req)
        try checkStatus(resp)
        return try decode(AnswerResp.self, from: resp.body).answer
    }

    public func inviteMember(serverURL: URL, token: String, tripId: String, email: String, role: TripRole) async throws -> [TripMember] {
        var req = makeRequest(serverURL: serverURL, path: "api/v1/trips/\(tripId)/members", method: "POST", token: token)
        req.httpBody = try encoder.encode(["email": email, "role": role == .edit ? "edit" : "view"])
        let resp = try await perform(req)
        try checkStatus(resp)
        return try decode([TripMember].self, from: resp.body)
    }

    public func removeMember(serverURL: URL, token: String, tripId: String, email: String) async throws -> [TripMember] {
        var req = makeRequest(serverURL: serverURL, path: "api/v1/trips/\(tripId)/members/remove", method: "POST", token: token)
        req.httpBody = try encoder.encode(["email": email])
        let resp = try await perform(req)
        try checkStatus(resp)
        return try decode([TripMember].self, from: resp.body)
    }

    public func createShareLink(serverURL: URL, token: String, tripId: String, label: String, expire: Bool) async throws -> [ShareLink] {
        struct Body: Encodable { let label: String; let expire: Bool }
        var req = makeRequest(serverURL: serverURL, path: "api/v1/trips/\(tripId)/links", method: "POST", token: token)
        req.httpBody = try encoder.encode(Body(label: label, expire: expire))
        let resp = try await perform(req)
        try checkStatus(resp)
        return try decode([ShareLink].self, from: resp.body)
    }

    public func revokeShareLink(serverURL: URL, token: String, tripId: String, linkId: String) async throws -> [ShareLink] {
        let req = makeRequest(serverURL: serverURL, path: "api/v1/trips/\(tripId)/links/\(linkId)", method: "DELETE", token: token)
        let resp = try await perform(req)
        try checkStatus(resp)
        return try decode([ShareLink].self, from: resp.body)
    }

    public func fetchAccount(serverURL: URL, token: String) async throws -> AccountInfo {
        let req = makeRequest(serverURL: serverURL, path: "api/v1/account", method: "GET", token: token)
        let resp = try await perform(req)
        try checkStatus(resp)
        return try decode(AccountInfo.self, from: resp.body)
    }

    public func deletePasskey(serverURL: URL, token: String, passkeyId: String) async throws {
        let escaped = passkeyId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? passkeyId
        let req = makeRequest(serverURL: serverURL, path: "api/v1/account/passkeys/\(escaped)", method: "DELETE", token: token)
        let resp = try await perform(req)
        try checkStatus(resp)
    }

    public func addSender(serverURL: URL, token: String, email: String) async throws -> SenderVerificationResponse {
        var req = makeRequest(serverURL: serverURL, path: "api/v1/account/senders", method: "POST", token: token)
        req.httpBody = try encoder.encode(["email": email])
        let resp = try await perform(req)
        try checkStatus(resp)
        return try decode(SenderVerificationResponse.self, from: resp.body)
    }

    public func removeSender(serverURL: URL, token: String, email: String) async throws {
        var req = makeRequest(serverURL: serverURL, path: "api/v1/account/senders/remove", method: "POST", token: token)
        req.httpBody = try encoder.encode(["email": email])
        let resp = try await perform(req)
        try checkStatus(resp)
    }

    public func setEvalSharing(serverURL: URL, token: String, share: Bool) async throws -> EvalSharingInfo? {
        struct Resp: Decodable { let evalSharing: EvalSharingInfo? }
        var req = makeRequest(serverURL: serverURL, path: "api/v1/account/eval-sharing", method: "PUT", token: token)
        req.httpBody = try encoder.encode(["share": share])
        let resp = try await perform(req)
        try checkStatus(resp)
        return try decode(Resp.self, from: resp.body).evalSharing
    }

    // MARK: - Helpers

    private func makeRequest(
        serverURL: URL,
        path: String,
        method: String,
        token: String,
        idempotencyKey: String? = nil
    ) -> URLRequest {
        let url = serverURL.appendingPathComponent(path)
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if method == "POST" || method == "PATCH" || method == "PUT" {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let idempotencyKey {
            req.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key")
        }
        return req
    }

    private func perform(_ request: URLRequest) async throws -> HTTPResponseData {
        do {
            return try await transport.send(request)
        } catch let apiError as APIError {
            throw apiError
        } catch {
            throw APIError.network(error.localizedDescription)
        }
    }

    private func checkStatus(_ resp: HTTPResponseData) throws {
        guard (200...299).contains(resp.statusCode) else {
            let parsed = Self.parseErrorPayload(resp.body)
            let retryAfter = Self.parseRetryAfter(resp.header("Retry-After"))
            throw APIError.http(
                statusCode: resp.statusCode,
                errorCode: parsed.code,
                message: parsed.message ?? HTTPURLResponse.localizedString(forStatusCode: resp.statusCode),
                retryAfterSeconds: retryAfter
            )
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw APIError.decoding(error.localizedDescription)
        }
    }

    private static func parseErrorPayload(_ data: Data) -> (code: String?, message: String?) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (nil, text?.isEmpty == false ? text : nil)
        }
        let code = obj["error"] as? String
        let message = (obj["detail"] as? String) ?? (obj["message"] as? String) ?? code
        return (code, message)
    }

    private static func parseRetryAfter(_ header: String?) -> TimeInterval? {
        guard let header = header?.trimmingCharacters(in: .whitespacesAndNewlines), !header.isEmpty else {
            return nil
        }
        if let seconds = Double(header), seconds >= 0 {
            return seconds
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = formatter.date(from: header) {
            return max(0, date.timeIntervalSinceNow)
        }
        return nil
    }
}
