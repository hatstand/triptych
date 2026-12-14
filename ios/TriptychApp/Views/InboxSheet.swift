import SwiftUI
import TriptychCore

/// Live Inbox showing queued offline uploads + processed/processing ingest items,
/// `"This is a booking"` reclassification, and direct links into filed trips.
public struct InboxSheet: View {
    @Bindable public var model: AppModel
    @Environment(\.dismiss) private var dismiss

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if model.store.syncStatus.pendingUploadCount > 0 || !model.store.syncStatus.failedUploads.isEmpty {
                        pendingUploadsBanner
                    }

                    if model.store.inbox.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Nothing processed yet.")
                                .font(TriptychTheme.Typography.body)
                                .foregroundStyle(TriptychTheme.muted)
                            Button {
                                dismiss()
                                Task { @MainActor in
                                    try? await Task.sleep(for: .milliseconds(250))
                                    model.activeSheet = .addPlans
                                }
                            } label: {
                                Label("Add plans", systemImage: "plus")
                            }
                            .buttonStyle(TriptychPrimaryButtonStyle())
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .triptychCard()
                    } else {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(model.store.inbox.enumerated()), id: \.element.id) { idx, item in
                                inboxRow(item)
                                if idx < model.store.inbox.count - 1 {
                                    Divider().overlay(TriptychTheme.line)
                                        .padding(.vertical, 10)
                                }
                            }
                        }
                        .triptychCard()
                    }
                }
                .padding(16)
            }
            .background(TriptychTheme.bg)
            .refreshable {
                await model.store.syncNow()
            }
            .navigationTitle("Inbox")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("inbox.doneButton")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        dismiss()
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(250))
                            model.activeSheet = .addPlans
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Add Plans")
                }
            }
        }
    }

    private var pendingUploadsBanner: some View {
        let status = model.store.syncStatus
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(
                    status.pendingUploadCount > 0
                        ? "\(status.pendingUploadCount) queued offline \(status.pendingUploadCount == 1 ? "upload" : "uploads")"
                        : "\(status.failedUploads.count) failed \(status.failedUploads.count == 1 ? "upload" : "uploads")",
                    systemImage: status.pendingUploadCount > 0 ? "arrow.up.circle" : "exclamationmark.triangle"
                )
                .font(TriptychTheme.Typography.bodyBold)
                .foregroundStyle(TriptychTheme.ink)
                Spacer()
                if status.isOnline {
                    Button("Sync") {
                        Task { await model.store.syncNow() }
                    }
                    .font(TriptychTheme.Typography.small.weight(.semibold))
                    .foregroundStyle(TriptychTheme.link)
                }
            }

            ForEach(status.failedUploads) { upload in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(upload.filename ?? "Pasted booking")
                            .font(TriptychTheme.Typography.small.weight(.semibold))
                            .foregroundStyle(TriptychTheme.ink)
                        if let err = upload.lastError {
                            Text(err)
                                .font(.system(size: 12))
                                .foregroundStyle(TriptychTheme.dangerText)
                        }
                    }
                    Spacer()
                    Button("Retry") {
                        Task { await model.store.retryFailedUpload(uploadId: upload.uploadId) }
                    }
                    .font(TriptychTheme.Typography.small.weight(.semibold))
                    .foregroundStyle(TriptychTheme.link)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .triptychCard(accentBorder: status.failedUploads.isEmpty ? TriptychTheme.accent : TriptychTheme.danger)
    }

    private func inboxRow(_ item: InboxItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                badge(for: item.state)
                Text(item.label)
                    .font(TriptychTheme.Typography.bodyBold)
                    .foregroundStyle(TriptychTheme.ink)
                    .multilineTextAlignment(.leading)
            }

            if let message = item.message, !message.isEmpty {
                Text(message)
                    .font(TriptychTheme.Typography.small)
                    .foregroundStyle(TriptychTheme.muted)
            }

            HStack(spacing: 12) {
                if item.reclassifiable {
                    Button("This is a booking") {
                        Task {
                            try? await model.store.reclassifyInbox(ingestId: item.ingestId)
                            model.showToast("Queued reclassification")
                        }
                    }
                    .font(TriptychTheme.Typography.small.weight(.semibold))
                    .foregroundStyle(TriptychTheme.link)
                    .accessibilityIdentifier("inbox.reclassify.\(item.ingestId)")
                }

                ForEach(item.tripIds, id: \.self) { tid in
                    Button("View trip →") {
                        dismiss()
                        model.openTrip(tid)
                    }
                    .font(TriptychTheme.Typography.small.weight(.semibold))
                    .foregroundStyle(TriptychTheme.link)
                    .accessibilityIdentifier("inbox.viewTrip.\(tid)")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func badge(for state: IngestState) -> StatusBadge {
        let label = state.rawValue.replacingOccurrences(of: "_", with: " ")
        switch state {
        case .done:
            return StatusBadge(text: label, background: TriptychTheme.badgeDoneBg, foreground: TriptychTheme.badgeDoneFg)
        case .failed:
            return StatusBadge(text: label, background: TriptychTheme.badgeFailedBg, foreground: TriptychTheme.badgeFailedFg)
        case .noTravel:
            return StatusBadge(text: label, background: TriptychTheme.badgeNeutralBg, foreground: TriptychTheme.badgeNeutralFg)
        case .queued, .parsing, .extracting, .filing:
            return StatusBadge(text: label, background: TriptychTheme.tint, foreground: TriptychTheme.link, pulsing: true)
        }
    }
}
