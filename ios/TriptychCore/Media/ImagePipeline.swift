import CoreGraphics
import Foundation
import ImageIO

public enum PhotoSizeVariant: String, Sendable, Hashable {
    case thumb
    case card
    case full
}

/// Two-tier photo cache (App Group `Caches/Photos/` + bounded `NSCache<NSString, CGImage>`)
/// with off-main-thread `CGImageSourceCreateThumbnailAtIndex` downsampling.
public actor ImagePipeline {
    public static let shared = ImagePipeline()

    #if DEBUG
    private static let stubbedImages = LockBox<[String: CGImage]>([:])

    private nonisolated static func stubKey(tripId: String, version: String, size: PhotoSizeVariant) -> String {
        "\(tripId)_\(version)_\(size.rawValue)"
    }

    /// Registers a deterministic `CGImage` stub returned synchronously by `TripPhotoView` and
    /// `ImagePipeline.image(...)` during DEBUG snapshot tests, short-circuiting disk and network I/O.
    public nonisolated static func setStubImage(
        _ image: CGImage,
        tripId: String,
        version: String,
        size: PhotoSizeVariant
    ) {
        let key = stubKey(tripId: tripId, version: version, size: size)
        stubbedImages.withLock { $0[key] = image }
    }

    public nonisolated static func clearStubImages() {
        stubbedImages.withLock { $0.removeAll() }
    }

    public nonisolated static func stubbedImage(
        tripId: String,
        version: String,
        size: PhotoSizeVariant
    ) -> CGImage? {
        let key = stubKey(tripId: tripId, version: version, size: size)
        return stubbedImages.withLock { $0[key] }
    }
    #endif

    private let diskDirectory: URL
    private let memoryCache: NSCache<NSString, CGImage>
    private let session: URLSession
    private let perfMonitor: PerfMonitor
    private var inFlight: [String: Task<CGImage?, Never>] = [:]

    public init(
        diskDirectory: URL? = nil,
        memoryCostLimitBytes: Int = 64 * 1024 * 1024,
        session: URLSession? = nil,
        perfMonitor: PerfMonitor = .shared
    ) {
        if let diskDirectory {
            self.diskDirectory = diskDirectory
        } else if let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: TriptychConstants.appGroupID) {
            self.diskDirectory = groupURL.appendingPathComponent("Caches/Photos", isDirectory: true)
        } else {
            self.diskDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Photos", isDirectory: true)
        }

        let cache = NSCache<NSString, CGImage>()
        cache.totalCostLimit = memoryCostLimitBytes
        cache.countLimit = 120
        self.memoryCache = cache

        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.default
            cfg.urlCache = nil
            cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: cfg)
        }
        self.perfMonitor = perfMonitor
    }

    public func image(
        tripId: String,
        version: String,
        size: PhotoSizeVariant,
        maxPixelSize: Int,
        serverURL: URL?,
        bearerToken: String?
    ) async -> CGImage? {
        #if DEBUG
        if let stubbed = Self.stubbedImage(tripId: tripId, version: version, size: size) {
            return stubbed
        }
        dispatchPrecondition(condition: .notOnQueue(.main))
        #endif
        let key = cacheKey(tripId: tripId, version: version, size: size, maxPixelSize: maxPixelSize)
        if let mem = memoryCache.object(forKey: key as NSString) {
            perfMonitor.recordImageCacheHit()
            return mem
        }

        if let existing = inFlight[key] {
            return await existing.value
        }

        let diskURL = self.diskFileURL(tripId: tripId, version: version, size: size)
        let diskDirectory = self.diskDirectory
        let session = self.session
        let perfMonitor = self.perfMonitor

        let task = Task.detached(priority: .userInitiated) { [weak self] () -> CGImage? in
            let decoded = await Self.loadAndDecodeOffActor(
                tripId: tripId,
                version: version,
                size: size,
                maxPixelSize: maxPixelSize,
                diskURL: diskURL,
                diskDirectory: diskDirectory,
                serverURL: serverURL,
                bearerToken: bearerToken,
                session: session,
                perfMonitor: perfMonitor
            )
            if let self {
                await self.finishInFlight(key: key, image: decoded)
            }
            return decoded
        }

        inFlight[key] = task
        return await task.value
    }

    /// Stores raw image bytes directly in the disk cache (e.g. for seeded fixtures or tests) and decodes off main thread.
    @discardableResult
    public func storeRawImageData(
        _ data: Data,
        tripId: String,
        version: String,
        size: PhotoSizeVariant,
        maxPixelSize: Int? = nil
    ) -> CGImage? {
        #if DEBUG
        dispatchPrecondition(condition: .notOnQueue(.main))
        #endif
        let diskURL = diskFileURL(tripId: tripId, version: version, size: size)
        writeToDisk(data, at: diskURL)
        if let maxPixelSize,
           let decoded = Self.downsample(data: data, maxPixelSize: maxPixelSize, perfMonitor: perfMonitor) {
            let key = cacheKey(tripId: tripId, version: version, size: size, maxPixelSize: maxPixelSize)
            storeInMemory(decoded, key: key)
            return decoded
        }
        return nil
    }

    /// Prefetches thumbnails for upcoming trips in the background after sync.
    public func prefetchThumbnails(
        for trips: [TripEnvelope],
        serverURL: URL,
        bearerToken: String,
        maxPixelSize: Int = 360
    ) {
        let targets = trips.compactMap { env -> (String, String)? in
            guard let photo = env.trip.photo ?? env.summary.photo else { return nil }
            return (env.trip.id, photo.version)
        }.prefix(12)

        for (tripId, version) in targets {
            Task.detached(priority: .utility) { [self] in
                _ = await self.image(
                    tripId: tripId,
                    version: version,
                    size: .thumb,
                    maxPixelSize: maxPixelSize,
                    serverURL: serverURL,
                    bearerToken: bearerToken
                )
            }
        }
    }

    /// Off-main-thread decoding and downsampling via `CGImageSourceCreateThumbnailAtIndex`.
    public nonisolated static func downsample(
        data: Data,
        maxPixelSize: Int,
        perfMonitor: PerfMonitor = .shared
    ) -> CGImage? {
        #if DEBUG
        dispatchPrecondition(condition: .notOnQueue(.main))
        #endif
        return perfMonitor.measure(.imageDecode, detail: "\(maxPixelSize)px") {
            let sourceOptions: [CFString: Any] = [
                kCGImageSourceShouldCache: false,
            ]
            guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
                return nil
            }
            let downsampleOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize),
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, downsampleOptions as CFDictionary)
        }
    }

    public func clearMemoryCache() {
        memoryCache.removeAllObjects()
    }

    public func clearAllCaches() {
        memoryCache.removeAllObjects()
        try? FileManager.default.removeItem(at: diskDirectory)
    }

    // MARK: - Private

    private func finishInFlight(key: String, image: CGImage?) {
        if let image {
            storeInMemory(image, key: key)
        }
        inFlight.removeValue(forKey: key)
    }

    private func cacheKey(tripId: String, version: String, size: PhotoSizeVariant, maxPixelSize: Int) -> String {
        "\(tripId)_\(version)_\(size.rawValue)_\(maxPixelSize)"
    }

    private func diskFileURL(tripId: String, version: String, size: PhotoSizeVariant) -> URL {
        let safeTrip = tripId.replacingOccurrences(of: "/", with: "_")
        let safeVersion = version.replacingOccurrences(of: "/", with: "_")
        return diskDirectory.appendingPathComponent("\(safeTrip)_\(safeVersion)_\(size.rawValue)")
    }

    private func storeInMemory(_ image: CGImage, key: String) {
        let cost = image.bytesPerRow * image.height
        memoryCache.setObject(image, forKey: key as NSString, cost: max(1, cost))
    }

    private func writeToDisk(_ data: Data, at url: URL) {
        Self.writeToDiskStatic(data, at: url, directory: diskDirectory)
    }

    private nonisolated static func writeToDiskStatic(_ data: Data, at url: URL, directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic])
    }

    private nonisolated static func loadAndDecodeOffActor(
        tripId: String,
        version: String,
        size: PhotoSizeVariant,
        maxPixelSize: Int,
        diskURL: URL,
        diskDirectory: URL,
        serverURL: URL?,
        bearerToken: String?,
        session: URLSession,
        perfMonitor: PerfMonitor
    ) async -> CGImage? {
        if let data = try? Data(contentsOf: diskURL),
           let decoded = downsample(data: data, maxPixelSize: maxPixelSize, perfMonitor: perfMonitor) {
            perfMonitor.recordImageCacheHit()
            return decoded
        }

        perfMonitor.recordImageCacheMiss()
        guard let serverURL, let bearerToken else { return nil }
        guard let data = await downloadOffActor(
            tripId: tripId,
            version: version,
            size: size,
            serverURL: serverURL,
            bearerToken: bearerToken,
            session: session
        ) else {
            return nil
        }
        writeToDiskStatic(data, at: diskURL, directory: diskDirectory)
        return downsample(data: data, maxPixelSize: maxPixelSize, perfMonitor: perfMonitor)
    }

    private nonisolated static func downloadOffActor(
        tripId: String,
        version: String,
        size: PhotoSizeVariant,
        serverURL: URL,
        bearerToken: String,
        session: URLSession
    ) async -> Data? {
        var components = URLComponents(
            url: serverURL.appendingPathComponent("api/v1/trips/\(tripId)/photo"),
            resolvingAgainstBaseURL: false
        )
        var queryItems = [URLQueryItem(name: "v", value: version)]
        if size != .full {
            queryItems.append(URLQueryItem(name: "size", value: size.rawValue))
        }
        components?.queryItems = queryItems
        guard let url = components?.url else { return nil }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")

        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            return data
        } catch {
            return nil
        }
    }
}
