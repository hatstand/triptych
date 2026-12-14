import SwiftUI
import TriptychCore

/// Live in-app performance instrumentation dashboard surfacing cold-launch milestones,
/// SQLite/Timeline/Image/Sync rolling percentiles, cache hit rate, main-thread hitches,
/// MetricKit telemetry count, and sync queue state.
public struct PerformanceDiagnosticsView: View {
    public let store: TriptychStore
    @State private var snapshot: PerfSnapshot

    public init(store: TriptychStore) {
        self.store = store
        self._snapshot = State(initialValue: PerfMonitor.shared.snapshot())
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                launchMilestonesCard
                runtimeHealthCard
                categoryTimingsCard
                syncQueueCard
                recentSpansCard
            }
            .padding(16)
        }
        .background(TriptychTheme.bg)
        .navigationTitle("Performance Diagnostics")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    store.refreshPerfSnapshot()
                    snapshot = PerfMonitor.shared.snapshot()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("Refresh metrics")
                .accessibilityIdentifier("perf.refreshButton")
            }
        }
        .onAppear {
            store.refreshPerfSnapshot()
            snapshot = PerfMonitor.shared.snapshot()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("perf.screen")
    }

    private var launchMilestonesCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Cold Launch Milestones")
                .font(TriptychTheme.Typography.sectionTitle)
                .foregroundStyle(TriptychTheme.ink)

            ForEach(LaunchMilestone.allCases, id: \.self) { milestone in
                HStack {
                    Text(milestoneLabel(milestone))
                        .font(TriptychTheme.Typography.body)
                        .foregroundStyle(TriptychTheme.ink)
                    Spacer()
                    if let ms = snapshot.launchMilestonesMs[milestone] {
                        Text(String(format: "%.2f ms", ms))
                            .font(TriptychTheme.Typography.mono)
                            .foregroundStyle(TriptychTheme.link)
                    } else {
                        Text("—")
                            .font(TriptychTheme.Typography.mono)
                            .foregroundStyle(TriptychTheme.muted)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .triptychCard()
        .accessibilityIdentifier("perf.launchMilestones")
    }

    private var runtimeHealthCard: some View {
        let hitPct = Int((snapshot.imageCacheHitRate * 100).rounded())
        return VStack(alignment: .leading, spacing: 10) {
            Text("Runtime Health & Media Cache")
                .font(TriptychTheme.Typography.sectionTitle)
                .foregroundStyle(TriptychTheme.ink)

            HStack(spacing: 10) {
                statTile(
                    title: "Main Hitches",
                    value: "\(snapshot.hitchCount)",
                    sub: snapshot.hitchCount > 0 ? String(format: "max %.1f ms", snapshot.maxHitchMs) : "0 stalls"
                )
                statTile(
                    title: "Image Cache",
                    value: "\(hitPct)%",
                    sub: "\(snapshot.imageCacheHits) hit / \(snapshot.imageCacheMisses) miss"
                )
                statTile(
                    title: "MetricKit",
                    value: "\(snapshot.metricKitPayloadsReceived)",
                    sub: "payloads"
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .triptychCard()
        .accessibilityIdentifier("perf.runtimeHealth")
    }

    private var categoryTimingsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Subsystem Timings (Off-Main-Thread)")
                .font(TriptychTheme.Typography.sectionTitle)
                .foregroundStyle(TriptychTheme.ink)

            ForEach(PerfCategory.allCases, id: \.self) { cat in
                if let stats = snapshot.categoryStats[cat] {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(cat.rawValue)
                                .font(TriptychTheme.Typography.bodyBold)
                                .foregroundStyle(TriptychTheme.ink)
                            Spacer()
                            Text("n=\(stats.count)")
                                .font(TriptychTheme.Typography.mono)
                                .foregroundStyle(TriptychTheme.muted)
                        }
                        HStack(spacing: 12) {
                            Text(String(format: "p50 %.2f ms", stats.p50Ms))
                            Text(String(format: "p95 %.2f ms", stats.p95Ms))
                            Text(String(format: "max %.2f ms", stats.maxMs))
                        }
                        .font(TriptychTheme.Typography.mono)
                        .foregroundStyle(TriptychTheme.muted)
                    }
                    Divider().overlay(TriptychTheme.line)
                }
            }

            if snapshot.categoryStats.isEmpty {
                Text("No timing spans recorded yet.")
                    .font(TriptychTheme.Typography.small)
                    .foregroundStyle(TriptychTheme.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .triptychCard()
        .accessibilityIdentifier("perf.categoryTimings")
    }

    private var syncQueueCard: some View {
        let sync = store.syncStatus
        return VStack(alignment: .leading, spacing: 8) {
            Text("Sync Queue Inspector")
                .font(TriptychTheme.Typography.sectionTitle)
                .foregroundStyle(TriptychTheme.ink)

            HStack(spacing: 10) {
                statTile(title: "Network", value: sync.isOnline ? "Online" : "Offline", sub: sync.isSyncing ? "syncing" : "idle")
                statTile(title: "Pending", value: "\(sync.totalPendingCount)", sub: "\(sync.pendingMutationCount)m / \(sync.pendingUploadCount)u")
                statTile(title: "Failed", value: "\(sync.totalFailedCount)", sub: "quarantined")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .triptychCard()
        .accessibilityIdentifier("perf.syncQueue")
    }

    private var recentSpansCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Recent Spans")
                .font(TriptychTheme.Typography.sectionTitle)
                .foregroundStyle(TriptychTheme.ink)

            ForEach(snapshot.recentSpans.prefix(15)) { span in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(span.category.rawValue)
                            .font(TriptychTheme.Typography.small.weight(.semibold))
                            .foregroundStyle(TriptychTheme.ink)
                        if let detail = span.detail, !detail.isEmpty {
                            Text(detail)
                                .font(.system(size: 11))
                                .foregroundStyle(TriptychTheme.muted)
                        }
                    }
                    Spacer()
                    Text(String(format: "%.2f ms", span.durationMs))
                        .font(TriptychTheme.Typography.mono)
                        .foregroundStyle(TriptychTheme.muted)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .triptychCard()
    }

    private func statTile(title: String, value: String, sub: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(TriptychTheme.muted)
            Text(value)
                .font(.system(size: 17, weight: .bold).monospacedDigit())
                .foregroundStyle(TriptychTheme.ink)
            Text(sub)
                .font(.system(size: 11))
                .foregroundStyle(TriptychTheme.muted)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(TriptychTheme.bg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func milestoneLabel(_ m: LaunchMilestone) -> String {
        switch m {
        case .appInit: "TriptychApp.init()"
        case .firstFrame: "First frame rendered"
        case .dbReady: "SQLite snapshot ready"
        case .tripsRendered: "Trips rendered"
        case .ongoingTripRestoredAndScrolled: "Ongoing trip restored & scrolled"
        }
    }
}
