import SwiftUI
import TriptychCore

/// Sheet showing offline sync status, pending mutation/upload counts, and the "Couldn't sync" tray
/// with Retry and Discard actions so user edits are never silently dropped.
public struct SyncIssuesSheet: View {
    @Bindable public var model: AppModel
    @Environment(\.dismiss) private var dismiss

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        let status = model.store.syncStatus
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Summary card
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label(
                                status.isOnline ? (status.isSyncing ? "Syncing…" : "Online") : "Offline",
                                systemImage: status.isOnline ? "wifi" : "wifi.slash"
                            )
                            .font(TriptychTheme.Typography.sectionTitle)
                            .foregroundStyle(TriptychTheme.ink)
                            Spacer()
                            Button {
                                Task { await model.store.syncNow() }
                            } label: {
                                Label("Sync now", systemImage: "arrow.clockwise")
                            }
                            .buttonStyle(TriptychSecondaryButtonStyle())
                            .disabled(!status.isOnline || status.isSyncing)
                            .accessibilityIdentifier("syncIssues.syncNowButton")
                        }

                        HStack(spacing: 16) {
                            metricPill(title: "Pending edits", value: "\(status.pendingMutationCount)")
                            metricPill(title: "Pending uploads", value: "\(status.pendingUploadCount)")
                            metricPill(title: "Failed", value: "\(status.totalFailedCount)", isDanger: status.totalFailedCount > 0)
                        }

                        if let lastSync = status.lastSyncAt {
                            Text("Last synced \(TriptychFormatters.alertTimestamp(lastSync, timeZone: model.store.dateProvider.timeZone))")
                                .font(TriptychTheme.Typography.small)
                                .foregroundStyle(TriptychTheme.muted)
                        }

                        if let lastError = status.lastError {
                            Text(lastError)
                                .font(TriptychTheme.Typography.small)
                                .foregroundStyle(TriptychTheme.dangerText)
                        }
                    }
                    .triptychCard()

                    // Failed mutations tray
                    if !status.failedMutations.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Couldn't sync changes")
                                .font(TriptychTheme.Typography.sectionTitle)
                                .foregroundStyle(TriptychTheme.ink)

                            ForEach(status.failedMutations) { mutation in
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack {
                                        Text(mutationTitle(mutation.kind))
                                            .font(TriptychTheme.Typography.bodyBold)
                                            .foregroundStyle(TriptychTheme.ink)
                                        Spacer()
                                        Text("#\(mutation.seq)")
                                            .font(TriptychTheme.Typography.mono)
                                            .foregroundStyle(TriptychTheme.muted)
                                    }

                                    if let err = mutation.lastError, !err.isEmpty {
                                        Text(err)
                                            .font(TriptychTheme.Typography.small)
                                            .foregroundStyle(TriptychTheme.dangerText)
                                    }

                                    HStack(spacing: 10) {
                                        Button("Retry") {
                                            Task { await model.store.retryFailedMutation(seq: mutation.seq) }
                                        }
                                        .buttonStyle(TriptychPrimaryButtonStyle())
                                        .accessibilityIdentifier("syncIssues.retryMutation.\(mutation.seq)")

                                        Button("Discard") {
                                            Task { await model.store.discardFailedMutation(seq: mutation.seq) }
                                        }
                                        .buttonStyle(TriptychSecondaryButtonStyle())
                                        .accessibilityIdentifier("syncIssues.discardMutation.\(mutation.seq)")
                                    }
                                }
                                .triptychCard(accentBorder: TriptychTheme.danger)
                            }
                        }
                    }

                    // Failed uploads tray
                    if !status.failedUploads.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Couldn't upload plans")
                                .font(TriptychTheme.Typography.sectionTitle)
                                .foregroundStyle(TriptychTheme.ink)

                            ForEach(status.failedUploads) { upload in
                                VStack(alignment: .leading, spacing: 8) {
                                    Text(upload.filename ?? "Pasted booking")
                                        .font(TriptychTheme.Typography.bodyBold)
                                        .foregroundStyle(TriptychTheme.ink)

                                    if let err = upload.lastError, !err.isEmpty {
                                        Text(err)
                                            .font(TriptychTheme.Typography.small)
                                            .foregroundStyle(TriptychTheme.dangerText)
                                    }

                                    HStack(spacing: 10) {
                                        Button("Retry") {
                                            Task { await model.store.retryFailedUpload(uploadId: upload.uploadId) }
                                        }
                                        .buttonStyle(TriptychPrimaryButtonStyle())

                                        Button("Discard") {
                                            Task { await model.store.discardFailedUpload(uploadId: upload.uploadId) }
                                        }
                                        .buttonStyle(TriptychSecondaryButtonStyle())
                                    }
                                }
                                .triptychCard(accentBorder: TriptychTheme.danger)
                            }
                        }
                    }

                    if status.totalFailedCount == 0 && status.totalPendingCount == 0 {
                        Text("Everything is synced and up to date.")
                            .font(TriptychTheme.Typography.body)
                            .foregroundStyle(TriptychTheme.muted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .triptychCard()
                    }
                }
                .padding(16)
            }
            .background(TriptychTheme.bg)
            .navigationTitle("Sync Status")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("syncIssues.doneButton")
                }
            }
        }
    }

    private func metricPill(title: String, value: String, isDanger: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.system(size: 18, weight: .bold).monospacedDigit())
                .foregroundStyle(isDanger ? TriptychTheme.dangerText : TriptychTheme.ink)
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(TriptychTheme.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(TriptychTheme.bg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func mutationTitle(_ kind: MutationKind) -> String {
        switch kind {
        case .addReservation: "Add reservation"
        case .patchReservation: "Edit reservation"
        case .deleteReservation: "Remove reservation"
        case .renameTrip: "Rename trip"
        case .mergeTrips: "Merge trips"
        case .deleteTrip: "Delete trip"
        case .acceptInvite: "Accept invite"
        case .declineInvite: "Decline invite"
        case .leaveTrip: "Leave trip"
        case .setFeedShown: "Calendar feed setting"
        case .dismissNotifications: "Dismiss alerts"
        case .reclassifyInbox: "Mark as booking"
        }
    }
}
