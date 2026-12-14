import Foundation

/// A calendar date without a time zone (`YYYY-MM-DD`), matching Python's `datetime.date`.
public struct LocalDate: Sendable, Hashable, Comparable, Codable, CustomStringConvertible {
    public let year: Int
    public let month: Int
    public let day: Int

    public init(year: Int, month: Int, day: Int) {
        self.year = year
        self.month = month
        self.day = day
    }

    public init?(isoString: String) {
        let trimmed = isoString.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = trimmed.count >= 10 ? String(trimmed.prefix(10)) : trimmed
        let parts = prefix.split(separator: "-")
        guard parts.count == 3,
              let y = Int(parts[0]),
              let m = Int(parts[1]),
              let d = Int(parts[2]),
              (1...12).contains(m),
              (1...31).contains(d) else {
            return nil
        }
        self.init(year: y, month: m, day: d)
    }

    public init(date: Date, timeZone: TimeZone) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let comps = cal.dateComponents([.year, .month, .day], from: date)
        self.year = comps.year ?? 1970
        self.month = comps.month ?? 1
        self.day = comps.day ?? 1
    }

    public var isoString: String {
        String(format: "%04d-%02d-%02d", year, month, day)
    }

    public var description: String { isoString }

    public static func < (lhs: LocalDate, rhs: LocalDate) -> Bool {
        if lhs.year != rhs.year { return lhs.year < rhs.year }
        if lhs.month != rhs.month { return lhs.month < rhs.month }
        return lhs.day < rhs.day
    }

    /// Number of calendar days from `self` to `other` (`other - self`).
    public func daysUntil(_ other: LocalDate) -> Int {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let d1 = cal.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
        let d2 = cal.date(from: DateComponents(year: other.year, month: other.month, day: other.day, hour: 12))!
        return cal.dateComponents([.day], from: d1, to: d2).day ?? 0
    }

    public func addingDays(_ days: Int) -> LocalDate {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let base = cal.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
        let target = cal.date(byAdding: .day, value: days, to: base)!
        return LocalDate(date: target, timeZone: cal.timeZone)
    }

    public func toDate(in timeZone: TimeZone = .current) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        return cal.date(from: DateComponents(year: year, month: month, day: day, hour: 12)) ?? Date()
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let parsed = LocalDate(isoString: raw) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid LocalDate string: \(raw)"
            )
        }
        self = parsed
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(isoString)
    }
}

/// A timezone-naive wall-clock date and time (`YYYY-MM-DDTHH:MM`), matching Python's naive `datetime`.
/// Preserving wall-clock components prevents times from shifting across device time zones.
public struct LocalDateTime: Sendable, Hashable, Comparable, Codable, CustomStringConvertible {
    public let year: Int
    public let month: Int
    public let day: Int
    public let hour: Int
    public let minute: Int
    public let second: Int

    public init(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int = 0) {
        self.year = year
        self.month = month
        self.day = day
        self.hour = hour
        self.minute = minute
        self.second = second
    }

    public init(date: LocalDate, hour: Int, minute: Int, second: Int = 0) {
        self.year = date.year
        self.month = date.month
        self.day = date.day
        self.hour = hour
        self.minute = minute
        self.second = second
    }

    public init(date: Date, timeZone: TimeZone) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let comps = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        self.year = comps.year ?? 1970
        self.month = comps.month ?? 1
        self.day = comps.day ?? 1
        self.hour = comps.hour ?? 0
        self.minute = comps.minute ?? 0
        self.second = comps.second ?? 0
    }

    public init?(isoString: String) {
        let trimmed = isoString.trimmingCharacters(in: .whitespacesAndNewlines)
        let sepIndex = trimmed.firstIndex(of: "T") ?? trimmed.firstIndex(of: " ")
        guard let sepIndex else { return nil }
        let dateStr = String(trimmed[..<sepIndex])
        var timeStr = String(trimmed[trimmed.index(after: sepIndex)...])
        // Strip trailing Z or offset if present (keep wall clock digits)
        if let zIdx = timeStr.firstIndex(where: { $0 == "Z" || $0 == "z" || $0 == "+" || $0 == "-" }) {
            timeStr = String(timeStr[..<zIdx])
        }
        // Strip fractional seconds if present
        if let dotIdx = timeStr.firstIndex(of: ".") {
            timeStr = String(timeStr[..<dotIdx])
        }
        guard let localDate = LocalDate(isoString: dateStr) else { return nil }
        let timeParts = timeStr.split(separator: ":")
        guard timeParts.count >= 2,
              let h = Int(timeParts[0]),
              let min = Int(timeParts[1]),
              (0...23).contains(h),
              (0...59).contains(min) else {
            return nil
        }
        let sec: Int
        if timeParts.count >= 3, let s = Int(timeParts[2]), (0...59).contains(s) {
            sec = s
        } else {
            sec = 0
        }
        self.init(year: localDate.year, month: localDate.month, day: localDate.day, hour: h, minute: min, second: sec)
    }

    public var date: LocalDate {
        LocalDate(year: year, month: month, day: day)
    }

    public var timeString: String {
        String(format: "%02d:%02d", hour, minute)
    }

    public var isoString: String {
        if second == 0 {
            return String(format: "%04d-%02d-%02dT%02d:%02d:00", year, month, day, hour, minute)
        }
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02d", year, month, day, hour, minute, second)
    }

    public var isoMinuteString: String {
        String(format: "%04d-%02d-%02dT%02d:%02d", year, month, day, hour, minute)
    }

    public var description: String { isoString }

    public static func < (lhs: LocalDateTime, rhs: LocalDateTime) -> Bool {
        if lhs.year != rhs.year { return lhs.year < rhs.year }
        if lhs.month != rhs.month { return lhs.month < rhs.month }
        if lhs.day != rhs.day { return lhs.day < rhs.day }
        if lhs.hour != rhs.hour { return lhs.hour < rhs.hour }
        if lhs.minute != rhs.minute { return lhs.minute < rhs.minute }
        return lhs.second < rhs.second
    }

    /// Wall-clock date treated as UTC instant (matches Python naive datetime subtraction).
    public var naiveUTCDate: Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal.date(from: DateComponents(
            year: year, month: month, day: day,
            hour: hour, minute: minute, second: second
        )) ?? Date(timeIntervalSince1970: 0)
    }

    /// Interprets this wall-clock datetime in the given IANA timezone identifier, returning a UTC `Date`.
    public func toInstant(timeZoneIdentifier: String?) -> Date? {
        guard let tzID = timeZoneIdentifier, !tzID.isEmpty,
              let tz = TimeZone(identifier: tzID) else {
            return nil
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        return cal.date(from: DateComponents(
            year: year, month: month, day: day,
            hour: hour, minute: minute, second: second
        ))
    }

    public func adding(minutes: Int) -> LocalDateTime {
        let base = naiveUTCDate
        let shifted = base.addingTimeInterval(TimeInterval(minutes * 60))
        return LocalDateTime(date: shifted, timeZone: TimeZone(secondsFromGMT: 0)!)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let parsed = LocalDateTime(isoString: raw) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid LocalDateTime string: \(raw)"
            )
        }
        self = parsed
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(isoString)
    }
}
