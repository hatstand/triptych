import Foundation
import Network
import SwiftUI
import TriptychCore
import UIKit
import UniformTypeIdentifiers

/// iOS Share Extension entry point (`com.davidsansome.triptych.share`).
///
/// Architectural guarantee: ZERO SQLite access! Every shared attachment or text snippet is staged
/// atomically into App Group `PendingUploads/<upload_id>.json` (+ `.bin`) via `ShareUploadStager`,
/// posts the Darwin notification `com.davidsansome.triptych.pendingUpload`, and optionally starts
/// a background `URLSession` upload if online with a valid origin-bound Bearer token.
@MainActor
@objc(ShareViewController)
public final class ShareViewController: UIViewController {
    private var stateModel = ShareSheetState()
    private var hasStarted = false

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        let themePreference = ThemePreferenceStore.shared.currentPreference
        let uiStyle: UIUserInterfaceStyle = switch themePreference {
        case .system: .unspecified
        case .light: .light
        case .dark: .dark
        }
        let colorScheme: ColorScheme? = switch themePreference {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }

        overrideUserInterfaceStyle = uiStyle

        let host = UIHostingController(rootView: ShareExtensionRootView(
            state: stateModel,
            onDismiss: { [weak self] in
                self?.finishExtension()
            }
        ).preferredColorScheme(colorScheme))
        host.overrideUserInterfaceStyle = uiStyle
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.backgroundColor = .clear
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
    }

    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !hasStarted else { return }
        hasStarted = true
        Task { await processSharedItems() }
    }

    private func processSharedItems() async {
        guard let inputItems = extensionContext?.inputItems as? [NSExtensionItem] else {
            stateModel.status = .failed("Nothing was shared.")
            return
        }

        let providers = inputItems.flatMap { $0.attachments ?? [] }
        guard !providers.isEmpty else {
            stateModel.status = .failed("No supported attachments found.")
            return
        }

        var stagedManifests: [StagedUploadManifest] = []
        var firstError: String?

        for (index, provider) in providers.enumerated() {
            do {
                if let manifest = try await stageProvider(provider, index: index) {
                    stagedManifests.append(manifest)
                }
            } catch {
                if firstError == nil {
                    firstError = error.localizedDescription
                }
            }
        }

        guard !stagedManifests.isEmpty else {
            stateModel.status = .failed(firstError ?? "Could not read shared content.")
            return
        }

        // Kick off background URLSession upload if we have a token for the active server origin.
        let serverURL = ServerURLStore.shared.currentURL
        let token = KeychainStore.shared.token(forServerURL: serverURL)
        var startedBackgroundUpload = false
        if let token, !token.isEmpty {
            startedBackgroundUpload = startBackgroundUploads(
                manifests: stagedManifests,
                serverURL: serverURL,
                bearerToken: token
            )
        }

        let count = stagedManifests.count
        let noun = count == 1 ? "item" : "items"
        stateModel.status = .completed(
            title: "Added \(count) \(noun) to Triptych",
            subtitle: startedBackgroundUpload
                ? "Uploading in the background. You can keep using this app."
                : "Saved offline and queued for sync next time you're online."
        )

        // Complete promptly without blocking the host app.
        try? await Task.sleep(for: .milliseconds(950))
        finishExtension()
    }

    private func stageProvider(_ provider: NSItemProvider, index: Int) async throws -> StagedUploadManifest? {
        let emlType = UTType(filenameExtension: "eml")

        if let emlType, provider.hasItemConformingToTypeIdentifier(emlType.identifier) {
            return try await stageFileProvider(provider, type: emlType, fallbackName: "booking-\(index + 1).eml", fallbackMime: "message/rfc822")
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.pdf.identifier) {
            return try await stageFileProvider(provider, type: .pdf, fallbackName: "booking-\(index + 1).pdf", fallbackMime: "application/pdf")
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.html.identifier) {
            return try await stageFileProvider(provider, type: .html, fallbackName: "booking-\(index + 1).html", fallbackMime: "text/html")
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            return try await stageImageProvider(provider, index: index)
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            return try await stageFileProvider(provider, type: .fileURL, fallbackName: "booking-\(index + 1).bin", fallbackMime: "application/octet-stream")
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            let payload = try await loadPayload(from: provider, typeIdentifier: UTType.url.identifier)
            if case .url(let url) = payload {
                if url.isFileURL {
                    return try await Self.stageFileFromURLOffMain(
                        url: url,
                        fallbackName: url.lastPathComponent.isEmpty ? "booking-\(index + 1).bin" : url.lastPathComponent,
                        fallbackMime: "application/octet-stream"
                    )
                }
                return try ShareUploadStager.shared.stageText(url.absoluteString, source: .paste, notify: true)
            }
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            let payload = try await loadPayload(from: provider, typeIdentifier: UTType.plainText.identifier)
            switch payload {
            case .text(let text):
                return try ShareUploadStager.shared.stageText(text, source: .paste, notify: true)
            case .data(let data):
                if let text = String(data: data, encoding: .utf8) {
                    return try ShareUploadStager.shared.stageText(text, source: .paste, notify: true)
                }
            default:
                break
            }
        }
        return nil
    }

    private func stageFileProvider(
        _ provider: NSItemProvider,
        type: UTType,
        fallbackName: String,
        fallbackMime: String
    ) async throws -> StagedUploadManifest {
        let payload = try await loadPayload(from: provider, typeIdentifier: type.identifier)
        switch payload {
        case .url(let url):
            return try await Self.stageFileFromURLOffMain(
                url: url,
                fallbackName: fallbackName,
                fallbackMime: fallbackMime
            )
        case .data(let data), .imageData(let data):
            let name = provider.suggestedName.map { "\($0).\(type.preferredFilenameExtension ?? "bin")" } ?? fallbackName
            return try ShareUploadStager.shared.stageFile(
                data: data,
                filename: name,
                contentType: type.preferredMIMEType ?? fallbackMime,
                source: .upload,
                notify: true
            )
        case .text(let text):
            guard let data = text.data(using: .utf8) else { throw ShareStagingError.emptyPayload }
            return try ShareUploadStager.shared.stageFile(
                data: data,
                filename: fallbackName,
                contentType: fallbackMime,
                source: .upload,
                notify: true
            )
        case .empty:
            throw ShareStagingError.emptyPayload
        }
    }

    private func stageImageProvider(_ provider: NSItemProvider, index: Int) async throws -> StagedUploadManifest {
        let payload = try await loadPayload(from: provider, typeIdentifier: UTType.image.identifier)
        switch payload {
        case .url(let url):
            return try await Self.stageFileFromURLOffMain(
                url: url,
                fallbackName: "image-\(index + 1).jpg",
                fallbackMime: "image/jpeg"
            )
        case .data(let data), .imageData(let data):
            return try ShareUploadStager.shared.stageFile(
                data: data,
                filename: "image-\(index + 1).jpg",
                contentType: "image/jpeg",
                source: .upload,
                notify: true
            )
        case .text, .empty:
            throw ShareStagingError.emptyPayload
        }
    }

    private enum LoadedSharePayload: Sendable {
        case url(URL)
        case data(Data)
        case text(String)
        case imageData(Data)
        case empty
    }

    private func loadPayload(from provider: NSItemProvider, typeIdentifier: String) async throws -> LoadedSharePayload {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadItem(forTypeIdentifier: typeIdentifier, options: nil) { item, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                if let url = item as? URL {
                    continuation.resume(returning: .url(url))
                } else if let data = item as? Data {
                    continuation.resume(returning: .data(data))
                } else if let text = item as? String {
                    continuation.resume(returning: .text(text))
                } else if let image = item as? UIImage, let jpeg = image.jpegData(compressionQuality: 0.88) {
                    continuation.resume(returning: .imageData(jpeg))
                } else {
                    continuation.resume(returning: .empty)
                }
            }
        }
    }

    /// Checks file size BEFORE reading into memory and stages off the main actor so oversized
    /// files (e.g. videos) never exceed the Share Extension's ~120 MB memory limit.
    private nonisolated static func stageFileFromURLOffMain(
        url: URL,
        fallbackName: String,
        fallbackMime: String
    ) async throws -> StagedUploadManifest {
        try await Task.detached(priority: .userInitiated) {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let values = try url.resourceValues(forKeys: [.fileSizeKey])
            if let fileSize = values.fileSize, fileSize > TriptychConstants.maxUploadBytes {
                throw ShareStagingError.payloadTooLarge(fileSize)
            }
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? fallbackMime
            let name = url.lastPathComponent.isEmpty ? fallbackName : url.lastPathComponent
            return try ShareUploadStager.shared.stageFile(
                data: data,
                filename: name,
                contentType: mime,
                source: .upload,
                notify: true
            )
        }.value
    }

    private func startBackgroundUploads(
        manifests: [StagedUploadManifest],
        serverURL: URL,
        bearerToken: String
    ) -> Bool {
        let config = URLSessionConfiguration.background(withIdentifier: TriptychConstants.shareBackgroundSessionIdentifier)
        config.sharedContainerIdentifier = TriptychConstants.appGroupID
        config.waitsForConnectivity = true
        let session = URLSession(configuration: config)

        var startedAny = false
        for manifest in manifests {
            if let (request, bodyURL) = try? ShareUploadStager.shared.prepareBackgroundUploadRequest(
                manifest: manifest,
                serverURL: serverURL,
                bearerToken: bearerToken
            ) {
                let task = session.uploadTask(with: request, fromFile: bodyURL)
                task.taskDescription = manifest.uploadId
                task.resume()
                startedAny = true
            }
        }
        session.finishTasksAndInvalidate()
        return startedAny
    }

    private func finishExtension() {
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }
}

