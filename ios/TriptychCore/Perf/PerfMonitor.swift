import Foundation
import os
#if canImport(QuartzCore)
import QuartzCore
#endif
#if canImport(MetricKit)
import MetricKit
#endif

/// Thread-safe lock box for lightweight Sendable synchronization without actor hops.
public final class LockBox<Value>: @unchecked Sendable {
    private var lock = os_unfair_lock()
    private var value: Value

    public init(_ value: Value) {
        self.value = value
    }

    public func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return try body(&value)
    }
}

public enum PerfCategory: String, Sendable, Hashable, CaseIterable, Codable {
    case appLaunch = "AppLaunch"
    case sqliteQuery = "SQLiteQuery"
    case sqliteTransaction = "SQLiteTransaction"
    case timelineBuild = "TimelineBuild"
    case imageDecode = "ImageDecode"
    case syncCycle = "SyncCycle"
    case ongoingTripAutoOpen = "OngoingTripAutoOpen"

    public var signpostName: StaticString {
        switch self {
        case .appLaunch: return "AppLaunch"
        case .sqliteQuery: return "SQLiteQuery"
        case .sqliteTransaction: return "SQLiteTransaction"
        case .timelineBuild: return "TimelineBuild"
        case .imageDecode: return "ImageDecode"
        case .syncCycle: return "SyncCycle"
        case .ongoingTripAutoOpen: return "OngoingTripAutoOpen"
        }
    }
}

public enum LaunchMilestone: String, Sendable, Hashable, CaseIterable, Codable {
    case appInit = "appInit"
    case firstFrame = "firstFrame"
    case dbReady = "dbReady"
    case tripsRendered = "tripsRendered"
    case ongoingTripRestoredAndScrolled = "ongoingTripRestoredAndScrolled"
}

public struct PerfSpan: Sendable, Hashable, Identifiable {
    public let id: UUID
    public let category: PerfCategory
    public let durationMs: Double
    public let timestamp: Date
    public let detail: String?

    public init(
        id: UUID = UUID(),
        category: PerfCategory,
        durationMs: Double,
        timestamp: Date = Date(),
        detail: String? = nil
    ) {
        self.id = id
        self.category = category
        self.durationMs = durationMs
        self.timestamp = timestamp
        self.detail = detail
    }
}

public struct PerfCategoryStats: Sendable, Hashable {
    public let category: PerfCategory
    public let count: Int
    public let minMs: Double
    public let p50Ms: Double
    public let p95Ms: Double
    public let maxMs: Double

    public init(category: PerfCategory, count: Int, minMs: Double, p50Ms: Double, p95Ms: Double, maxMs: Double) {
        self.category = category
        self.count = count
        self.minMs = minMs
        self.p50Ms = p50Ms
        self.p95Ms = p95Ms
        self.maxMs = maxMs
    }
}

public struct PerfSnapshot: Sendable, Hashable {
    public let launchMilestonesMs: [LaunchMilestone: Double]
    public let categoryStats: [PerfCategory: PerfCategoryStats]
    public let recentSpans: [PerfSpan]
    public let hitchCount: Int
    public let maxHitchMs: Double
    public let imageCacheHits: Int
    public let imageCacheMisses: Int
    public let metricKitPayloadsReceived: Int

    public var imageCacheHitRate: Double {
        let total = imageCacheHits + imageCacheMisses
        return total > 0 ? Double(imageCacheHits) / Double(total) : 0
    }
}

/// Centralized OSSignposter + ContinuousClock rolling ring buffer + hitch detector + MetricKit subscriber.
public final class PerfMonitor: NSObject, Sendable {
    public static let shared = PerfMonitor()

    private let signposter = OSSignposter(subsystem: TriptychConstants.subsystem, category: "Performance")
    private let clock = ContinuousClock()
    private let maxSamplesPerCategory = 256
    private let maxRecentSpans = 60

    private struct State {
        var launchOrigin: ContinuousClock.Instant?
        var launchMilestonesMs: [LaunchMilestone: Double] = [:]
        var samples: [PerfCategory: [Double]] = [:]
        var recentSpans: [PerfSpan] = []
        var hitchCount: Int = 0
        var maxHitchMs: Double = 0
        var imageCacheHits: Int = 0
        var imageCacheMisses: Int = 0
        var metricKitPayloadsReceived: Int = 0
    }

    private let state = LockBox(State())
    private let hitchMonitorBox = LockBox<HitchMonitor?>(nil)

    public override init() {
        super.init()
    }

    // MARK: - Launch Milestones

    public func markLaunchStart() {
        let now = clock.now
        state.withLock { s in
            s.launchOrigin = now
            s.launchMilestonesMs = [.appInit: 0]
        }
    }

    public func recordLaunchMilestone(_ milestone: LaunchMilestone) {
        let now = clock.now
        state.withLock { s in
            if s.launchOrigin == nil {
                s.launchOrigin = now
            }
            guard let origin = s.launchOrigin else { return }
            if s.launchMilestonesMs[milestone] == nil {
                let delta = Self.milliseconds(origin.duration(to: now))
                s.launchMilestonesMs[milestone] = delta
            }
        }
    }

    // MARK: - Interval Measurement

    public func measure<T>(
        _ category: PerfCategory,
        detail: String? = nil,
        _ work: () throws -> T
    ) rethrows -> T {
        let spID = signposter.makeSignpostID()
        let interval = signposter.beginInterval(category.signpostName, id: spID)
        let start = clock.now
        defer {
            let ms = Self.milliseconds(start.duration(to: clock.now))
            signposter.endInterval(category.signpostName, interval)
            record(category: category, durationMs: ms, detail: detail)
        }
        return try work()
    }

