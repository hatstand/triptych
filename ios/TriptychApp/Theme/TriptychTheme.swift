import SwiftUI
import TriptychCore
import UIKit

/// Triptych design system tokens matching `docs/design-system.md`.
/// Every surface, text, action, and reservation kind colour automatically adapts
/// between Light and Dark appearances with warm neutrals paired against coral.
public enum TriptychTheme {
    // MARK: - Surfaces & Text

    /// Page background (`--bg`: `#f8f4f3` light / `#171213` dark).
    public static let bg = Color.adaptive(light: 0xF8F4F3, dark: 0x171213)

    /// Card, top bar, dialog, and panel surface (`--card`: `#ffffff` light / `#211a1b` dark).
    public static let card = Color.adaptive(light: 0xFFFFFF, dark: 0x211A1B)

    /// Primary body text (`--ink`: `#2b1d1c` light / `#f3e9e8` dark).
    public static let ink = Color.adaptive(light: 0x2B1D1C, dark: 0xF3E9E8)

    /// Secondary text: dates, labels, hints (`--muted`: `#6d5e5c` light / `#b7a5a3` dark).
    public static let muted = Color.adaptive(light: 0x6D5E5C, dark: 0xB7A5A3)

    /// 1px borders, dividers, neutral rail (`--line`: `#ecdfdd` light / `#3a2c2c` dark).
    public static let line = Color.adaptive(light: 0xECDFDD, dark: 0x3A2C2C)

    // MARK: - Actions & State

    /// Brand coral (`--accent`: `#f55f55`). Never use directly as body text; use `link`.
    public static let accent = Color(hex: 0xF55F55)

    /// Bold text on `accent` fills (`--accent-ink`: `#ffffff`).
    public static let accentInk = Color.white

    /// Accessible accent-coloured text (`--link`: `#c3302a` light / `#ff8f88` dark).
    public static let link = Color.adaptive(light: 0xC3302A, dark: 0xFF8F88)

    /// Pale coral fill behind `link` text (`--tint`: `#fde6e4` light / `#3d1f1d` dark).
    public static let tint = Color.adaptive(light: 0xFDE6E4, dark: 0x3D1F1D)

    /// Destructive action fill / error highlight (`--danger`: `#c62828`).
    public static let danger = Color(hex: 0xC62828)

    /// Accessible danger text on card backgrounds.
    public static let dangerText = Color.adaptive(light: 0xC62828, dark: 0xFF8A80)

    // MARK: - Status Badge Colours

    public static let badgeDoneBg = Color.adaptive(light: 0xD1F4DD, dark: 0x163824)
    public static let badgeDoneFg = Color.adaptive(light: 0x146C2E, dark: 0x7CE3A0)

    public static let badgeFailedBg = Color.adaptive(light: 0xFDE0E0, dark: 0x3E1B1B)
    public static let badgeFailedFg = Color.adaptive(light: 0xC62828, dark: 0xFF8A80)

    public static let badgeNeutralBg = Color.adaptive(light: 0xECEFF3, dark: 0x2F2728)
    public static let badgeNeutralFg = Color.adaptive(light: 0x5C5352, dark: 0xB7A5A3)

    public static let warningBg = Color.adaptive(light: 0xFEF6E0, dark: 0x382A12)
    public static let warningFg = Color.adaptive(light: 0x956800, dark: 0xEEC25A)

    // MARK: - Reservation Kind Colours

    public static let flight = Color.adaptive(light: 0xF55F55, dark: 0xFF7A72)
    public static let lodging = Color.adaptive(light: 0x7C4FC0, dark: 0xC8A2F2)
    public static let car = Color.adaptive(light: 0xB85A00, dark: 0xF0A050)
    public static let rail = Color.adaptive(light: 0x0F7D6D, dark: 0x5FD0BD)
    public static let ferry = Color.adaptive(light: 0x0B7299, dark: 0x66C6EE)
    public static let restaurant = Color.adaptive(light: 0xB8325C, dark: 0xFF8FB0)
    public static let activity = Color.adaptive(light: 0x956800, dark: 0xEEC25A)
    public static let other = Color.adaptive(light: 0x6B7280, dark: 0xA3AAB5)