// MARK: - Share Sheet SwiftUI View

@MainActor
@Observable
private final class ShareSheetState {
    enum Status {
        case staging
        case completed(title: String, subtitle: String)
        case failed(String)
    }

    var status: Status = .staging
}

private struct ShareExtensionRootView: View {
    let state: ShareSheetState
    let onDismiss: () -> Void

    private static let bg = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.09, green: 0.071, blue: 0.075, alpha: 1) : UIColor(red: 0.973, green: 0.957, blue: 0.953, alpha: 1) })
    private static let card = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.129, green: 0.102, blue: 0.106, alpha: 1) : .white })
    private static let ink = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.953, green: 0.914, blue: 0.910, alpha: 1) : UIColor(red: 0.169, green: 0.114, blue: 0.110, alpha: 1) })
    private static let muted = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.718, green: 0.647, blue: 0.639, alpha: 1) : UIColor(red: 0.427, green: 0.369, blue: 0.361, alpha: 1) })
    private static let accent = Color(red: 0.961, green: 0.373, blue: 0.333)

    var body: some View {
        ZStack {
            Color.black.opacity(0.28).ignoresSafeArea()
            VStack(spacing: 14) {
                switch state.status {
                case .staging:
                    ProgressView()
                        .tint(Self.accent)
                        .scaleEffect(1.15)
                    Text("Saving to Triptych…")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Self.ink)
                case .completed(let title, let subtitle):
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 36))
                        .foregroundStyle(Self.accent)
                    Text(title)
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(Self.ink)
                        .multilineTextAlignment(.center)
                    Text(subtitle)
                        .font(.system(size: 13))
                        .foregroundStyle(Self.muted)
                        .multilineTextAlignment(.center)
                case .failed(let message):
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 34))
                        .foregroundStyle(Color(red: 0.776, green: 0.157, blue: 0.157))
                    Text("Couldn't save")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(Self.ink)
                    Text(message)
                        .font(.system(size: 13))
                        .foregroundStyle(Self.muted)
                        .multilineTextAlignment(.center)
                    Button("Close", action: onDismiss)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 9)
                        .background(Self.accent, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
            .padding(24)
            .frame(maxWidth: 300)
            .background(Self.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .shadow(color: .black.opacity(0.18), radius: 18, y: 6)
        }
    }
}