    public func measureAsync<T>(
        _ category: PerfCategory,
        detail: String? = nil,
        isolation: isolated (any Actor)? = #isolation,
        _ work: () async throws -> T
    ) async rethrows -> T {
        let spID = signposter.makeSignpostID()
        let interval = signposter.beginInterval(category.signpostName, id: spID)
        let start = clock.now
        defer {
            let ms = Self.milliseconds(start.duration(to: clock.now))
            signposter.endInterval(category.signpostName, interval)
            record(category: category, durationMs: ms, detail: detail)
        }
        return try await work()
    }

    public func record(category: PerfCategory, durationMs: Double, detail: String? = nil) {
        state.withLock { s in
            var arr = s.samples[category] ?? []
            if arr.count >= maxSamplesPerCategory {
                arr.removeFirst()
            }
            arr.append(durationMs)
            s.samples[category] = arr

            if s.recentSpans.count >= maxRecentSpans {
                s.recentSpans.removeFirst()
            }
            s.recentSpans.append(PerfSpan(category: category, durationMs: durationMs, detail: detail))
        }
    }

    // MARK: - Image Cache Counters

    public func recordImageCacheHit() {
        state.withLock { $0.imageCacheHits += 1 }
    }

    public func recordImageCacheMiss() {
        state.withLock { $0.imageCacheMisses += 1 }
    }

    // MARK: - Hitch Detector & MetricKit

    @MainActor
    public func startHitchMonitoring() {
        #if canImport(QuartzCore)
        hitchMonitorBox.withLock { box in
            guard box == nil else { return }
            let monitor = HitchMonitor { [weak self] hitchMs in
                self?.recordHitch(hitchMs)
            }
            monitor.start()
            box = monitor
        }
        #endif
    }

    @MainActor
    public func stopHitchMonitoring() {
        #if canImport(QuartzCore)
        hitchMonitorBox.withLock { box in
            box?.stop()
            box = nil
        }
        #endif
    }

    public func recordHitch(_ durationMs: Double) {
        state.withLock { s in
            s.hitchCount += 1
            if durationMs > s.maxHitchMs {
                s.maxHitchMs = durationMs
            }
        }
    }

    public func startMetricKit() {
        #if canImport(MetricKit)
        MXMetricManager.shared.add(self)
        #endif
    }

    // MARK: - Snapshot & Reset

    public func snapshot() -> PerfSnapshot {
        state.withLock { s in
            var stats: [PerfCategory: PerfCategoryStats] = [:]
            for (cat, values) in s.samples where !values.isEmpty {
                let sorted = values.sorted()
                let count = sorted.count
                let p50 = sorted[Int(Double(count - 1) * 0.50)]
                let p95 = sorted[Int(Double(count - 1) * 0.95)]
                stats[cat] = PerfCategoryStats(
                    category: cat,
                    count: count,
                    minMs: sorted.first ?? 0,
                    p50Ms: p50,
                    p95Ms: p95,
                    maxMs: sorted.last ?? 0
                )
            }
            return PerfSnapshot(
                launchMilestonesMs: s.launchMilestonesMs,
                categoryStats: stats,
                recentSpans: s.recentSpans.reversed(),
                hitchCount: s.hitchCount,
                maxHitchMs: s.maxHitchMs,
                imageCacheHits: s.imageCacheHits,
                imageCacheMisses: s.imageCacheMisses,
                metricKitPayloadsReceived: s.metricKitPayloadsReceived
            )
        }
    }

    public func reset() {
        state.withLock { s in
            s = State()
        }
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let comps = duration.components
        return Double(comps.seconds) * 1000.0 + Double(comps.attoseconds) / 1e15
    }
}

#if canImport(MetricKit)
extension PerfMonitor: MXMetricManagerSubscriber {
    public func didReceive(_ payloads: [MXMetricPayload]) {
        state.withLock { $0.metricKitPayloadsReceived += payloads.count }
    }

    public func didReceive(_ payloads: [MXDiagnosticPayload]) {
        state.withLock { $0.metricKitPayloadsReceived += payloads.count }
    }
}
#endif

#if canImport(QuartzCore)
private final class HitchMonitor: NSObject, @unchecked Sendable {
    private var displayLink: CADisplayLink?
    private var lastTimestamp: CFTimeInterval?
    private let onHitch: (Double) -> Void

    init(onHitch: @escaping (Double) -> Void) {
        self.onHitch = onHitch
        super.init()
    }

    @MainActor
    func start() {
        let link = CADisplayLink(target: self, selector: #selector(step(_:)))
        link.add(to: .main, forMode: .common)
        self.displayLink = link
    }

    @MainActor
    func stop() {
        displayLink?.invalidate()
        displayLink = nil
        lastTimestamp = nil
    }

    @objc private func step(_ link: CADisplayLink) {
        defer { lastTimestamp = link.timestamp }
        guard let last = lastTimestamp else { return }
        let expected = link.targetTimestamp > link.timestamp ? (link.targetTimestamp - link.timestamp) : (1.0 / 60.0)
        let actual = link.timestamp - last
        let overrun = actual - max(expected, 1.0 / 120.0)
        // Count frame stalls > 33ms (2 dropped 60fps frames) as a main-thread hitch.
        if overrun > 0.033 {
            onHitch(overrun * 1000.0)
        }
    }
}
#endif