    /// Amber attention colour (`--activity`) used on Alerts card left border.
    public static let attention = activity

    // MARK: - Spacing & Radii

    public static let cardRadius: CGFloat = 12
    public static let controlRadius: CGFloat = 10
    public static let thumbRadius: CGFloat = 8
    public static let cardPaddingH: CGFloat = 16
    public static let cardPaddingV: CGFloat = 14
    public static let kindBorderWidth: CGFloat = 4
    public static let stackGap: CGFloat = 8
    public static let cardGap: CGFloat = 12

    // MARK: - Typography

    public enum Typography {
        public static let pageTitle = Font.system(size: 26, weight: .bold)
        public static let tripCardName = Font.system(size: 18, weight: .semibold)
        public static let sectionTitle = Font.system(size: 17, weight: .bold)
        public static let dayHeading = Font.system(size: 15, weight: .semibold)
        public static let clockTime = Font.system(size: 16, weight: .semibold).monospacedDigit()
        public static let clockZone = Font.system(size: 11, weight: .medium)
        public static let body = Font.system(size: 15, weight: .regular)
        public static let bodyBold = Font.system(size: 15, weight: .semibold)
        public static let facts = Font.system(size: 14, weight: .regular)
        public static let small = Font.system(size: 13, weight: .regular)
        public static let badge = Font.system(size: 11, weight: .semibold)
        public static let mono = Font.system(size: 13.5, weight: .medium, design: .monospaced)
        public static let brandName = Font.system(size: 19, weight: .bold)
    }

    // MARK: - Kind Styling by Raw Value

    public static func color(forKindRaw rawValue: String) -> Color {
        switch rawValue {
        case "flight": flight
        case "lodging": lodging
        case "car": car
        case "rail": rail
        case "ferry": ferry
        case "restaurant": restaurant
        case "activity": activity
        default: other
        }
    }

    public static func symbolName(forKindRaw rawValue: String) -> String {
        switch rawValue {
        case "flight": "airplane"
        case "lodging": "bed.double"
        case "car": "car"
        case "rail": "train.side.front.car"
        case "ferry": "ferry"
        case "restaurant": "fork.knife"
        case "activity": "ticket"
        default: "mappin"
        }
    }

    public static func pluralNoun(forKindRaw rawValue: String, count: Int) -> String {
        let pair: (String, String) = switch rawValue {
        case "flight": ("flight", "flights")
        case "lodging": ("stay", "stays")
        case "car": ("car", "cars")
        case "rail": ("train", "trains")
        case "ferry": ("ferry", "ferries")
        case "restaurant": ("table", "tables")
        case "activity": ("activity", "activities")
        default: ("other", "others")
        }
        return count == 1 ? pair.0 : pair.1
    }
}

// MARK: - App Theme Preference UI Mapping

public extension AppThemePreference {
    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    var userInterfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .system: .unspecified
        case .light: .light
        case .dark: .dark
        }
    }
}

// MARK: - Color Hex & Adaptive Helpers

public extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }

    static func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            let r = CGFloat((hex >> 16) & 0xFF) / 255.0
            let g = CGFloat((hex >> 8) & 0xFF) / 255.0
            let b = CGFloat(hex & 0xFF) / 255.0
            return UIColor(red: r, green: g, blue: b, alpha: 1.0)
        })
    }
}

// MARK: - Brand Mark View

/// Renders Triptych's bundled vector mark (`Assets.xcassets/BrandMark`) derived from
/// `frontend/src/brand/mark.svg`. Works cleanly on both Light and Dark surfaces.
public struct BrandMarkView: View {
    public var size: CGFloat = 26

    public init(size: CGFloat = 26) {
        self.size = size
    }

