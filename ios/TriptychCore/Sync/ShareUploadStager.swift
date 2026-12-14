import Foundation

/// Atomic manifest written per shared item into App Group `PendingUploads/<upload_id>.json`.
/// Used exclusively by `TriptychShareExtension` (and imported by `TriptychApp`) so the Share Extension
/// NEVER opens SQLite (`0xdead10cc` free).
public struct StagedUploadManifest: Sendable, Hashable, Codable {
    public let uploadId: String
    public let source: IngestSource
    public let textBody: String?
    public let fileRelPath: String?
    public let filename: String?
    public let contentType: String
    public let createdAt: Date

    public init(
        uploadId: String = UUID().uuidString.lowercased(),
        source: IngestSource,
        textBody: String? = nil,
        fileRelPath: String? = nil,
        filename: String? = nil,
        contentType: String = "text/plain",
        createdAt: Date = Date()
    ) {
        self.uploadId = uploadId
        self.source = source
        self.textBody = textBody
        self.fileRelPath = fileRelPath
        self.filename = filename
        self.contentType = contentType
        self.createdAt = createdAt
    }
}

public enum ShareStagingError: Error, LocalizedError, Sendable {
    case containerUnavailable
    case payloadTooLarge(Int)
    case emptyPayload

    public var errorDescription: String? {
        switch self {
        case .containerUnavailable:
            return "App Group shared container is unavailable."
        case .payloadTooLarge(let bytes):
            return "Shared file is too large (\(bytes) bytes; max \(TriptychConstants.maxUploadBytes))."
        case .emptyPayload:
            return "Shared item was empty."
        }
    }
}

/// Safe multipart/form-data header escaping (strips CR/LF, escapes quotes/backslashes, adds RFC 5987 `filename*`).
public enum MultipartHeaderEncoding {
    public static func sanitizedHeaderValue(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\0", with: "")
    }

    public static func contentDispositionFilenameParameters(for rawFilename: String) -> String {
        let cleaned = sanitizedHeaderValue(rawFilename)
        let effective = cleaned.isEmpty ? "attachment" : cleaned
        let quoted = effective
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let rfc5987 = encodeRFC5987(effective)
        return "filename=\"\(quoted)\"; filename*=UTF-8''\(rfc5987)"
    }

    private static func encodeRFC5987(_ value: String) -> String {
        var out = ""
        out.reserveCapacity(value.utf8.count)
        for byte in value.utf8 {
            if isAttrChar(byte) {
                out.append(Character(UnicodeScalar(byte)))
            } else {
                out.append(String(format: "%%%02X", byte))
            }
        }
        return out
    }

    private static func isAttrChar(_ b: UInt8) -> Bool {
        switch b {
        case 0x30...0x39, // 0-9
             0x41...0x5A, // A-Z
             0x61...0x7A, // a-z
             0x21, 0x23, 0x24, 0x26, 0x2B, 0x2D, 0x2E, // ! # $ & + - .
             0x5E, 0x5F, 0x60, 0x7C, 0x7E:             // ^ _ ` | ~
            return true
        default:
            return false
        }
    }
}

/// Zero-SQLite staging helper shared by `TriptychShareExtension` and `TriptychApp`.
public final class ShareUploadStager: Sendable {
    public let baseDirectoryURL: URL

    public init(baseDirectoryURL: URL) {
        self.baseDirectoryURL = baseDirectoryURL
    }

