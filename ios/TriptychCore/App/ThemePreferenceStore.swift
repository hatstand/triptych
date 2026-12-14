import Foundation

/// User-selectable color appearance mode shared between the main app and Share Extension.
public enum AppThemePreference: String, CaseIterable, Codable, Sendable, Identifiable {
    case system
    case light
    case dark

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    public var summaryDescription: String {
        switch self {
        case .system: "Follows your device's Display & Brightness setting."
        case .light: "Always use the warm light appearance."
        case .dark: "Always use the dark appearance."
        }
    }
}

/// Persists the user's preferred appearance in App Group `UserDefaults` so both the main app
/// and Share Extension render with the same theme override.
public final class ThemePreferenceStore: Sendable {
    public static let shared = ThemePreferenceStore()
    private static let key = "com.davidsansome.triptych.themePreference"

    private let suiteName: String?

    public init(suiteName: String? = TriptychConstants.appGroupID) {
        self.suiteName = suiteName
    }

    private var defaults: UserDefaults {
        if let suiteName, let suite = UserDefaults(suiteName: suiteName) {
            return suite
        }
        return .standard
    }

    public var currentPreference: AppThemePreference {
        if let raw = defaults.string(forKey: Self.key),
           let parsed = AppThemePreference(rawValue: raw) {
            return parsed
        }
        return .system
    }

    public func setPreference(_ preference: AppThemePreference) {
        defaults.set(preference.rawValue, forKey: Self.key)
    }
}