    public var body: some View {
        Image("BrandMark")
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

// MARK: - Card & Button View Modifiers

public struct TriptychCardModifier: ViewModifier {
    public var accentBorder: Color?
    public var paddingH: CGFloat
    public var paddingV: CGFloat

    public init(
        accentBorder: Color? = nil,
        paddingH: CGFloat = TriptychTheme.cardPaddingH,
        paddingV: CGFloat = TriptychTheme.cardPaddingV
    ) {
        self.accentBorder = accentBorder
        self.paddingH = paddingH
        self.paddingV = paddingV
    }

    public func body(content: Content) -> some View {
        content
            .padding(.horizontal, paddingH)
            .padding(.vertical, paddingV)
            .background(TriptychTheme.card)
            .overlay(alignment: .leading) {
                if let accentBorder {
                    Rectangle()
                        .fill(accentBorder)
                        .frame(width: TriptychTheme.kindBorderWidth)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: TriptychTheme.cardRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: TriptychTheme.cardRadius, style: .continuous)
                    .strokeBorder(TriptychTheme.line, lineWidth: 1)
            }
    }
}

public extension View {
    func triptychCard(
        accentBorder: Color? = nil,
        paddingH: CGFloat = TriptychTheme.cardPaddingH,
        paddingV: CGFloat = TriptychTheme.cardPaddingV
    ) -> some View {
        modifier(TriptychCardModifier(accentBorder: accentBorder, paddingH: paddingH, paddingV: paddingV))
    }

    /// Applies native iOS 26 Liquid Glass styling for floating pills/bars.
    @ViewBuilder
    func triptychGlassCapsule(tint: Color? = nil, interactive: Bool = true) -> some View {
        if let tint {
            self.glassEffect(
                interactive ? .regular.tint(tint).interactive() : .regular.tint(tint),
                in: .capsule
            )
        } else {
            self.glassEffect(
                interactive ? .regular.interactive() : .regular,
                in: .capsule
            )
        }
    }
}

public struct TriptychPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(TriptychTheme.accentInk)
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .background(
                RoundedRectangle(cornerRadius: TriptychTheme.controlRadius, style: .continuous)
                    .fill(TriptychTheme.accent.opacity(isEnabled ? (configuration.isPressed ? 0.84 : 1.0) : 0.45))
            )
            .scaleEffect(configuration.isPressed ? 0.985 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

public struct TriptychSecondaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(TriptychTheme.ink.opacity(isEnabled ? 1.0 : 0.45))
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: TriptychTheme.controlRadius, style: .continuous)
                    .fill(configuration.isPressed ? TriptychTheme.line.opacity(0.6) : TriptychTheme.card)
            )
            .overlay {
                RoundedRectangle(cornerRadius: TriptychTheme.controlRadius, style: .continuous)
                    .strokeBorder(TriptychTheme.line, lineWidth: 1)
            }
            .scaleEffect(configuration.isPressed ? 0.985 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

public struct TriptychDangerButtonStyle: ButtonStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(Color.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .background(
                RoundedRectangle(cornerRadius: TriptychTheme.controlRadius, style: .continuous)
                    .fill(TriptychTheme.danger.opacity(configuration.isPressed ? 0.82 : 1.0))
            )
            .scaleEffect(configuration.isPressed ? 0.985 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

// MARK: - Status Pill Badge

public struct StatusBadge: View {
    public let text: String
    public let background: Color
    public let foreground: Color
    public var pulsing: Bool = false

    @State private var pulseOpacity: Double = 1.0

    public init(text: String, background: Color, foreground: Color, pulsing: Bool = false) {
        self.text = text
        self.background = background
        self.foreground = foreground
        self.pulsing = pulsing
    }

    public var body: some View {
        Text(text.uppercased())
            .font(TriptychTheme.Typography.badge)
            .tracking(0.5)
            .foregroundStyle(foreground)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(background, in: Capsule())
            .opacity(pulsing ? pulseOpacity : 1.0)
            .onAppear {
                guard pulsing else { return }
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                    pulseOpacity = 0.5
                }
            }
    }
}