    public static func defaultContainerURL() -> URL {
        if let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: TriptychConstants.appGroupID) {
            return groupURL.appendingPathComponent("PendingUploads", isDirectory: true)
        }
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("TriptychPendingUploads", isDirectory: true)
    }

    public static let shared = ShareUploadStager(baseDirectoryURL: defaultContainerURL())

    /// Stages a text/URL share as a single atomic JSON manifest and posts the Darwin notification.
    @discardableResult
    public func stageText(
        _ text: String,
        source: IngestSource = .paste,
        uploadId: String = UUID().uuidString.lowercased(),
        notify: Bool = true
    ) throws -> StagedUploadManifest {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ShareStagingError.emptyPayload }
        let manifest = StagedUploadManifest(
            uploadId: uploadId,
            source: source,
            textBody: trimmed,
            fileRelPath: nil,
            filename: nil,
            contentType: "text/plain",
            createdAt: Date()
        )
        try writeManifestAtomically(manifest)
        if notify {
            Self.postDarwinNotification()
        }
        return manifest
    }

    /// Stages a binary file/photo/PDF/.eml share as `<upload_id>.bin` + atomic `<upload_id>.json`.
    @discardableResult
    public func stageFile(
        data: Data,
        filename: String,
        contentType: String,
        source: IngestSource = .upload,
        uploadId: String = UUID().uuidString.lowercased(),
        notify: Bool = true
    ) throws -> StagedUploadManifest {
        guard !data.isEmpty else { throw ShareStagingError.emptyPayload }
        guard data.count <= TriptychConstants.maxUploadBytes else {
            throw ShareStagingError.payloadTooLarge(data.count)
        }
        try ensureDirectory()
        let binName = "\(uploadId).bin"
        let binURL = baseDirectoryURL.appendingPathComponent(binName)
        try data.write(to: binURL, options: [.atomic])

        let manifest = StagedUploadManifest(
            uploadId: uploadId,
            source: source,
            textBody: nil,
            fileRelPath: binName,
            filename: filename,
            contentType: contentType,
            createdAt: Date()
        )
        try writeManifestAtomically(manifest)
        if notify {
            Self.postDarwinNotification()
        }
        return manifest
    }

    /// Reads all valid `.json` manifests currently staged in `PendingUploads/`.
    public func listStagedManifests() -> [StagedUploadManifest] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: baseDirectoryURL,
            includingPropertiesForKeys: [.creationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        let decoder = TriptychJSON.makeDecoder()
        var manifests: [StagedUploadManifest] = []
        for url in urls where url.pathExtension == "json" {
            if let data = try? Data(contentsOf: url),
               let manifest = try? decoder.decode(StagedUploadManifest.self, from: data) {
                manifests.append(manifest)
            }
        }
        return manifests.sorted { $0.createdAt < $1.createdAt }
    }

    /// Resolves a staged attachment path relative to `PendingUploads/`.
    public func fileURL(forRelPath relPath: String) -> URL {
        baseDirectoryURL.appendingPathComponent(relPath)
    }

    /// Removes only the manifest file (after it has been durably imported into SQLite `pending_uploads`).
    public func removeManifest(uploadId: String) {
        let jsonURL = baseDirectoryURL.appendingPathComponent("\(uploadId).json")
        try? FileManager.default.removeItem(at: jsonURL)
    }

    /// Removes the manifest, staged binary attachment, and any `.uploadbody` file (once uploaded or discarded).
    public func removeAllFiles(uploadId: String, fileRelPath: String? = nil) {
        removeManifest(uploadId: uploadId)
        if let fileRelPath {
            try? FileManager.default.removeItem(at: fileURL(forRelPath: fileRelPath))
        } else {
            let defaultBin = baseDirectoryURL.appendingPathComponent("\(uploadId).bin")
            try? FileManager.default.removeItem(at: defaultBin)
        }
        let uploadBody = baseDirectoryURL.appendingPathComponent("\(uploadId).uploadbody")
        try? FileManager.default.removeItem(at: uploadBody)
    }

    /// Deletes every staged file in `baseDirectoryURL` (used on sign-out, server switch, and cross-account sign-in).
    public func removeAllStaged() {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: baseDirectoryURL,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return
        }
        for url in urls {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Builds a multipart/form-data or JSON body file on disk suitable for a background `URLSession` upload
    /// task from `TriptychShareExtension`.
    public func prepareBackgroundUploadRequest(
        manifest: StagedUploadManifest,
        serverURL: URL,
        bearerToken: String
    ) throws -> (request: URLRequest, bodyFileURL: URL) {
        try ensureDirectory()
        let endpoint = serverURL.appendingPathComponent("api/v1/plans")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")

        let bodyURL = baseDirectoryURL.appendingPathComponent("\(manifest.uploadId).uploadbody")

        if let text = manifest.textBody {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let payload: [String: String] = ["text": text, "upload_id": manifest.uploadId]
            let data = try JSONSerialization.data(withJSONObject: payload, options: [])
            try data.write(to: bodyURL, options: [.atomic])
            return (request, bodyURL)
        }

        let boundary = "Boundary-\(manifest.uploadId)"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"upload_id\"\r\n\r\n".data(using: .utf8)!)
        body.append("\(manifest.uploadId)\r\n".data(using: .utf8)!)

        if let relPath = manifest.fileRelPath {
            let fileData = try Data(contentsOf: fileURL(forRelPath: relPath))
            let fname = manifest.filename ?? "attachment"
            let filenameParams = MultipartHeaderEncoding.contentDispositionFilenameParameters(for: fname)
            let safeContentType = MultipartHeaderEncoding.sanitizedHeaderValue(manifest.contentType)
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"files\"; \(filenameParams)\r\n".data(using: .utf8)!)
            body.append("Content-Type: \(safeContentType)\r\n\r\n".data(using: .utf8)!)
            body.append(fileData)
            body.append("\r\n".data(using: .utf8)!)
        }
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)
        try body.write(to: bodyURL, options: [.atomic])
        return (request, bodyURL)
    }

    // MARK: - Darwin Notifications

    public static func postDarwinNotification() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(
            center,
            CFNotificationName(TriptychConstants.pendingUploadDarwinNotification as CFString),
            nil,
            nil,
            true
        )
    }

    // MARK: - Private

    private func ensureDirectory() throws {
        try FileManager.default.createDirectory(at: baseDirectoryURL, withIntermediateDirectories: true)
    }

    private func writeManifestAtomically(_ manifest: StagedUploadManifest) throws {
        try ensureDirectory()
        let data = try TriptychJSON.makeEncoder().encode(manifest)
        let targetURL = baseDirectoryURL.appendingPathComponent("\(manifest.uploadId).json")
        try data.write(to: targetURL, options: [.atomic])
    }
}

