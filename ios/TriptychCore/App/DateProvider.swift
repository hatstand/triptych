import Foundation

/// Injectable clock, calendar, timezone, and locale for deterministic date calculations and formatting.
public protocol DateProvider: Sendable {
    var now: Date { get }
    var calendar: Calendar { get }
    var timeZone: TimeZone { get }
    var locale: Locale { get }
}

public extension DateProvider {
    func dateFormatter(
        dateStyle: DateFormatter.Style = .none,
        timeStyle: DateFormatter.Style = .none
    ) -> DateFormatter {
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = timeZone
        f.locale = locale
        f.dateStyle = dateStyle
        f.timeStyle = timeStyle
        return f
    }

    func dateFormatter(template: String) -> DateFormatter {
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = timeZone
        f.locale = locale
        f.setLocalizedDateFormatFromTemplate(template)
        return f
    }

    func dateComponentsFormatter(
        unitsStyle: DateComponentsFormatter.UnitsStyle = .abbreviated
    ) -> DateComponentsFormatter {
        let f = DateComponentsFormatter()
        f.calendar = calendar
        f.unitsStyle = unitsStyle
        return f
    }
}

/// Production `DateProvider` backed by the device's live clock, calendar, timezone, and locale.
public struct SystemDateProvider: DateProvider, Sendable {
    public init() {}
    public var now: Date { Date() }
    public var calendar: Calendar { Calendar.current }
    public var timeZone: TimeZone { TimeZone.current }
    public var locale: Locale { Locale.current }
}

/// Deterministic `DateProvider` pinned to an explicit instant, timezone, and locale for tests.
public struct FixedDateProvider: DateProvider, Sendable {
    public let now: Date
    public let calendar: Calendar
    public let timeZone: TimeZone
    public let locale: Locale

    public init(
        now: Date,
        timeZone: TimeZone = TimeZone(secondsFromGMT: 0)!,
        locale: Locale = Locale(identifier: "en_US_POSIX")
    ) {
        self.now = now
        self.timeZone = timeZone
        self.locale = locale
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        cal.locale = locale
        self.calendar = cal
    }
}
