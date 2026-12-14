import PhotosUI
import SwiftUI
import TriptychCore
import UniformTypeIdentifiers

/// Sheet for adding plans by forwarding email, pasting text, picking files (.eml/.pdf/.html/.txt),
/// or selecting photos/screenshots — all offline-queueable via stable `upload_id`.
public struct AddPlansSheet: View {
    @Bindable public var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var pastedText: String = ""
    @State private var showFileImporter: Bool = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var isSubmitting: Bool = false
    @State private var errorMessage: String?

    private static var supportedFileTypes: [UTType] {
        var types: [UTType] = [.pdf, .html, .plainText, .image, .data]
        if let eml = UTType(filenameExtension: "eml") {
            types.insert(eml, at: 0)
        }
        return types
    }

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let errorMessage {
                        Text(errorMessage)
                            .font(TriptychTheme.Typography.small)
                            .foregroundStyle(TriptychTheme.dangerText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .triptychCard(accentBorder: TriptychTheme.danger)
                    }

                    if let address = model.store.inboundAddress, !address.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Forward confirmation emails")
                                .font(TriptychTheme.Typography.sectionTitle)
                                .foregroundStyle(TriptychTheme.ink)
                            Text("Forward bookings from one of your verified sending addresses to:")
                                .font(TriptychTheme.Typography.small)
                                .foregroundStyle(TriptychTheme.muted)
                            CopyableCodeView(value: address, accessibilityID: "addPlans.inboundAddress")
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .triptychCard()
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Paste a booking")
                            .font(TriptychTheme.Typography.sectionTitle)
                            .foregroundStyle(TriptychTheme.ink)

                        TextEditor(text: $pastedText)
                            .font(TriptychTheme.Typography.body)
                            .scrollContentBackground(.hidden)
                            .frame(minHeight: 120)
                            .padding(8)
                            .background(TriptychTheme.bg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(TriptychTheme.line, lineWidth: 1)
                            }
                            .overlay(alignment: .topLeading) {
                                if pastedText.isEmpty {
                                    Text("Paste confirmation email text, flight details, or hotel info…")
                                        .font(TriptychTheme.Typography.body)
                                        .foregroundStyle(TriptychTheme.muted.opacity(0.7))
                                        .padding(.horizontal, 13)
                                        .padding(.vertical, 16)
                                        .allowsHitTesting(false)
                                }
                            }
                            .accessibilityIdentifier("addPlans.pasteField")

                        Button {
                            submitText()
                        } label: {
                            HStack(spacing: 8) {
                                if isSubmitting {
                                    ProgressView().tint(.white)
                                }
                                Text(model.store.syncStatus.isOnline ? "Add to Triptych" : "Queue offline")
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(TriptychPrimaryButtonStyle())
                        .disabled(isSubmitting || pastedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("addPlans.submitTextButton")
                    }
                    .triptychCard()

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Upload files or screenshots")
                            .font(TriptychTheme.Typography.sectionTitle)
                            .foregroundStyle(TriptychTheme.ink)

                        Text("Supports .eml, .pdf, .html, .txt, and images (up to 15 MB). Queues safely offline if you're disconnected.")
                            .font(TriptychTheme.Typography.small)
                            .foregroundStyle(TriptychTheme.muted)

                        HStack(spacing: 10) {
                            Button {
                                showFileImporter = true
                            } label: {
                                Label("Choose files", systemImage: "doc.badge.plus")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(TriptychSecondaryButtonStyle())
                            .disabled(isSubmitting)
                            .accessibilityIdentifier("addPlans.chooseFilesButton")

                            PhotosPicker(
                                selection: $selectedPhotoItems,
                                maxSelectionCount: 5,
                                matching: .images
                            ) {
                                Label("Choose photos", systemImage: "photo.on.rectangle")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(TriptychTheme.ink)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 10)
                                    .frame(maxWidth: .infinity)
                                    .background(
                                        RoundedRectangle(cornerRadius: TriptychTheme.controlRadius, style: .continuous)
                                            .fill(TriptychTheme.card)
                                    )
                                    .overlay {
                                        RoundedRectangle(cornerRadius: TriptychTheme.controlRadius, style: .continuous)
                                            .strokeBorder(TriptychTheme.line, lineWidth: 1)
                                    }
                            }
                            .disabled(isSubmitting)
                            .accessibilityIdentifier("addPlans.choosePhotosButton")
                        }
                    }
                    .triptychCard()
                }
                .padding(16)
            }
            .background(TriptychTheme.bg)
            .navigationTitle("Add Plans")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("addPlans.doneButton")
                }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: Self.supportedFileTypes,
                allowsMultipleSelection: true
            ) { result in
                handleImportedFiles(result)
            }
            .onChange(of: selectedPhotoItems) { _, items in
                guard !items.isEmpty else { return }
                handlePickedPhotos(items)
            }
        }
    }

    private func submitText() {
        let text = pastedText
        isSubmitting = true
        errorMessage = nil
        Task {
            do {
                try await model.store.submitPlanText(text)
                pastedText = ""
                model.showToast(model.store.syncStatus.isOnline ? "Sent to Inbox" : "Queued for upload when online")
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                isSubmitting = false
            }
        }
    }

    private func handleImportedFiles(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let err):
            errorMessage = err.localizedDescription
        case .success(let urls):
            guard !urls.isEmpty else { return }
            isSubmitting = true
            errorMessage = nil
            Task {
                var uploadedCount = 0
                for url in urls {
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    do {
                        let data = try await Task.detached(priority: .userInitiated) {
                            try Data(contentsOf: url)
                        }.value
                        let filename = url.lastPathComponent
                        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
                        try await model.store.submitPlanFile(data: data, filename: filename, contentType: mime)
                        uploadedCount += 1
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
                isSubmitting = false
                if uploadedCount > 0 {
                    model.showToast("Queued \(uploadedCount) \(uploadedCount == 1 ? "file" : "files")")
                    dismiss()
                }
            }
        }
    }

    private func handlePickedPhotos(_ items: [PhotosPickerItem]) {
        isSubmitting = true
        errorMessage = nil
        Task {
            var count = 0
            for (idx, item) in items.enumerated() {
                do {
                    if let data = try await item.loadTransferable(type: Data.self) {
                        let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
                        let mime = item.supportedContentTypes.first?.preferredMIMEType ?? "image/jpeg"
                        try await model.store.submitPlanFile(
                            data: data,
                            filename: "screenshot-\(idx + 1).\(ext)",
                            contentType: mime
                        )
                        count += 1
                    }
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
            selectedPhotoItems = []
            isSubmitting = false
            if count > 0 {
                model.showToast("Queued \(count) \(count == 1 ? "photo" : "photos")")
                dismiss()
            }
        }
    }
}
