import SwiftUI
import UIKit

/// Tappable monospace badge/field for confirmation codes, forwarding addresses, and share links.
public struct CopyableCodeView: View {
    public let value: String
    public var accessibilityID: String?
    @State private var copied = false

    public init(value: String, accessibilityID: String? = nil) {
        self.value = value
        self.accessibilityID = accessibilityID
    }

    public var body: some View {
        Button {
            UIPasteboard.general.string = value
            let generator = UINotificationFeedbackGenerator()
            generator.notificationOccurred(.success)
            withAnimation(.snappy(duration: 0.2)) {
                copied = true
            }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.5))
                withAnimation(.snappy(duration: 0.2)) {
                    copied = false
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(value)
                    .font(TriptychTheme.Typography.mono)
                    .foregroundStyle(TriptychTheme.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(copied ? TriptychTheme.badgeDoneFg : TriptychTheme.link)
                if copied {
                    Text("Copied")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(TriptychTheme.badgeDoneFg)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(TriptychTheme.bg, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(copied ? TriptychTheme.badgeDoneFg.opacity(0.5) : TriptychTheme.line, lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(copied ? "Copied \(value)" : "Copy \(value)")
        .accessibilityIdentifier(accessibilityID ?? "copyable.\(value)")
    }
}

/// Non-intrusive toast banner displayed at the bottom of the screen.
public struct ToastMessage: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let text: String
    public let isError: Bool

    public init(id: UUID = UUID(), text: String, isError: Bool = false) {
        self.id = id
        self.text = text
        self.isError = isError
    }
}

public struct ToastOverlayView: View {
    public let toast: ToastMessage

    public init(toast: ToastMessage) {
        self.toast = toast
    }

    public var body: some View {
        HStack(spacing: 8) {
            Image(systemName: toast.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(toast.isError ? TriptychTheme.danger : TriptychTheme.accent)
            Text(toast.text)
                .font(TriptychTheme.Typography.bodyBold)
                .foregroundStyle(TriptychTheme.ink)
                .lineLimit(2)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .triptychGlassCapsule(tint: toast.isError ? TriptychTheme.danger.opacity(0.18) : nil, interactive: false)
        .shadow(color: Color.black.opacity(0.14), radius: 12, y: 4)
        .accessibilityIdentifier("toast.banner")
    }
}
