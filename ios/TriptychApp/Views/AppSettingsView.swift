import SwiftUI
import TriptychCore

/// Device-local App Settings: Appearance (System / Light / Dark), Performance Diagnostics,
/// and app version footer.
public struct AppSettingsView: View {
    @Bindable public var model: AppModel

    public init(model: AppModel) {
        self.model = model
    }

    private var appVersionLabel: String {
        let info = Bundle.main.infoDictionary
        let version = (info?["CFBundleShortVersionString"] as? String) ?? "1.0"
        let build = (info?["CFBundleVersion"] as? String) ?? "1"
        return "Triptych \(version) (\(build))"
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                appearanceCard
                diagnosticsCard
                aboutFooter
            }
            .padding(16)
        }
        .background(TriptychTheme.bg)
        .navigationTitle("App Settings")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - Appearance Card

    private var appearanceCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Appearance")
                .font(TriptychTheme.Typography.sectionTitle)
                .foregroundStyle(TriptychTheme.ink)

            HStack(spacing: 12) {
                ForEach(AppThemePreference.allCases) { option in
                    ThemeOptionTile(
                        option: option,
                        isSelected: model.themePreference == option,
                        onSelect: {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                model.setThemePreference(option)
                            }
                        }
                    )
                }
            }

            Text(model.themePreference.summaryDescription)
                .font(TriptychTheme.Typography.small)
                .foregroundStyle(TriptychTheme.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .triptychCard()
    }

    // MARK: - Diagnostics Card

    private var diagnosticsCard: some View {
        NavigationLink {
            PerformanceDiagnosticsView(store: model.store)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "gauge.with.dots.needle.67percent")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(TriptychTheme.link)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Performance Diagnostics")
                        .font(TriptychTheme.Typography.bodyBold)
                        .foregroundStyle(TriptychTheme.ink)
                    Text("Launch milestones, hitches, and cache stats")
                        .font(TriptychTheme.Typography.small)
                        .foregroundStyle(TriptychTheme.muted)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TriptychTheme.muted)
            }
            .triptychCard()
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("appSettings.performanceDiagnosticsButton")
    }

    // MARK: - About Footer

    private var aboutFooter: some View {
        Text(appVersionLabel)
            .font(TriptychTheme.Typography.small)
            .foregroundStyle(TriptychTheme.muted)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.top, 8)
            .accessibilityIdentifier("appSettings.versionFooter")
    }
}

// MARK: - Visual 3-Tile Appearance Preview Selector

private struct ThemeOptionTile: View {
    let option: AppThemePreference
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            VStack(spacing: 8) {
                previewCanvas
                    .frame(height: 76)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(
                                isSelected ? TriptychTheme.accent : TriptychTheme.line,
                                lineWidth: isSelected ? 2 : 1
                            )
                    }

                HStack(spacing: 4) {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isSelected ? TriptychTheme.accent : TriptychTheme.muted.opacity(0.6))
                    Text(option.displayName)
                        .font(TriptychTheme.Typography.small.weight(isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? TriptychTheme.ink : TriptychTheme.muted)
                }
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("appSettings.theme.\(option.rawValue)")
        .accessibilityLabel("\(option.displayName) appearance")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    @ViewBuilder
    private var previewCanvas: some View {
        switch option {
        case .light:
            MiniThemePreview(palette: .light)
        case .dark:
            MiniThemePreview(palette: .dark)
        case .system:
            HStack(spacing: 0) {
                MiniThemePreview(palette: .light, isCompactHalf: true)
                Rectangle()
                    .fill(TriptychTheme.line)
                    .frame(width: 1)
                MiniThemePreview(palette: .dark, isCompactHalf: true)
            }
        }
    }
}

private struct MiniThemePalette {
    let bg: Color
    let card: Color
    let border: Color
    let ink: Color
    let muted: Color
    let flightAccent: Color
    let railAccent: Color

    static let light = MiniThemePalette(
        bg: Color(hex: 0xF8F4F3),
        card: Color(hex: 0xFFFFFF),
        border: Color(hex: 0xECDFDD),
        ink: Color(hex: 0x2B1D1C),
        muted: Color(hex: 0x6D5E5C),
        flightAccent: Color(hex: 0xF55F55),
        railAccent: Color(hex: 0x0F7D6D)
    )

    static let dark = MiniThemePalette(
        bg: Color(hex: 0x171213),
        card: Color(hex: 0x211A1B),
        border: Color(hex: 0x3A2C2C),
        ink: Color(hex: 0xF3E9E8),
        muted: Color(hex: 0xB7A5A3),
        flightAccent: Color(hex: 0xFF7A72),
        railAccent: Color(hex: 0x5FD0BD)
    )
}

private struct MiniThemePreview: View {
    let palette: MiniThemePalette
    var isCompactHalf: Bool = false

    var body: some View {
        ZStack {
            palette.bg
            VStack(spacing: 5) {
                miniCard(accent: palette.flightAccent)
                miniCard(accent: palette.railAccent)
            }
            .padding(isCompactHalf ? 6 : 8)
        }
        .accessibilityHidden(true)
    }

    private func miniCard(accent: Color) -> some View {
        HStack(spacing: 0) {
            Rectangle()
                .fill(accent)
                .frame(width: 3)
            VStack(alignment: .leading, spacing: 3) {
                Capsule()
                    .fill(palette.ink.opacity(0.75))
                    .frame(maxWidth: .infinity)
                    .frame(height: 4)
                Capsule()
                    .fill(palette.muted.opacity(0.55))
                    .frame(width: isCompactHalf ? 18 : 34, height: 3)
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 5)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
        .background(palette.card)
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(palette.border, lineWidth: 0.75)
        }
    }
}
