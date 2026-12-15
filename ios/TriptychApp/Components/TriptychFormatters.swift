import Foundation

/// Formatting helpers matching Triptych's web templates (`trip.html`, `_trip_card.html`, `_alerts.html`).
public enum TriptychFormatters {
    private static let gregorianCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        return cal
    }()

    /// Formats a minute duration like `2h 15m`, `45m`, or `3h`.
    public static func duration(minutes: Int) -> String {
        let clamped = max(0, minutes)
        let hours = clamped / 60
        let mins = clamped % 60
        if hours == 0 {
            return "\(mins)m"
        }
        if mins == 0 {
            return "\(hours)h"
        }
        return "\(hours)h \(mins)m"
    }

    /// Formats an ISO-8601 `YYYY-MM-DD` date string into `dd MMM` / `dd MMM yyyy`.
    public static func dateRange(startISO: String, endISO: String, includeWeekday: Bool = false) -> String {
        guard let start = parseISODate(startISO), let end = parseISODate(endISO) else {
            return startISO == endISO ? startISO : "\(startISO) – \(endISO)"
        }
        let startFmt = DateFormatter()
        startFmt.locale = Locale(identifier: "en_GB")
        startFmt.timeZone = TimeZone(secondsFromGMT: 0)
        startFmt.dateFormat = includeWeekday ? "EEE d MMM" : "d MMM"

        let endFmt = DateFormatter()
        endFmt.locale = Locale(identifier: "en_GB")
        endFmt.timeZone = TimeZone(secondsFromGMT: 0)
        endFmt.dateFormat = includeWeekday ? "EEE d MMM yyyy" : "d MMM yyyy"

        if startISO == endISO {
            return endFmt.string(from: start)
        }
        return "\(startFmt.string(from: start)) – \(endFmt.string(from: end))"
    }

    /// Formats an ISO-8601 `YYYY-MM-DD` date string into `Friday 6 November`.
    public static func timelineDayHeading(_ isoDate: String) -> String {
        guard let date = parseISODate(isoDate) else { return isoDate }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_GB")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "EEEE d MMMM"
        return fmt.string(from: date)
    }

    /// Formats an ISO-8601 `YYYY-MM-DD` date string into 3-letter weekday (e.g. `Sat`).
    public static func shortWeekday(_ isoDate: String) -> String {
        guard let date = parseISODate(isoDate) else { return "" }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_GB")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "EEE"
        return fmt.string(from: date)
    }

    /// Formats a `Date` into `d MMM HH:mm` (for alerts / timestamps).
    public static func alertTimestamp(_ date: Date, timeZone: TimeZone = .current) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_GB")
        fmt.timeZone = timeZone
        fmt.dateFormat = "d MMM HH:mm"
        return fmt.string(from: date)
    }

    /// Formats an ISO-8601 `YYYY-MM-DD` date string into `Mon 14 Dec` (for search match rows).
    public static func shortISODate(_ isoDate: String) -> String {
        guard let date = parseISODate(isoDate) else { return isoDate }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_GB")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "EEE d MMM"
        return fmt.string(from: date)
    }

    /// Formats a `Date` into `d MMM yyyy` (for passkeys / senders).
    public static func shortDate(_ date: Date, timeZone: TimeZone = .current) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_GB")
        fmt.timeZone = timeZone
        fmt.dateFormat = "d MMM yyyy"
        return fmt.string(from: date)
    }

    /// Computes whole calendar days between two `YYYY-MM-DD` strings (`to - from`).
    public static func daysBetween(from startISO: String, to endISO: String) -> Int? {
        guard let s = parseISODate(startISO), let e = parseISODate(endISO) else { return nil }
        return gregorianCalendar.dateComponents([.day], from: s, to: e).day
    }

    /// Parses `YYYY-MM-DD` as midnight UTC.
    public static func parseISODate(_ iso: String) -> Date? {
        let parts = iso.split(separator: "-")
        guard parts.count == 3,
              let y = Int(parts[0]),
              let m = Int(parts[1]),
              let d = Int(parts[2])
        else { return nil }
        var comps = DateComponents()
        comps.calendar = gregorianCalendar
        comps.timeZone = TimeZone(secondsFromGMT: 0)
        comps.year = y
        comps.month = m
        comps.day = d
        return comps.date
    }

    /// Formats a `Date` as `YYYY-MM-DD` in the device's local calendar.
    public static func todayISODate(now: Date = Date(), timeZone: TimeZone = .current) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let comps = cal.dateComponents([.year, .month, .day], from: now)
        return String(format: "%04d-%02d-%02d", comps.year ?? 2026, comps.month ?? 1, comps.day ?? 1)
    }

    /// Formats a timezone abbreviation (e.g. `GMT`, `BST`, `JST`) for an IANA identifier at a given date.
    public static func tzAbbreviation(_ identifier: String?, at date: Date = Date()) -> String? {
        guard let identifier, !identifier.isEmpty, let tz = TimeZone(identifier: identifier) else {
            return nil
        }
        return tz.abbreviation(for: date)
    }
}