/// Observes `com.davidsansome.triptych.pendingUpload` Darwin notifications from `TriptychShareExtension`.
public final class DarwinPendingUploadObserver: @unchecked Sendable {
    private let callback: @Sendable () -> Void

    public init(onNotify: @escaping @Sendable () -> Void) {
        self.callback = onNotify
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterAddObserver(
            center,
            observer,
            { _, observer, _, _, _ in
                guard let observer else { return }
                let instance = Unmanaged<DarwinPendingUploadObserver>.fromOpaque(observer).takeUnretainedValue()
                instance.callback()
            },
            TriptychConstants.pendingUploadDarwinNotification as CFString,
            nil,
            .deliverImmediately
        )
    }

    deinit {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterRemoveObserver(
            center,
            observer,
            CFNotificationName(TriptychConstants.pendingUploadDarwinNotification as CFString),
            nil
        )
    }
}

/// Re-attaches to `TriptychShareExtension`'s background `URLSession` when the OS wakes `TriptychApp`
/// via `application(_:handleEventsForBackgroundURLSession:completionHandler:)`.
public final class ShareBackgroundUploadReattacher: NSObject, URLSessionTaskDelegate, URLSessionDelegate, @unchecked Sendable {
    private let onUploadSucceeded: @Sendable (String) -> Void
    private let completionHandlers = LockBox<[String: @Sendable () -> Void]>([:])
    private let sessionBox = LockBox<URLSession?>(nil)

    public init(onUploadSucceeded: @escaping @Sendable (String) -> Void) {
        self.onUploadSucceeded = onUploadSucceeded
        super.init()
    }

    public func handleEvents(
        forIdentifier identifier: String,
        completionHandler: @escaping @Sendable () -> Void
    ) {
        guard identifier == TriptychConstants.shareBackgroundSessionIdentifier else {
            completionHandler()
            return
        }
        completionHandlers.withLock { $0[identifier] = completionHandler }
        ensureSession(identifier: identifier)
    }

    private func ensureSession(identifier: String) {
        sessionBox.withLock { existing in
            if existing == nil {
                let config = URLSessionConfiguration.background(withIdentifier: identifier)
                config.sharedContainerIdentifier = TriptychConstants.appGroupID
                existing = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            }
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard error == nil,
              let http = task.response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let uploadId = task.taskDescription, !uploadId.isEmpty else {
            return
        }
        onUploadSucceeded(uploadId)
    }

    public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        guard let identifier = session.configuration.identifier else { return }
        let handler = completionHandlers.withLock { $0.removeValue(forKey: identifier) }
        if let handler {
            DispatchQueue.main.async {
                handler()
            }
        }
    }
}
