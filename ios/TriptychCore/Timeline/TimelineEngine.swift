import Foundation

private final class CoreBundleToken: Sendable {}

/// Compact, lazily loaded IATA -> city-codes lookup table extracted from `src/triptych/data/places.tsv`.
public final class IATACityIndex: Sendable {
    public static let shared = IATACityIndex()

    private let storage: LockBox<[String: Set<String>]?>
    private let resourceURL: URL?

    public init(resourceURL: URL? = nil) {
        self.storage = LockBox(nil)
        self.resourceURL = resourceURL
    }

    public init(entries: [String: Set<String>]) {
        self.storage = LockBox(entries)
        self.resourceURL = nil
    }

    private func loadIfNeeded() -> [String: Set<String>] {
        #if DEBUG
        dispatchPrecondition(condition: .notOnQueue(.main))
        #endif
        if let cached = storage.withLock({ $0 }) {
            return cached
        }
        let loaded = Self.parseTSV(url: resourceURL ?? Self.defaultResourceURL())
        return storage.withLock { existing in
            if let existing { return existing }
            existing = loaded
            return loaded
        }
    }

    private static func defaultResourceURL() -> URL? {
        let bundle = Bundle(for: CoreBundleToken.self)
        if let url = bundle.url(forResource: "iata_cities", withExtension: "tsv") {
            return url
        }
        if let url = Bundle.main.url(forResource: "iata_cities", withExtension: "tsv") {
            return url
        }
        return nil
    }

    private static func parseTSV(url: URL?) -> [String: Set<String>] {
        guard let url, let text = try? String(contentsOf: url, encoding: .utf8) else {
            return [:]
        }
        var result: [String: Set<String>] = [:]
        result.reserveCapacity(10_500)
        text.enumerateLines { line, _ in
            guard !line.isEmpty else { return }
            guard let tab = line.firstIndex(of: "\t") else { return }
            let iata = String(line[..<tab]).uppercased()
            let codesRaw = line[line.index(after: tab)...]
            var set = Set<String>()
            for code in codesRaw.split(separator: ",") {
                if !code.isEmpty {
                    set.insert(String(code).uppercased())
                }
            }
            if !iata.isEmpty, !set.isEmpty {
                result[iata] = set
            }
        }
        return result
    }

    /// Matches `src/triptych/places.py:same_city(a, b)`: unknown codes never match.
    public func sameCity(_ a: String, _ b: String) -> Bool {
        let table = loadIfNeeded()
        let keyA = a.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let keyB = b.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard let setA = table[keyA], let setB = table[keyB] else {
            return false
        }
        return !setA.isDisjoint(with: setB)
    }

    public var count: Int {
        loadIfNeeded().count
    }
}

public struct JourneyConnection: Sendable, Hashable, Identifiable {
    public let arrive: String
    public let depart: String
    public let waitSeconds: TimeInterval
    public let changes: Bool
    public let kinds: Set<ReservationKind>

    public var id: String { "\(arrive)-\(depart)-\(Int(waitSeconds))" }

    public var waitMinutes: Int {
        max(0, Int((waitSeconds / 60.0).rounded(.toNearestOrEven)))
    }

    public var waitFormatted: String {
        TimelineEngine.formatDuration(waitSeconds)
    }

    public var warning: String? {
        guard changes else { return nil }
        let noun: String
        if kinds == [.flight] {
            noun = "Airport change"
        } else if kinds == [.rail] {
            noun = "Station change"
        } else if kinds == [.ferry] {
            noun = "Port change"
        } else {
            noun = "Transfer"
        }
        return "\(noun): \(arrive) → \(depart), \(TimelineEngine.formatDuration(waitSeconds)) to make it"
    }

    public var label: String {
        changes ? "\(arrive)/\(depart)" : arrive
    }

    public var whereDescription: String {
        changes ? "changing \(arrive) → \(depart)" : "in \(arrive)"
    }

    public init(
        arrive: String,
        depart: String,
        waitSeconds: TimeInterval,
        changes: Bool,
        kinds: Set<ReservationKind>
    ) {
        self.arrive = arrive
        self.depart = depart
        self.waitSeconds = waitSeconds
        self.changes = changes
        self.kinds = kinds
    }
}

public struct Journey: Sendable, Hashable, Identifiable {
    public let legs: [Reservation]
    public let connections: [JourneyConnection]
    public let durationSeconds: TimeInterval

    public var id: String {
        "journey-" + legs.map(\.id).joined(separator: "-")
    }

    public var kind: ReservationKind {
        legs[0].kind
    }

    public var startDate: LocalDate {
        legs[0].startDate
    }

    public var summary: String {
        let kinds = Set(legs.map(\.kind))
        let noun: String
        if kinds == [.flight] {
            noun = "flights"
        } else if kinds == [.rail] {
            noun = "trains"
        } else if kinds == [.ferry] {
            noun = "ferries"
        } else {
            noun = "segments"
        }
        return "\(legs.count) \(noun)"
    }

    public var stops: [String] {
        guard let first = legs.first, let last = legs.last else { return [] }
        return [TimelineEngine.placeLabel(first.startLocation)]
            + connections.map(\.label)
            + [TimelineEngine.placeLabel(last.endLocation)]
    }

    public var durationMinutes: Int {
        max(0, Int((durationSeconds / 60.0).rounded(.toNearestOrEven)))
    }

    public var durationFormatted: String {
        TimelineEngine.formatDuration(durationSeconds)
    }

    public var hasTransferWarning: Bool {
        connections.contains { $0.changes }
    }

    public init(legs: [Reservation]) {
        self.legs = legs
        self.connections = zip(legs, legs.dropFirst()).map { a, b in
            JourneyConnection(
                arrive: TimelineEngine.placeLabel(a.endLocation),
                depart: TimelineEngine.placeLabel(b.startLocation),
                waitSeconds: TimelineEngine.layover(a, b),
                changes: TimelineEngine.placeKey(a.endLocation) != TimelineEngine.placeKey(b.startLocation),
                kinds: Set([a.kind, b.kind])
            )
        }
        if let first = legs.first, let last = legs.last, let endLocal = last.endLocal {
            self.durationSeconds = TimelineEngine.elapsed(
                start: first.startLocal, startTz: first.startTz,
                end: endLocal, endTz: last.endTz
            )
        } else {
            self.durationSeconds = 0
        }
    }
}

public struct Stay: Sendable, Hashable, Identifiable {
    public let hotel: Reservation
    public let isCheckout: Bool

    public var id: String {
        "\(hotel.id)-\(isCheckout ? "checkout" : "checkin")"
    }

    public var kind: ReservationKind { .lodging }

    public var time: LocalDateTime {
        if isCheckout, let end = hotel.endLocal {
            return end
        }
        return hotel.startLocal
    }

    public var tz: String? {
        if isCheckout {
            return TimelineEngine.nonEmpty(hotel.endTz) ?? TimelineEngine.nonEmpty(hotel.startTz)
        }
        return TimelineEngine.nonEmpty(hotel.startTz)
    }

    public var date: LocalDate {
        time.date
    }

    public var nights: Int {
        hotel.startDate.daysUntil(hotel.endDate)
    }

    public init(hotel: Reservation, isCheckout: Bool = false) {
        self.hotel = hotel
        self.isCheckout = isCheckout
    }
}

public enum TimelineItem: Sendable, Hashable, Identifiable {
    case reservation(Reservation)
    case journey(Journey)
    case stay(Stay)

    public var id: String {
        switch self {
        case .reservation(let r): return "res-\(r.id)"
        case .journey(let j): return j.id
        case .stay(let s): return s.id
        }
    }

    public var kind: ReservationKind {
        switch self {
        case .reservation(let r): return r.kind
        case .journey(let j): return j.kind
        case .stay(let s): return s.kind
        }
    }

    public var displayTime: LocalDateTime {
        switch self {
        case .reservation(let r): return r.startLocal
        case .journey(let j): return j.legs[0].startLocal
        case .stay(let s): return s.time
        }
    }

    public var displayTz: String? {
        switch self {
        case .reservation(let r): return r.startTz
        case .journey(let j): return j.legs[0].startTz
        case .stay(let s): return s.tz
        }
    }
}

public struct TimelineDay: Sendable, Hashable, Identifiable {
    public let date: LocalDate
    public let items: [TimelineItem]

    public var id: LocalDate { date }

    public init(date: LocalDate, items: [TimelineItem]) {
        self.date = date
        self.items = items
    }
}

/// Faithful Swift port of `src/triptych/journeys.py`.
/// Runs off `@MainActor` and enforces `dispatchPrecondition(.notOnQueue(.main))` in DEBUG builds.
public final class TimelineEngine: Sendable {
    public static let shared = TimelineEngine()
    public static let maxLayoverSeconds: TimeInterval = 24 * 60 * 60

    private let iataCities: IATACityIndex
    private let perfMonitor: PerfMonitor

    public init(iataCities: IATACityIndex = .shared, perfMonitor: PerfMonitor = .shared) {
        self.iataCities = iataCities
        self.perfMonitor = perfMonitor
    }

    /// Asynchronously builds timeline days off the main thread for SwiftUI views.
    public func buildAsync(reservations: [Reservation]) async -> [TimelineDay] {
        await Task.detached(priority: .userInitiated) { [self] in
            self.build(reservations: reservations)
        }.value
    }

    /// Synchronously builds timeline days. Must be called off the main thread.
    public func build(reservations: [Reservation]) -> [TimelineDay] {
        #if DEBUG
        dispatchPrecondition(condition: .notOnQueue(.main))
        #endif
        return perfMonitor.measure(.timelineBuild, detail: "\(reservations.count) reservations") {
            let ordered = reservations.enumerated()
                .sorted { lhs, rhs in
                    if lhs.element.startLocal != rhs.element.startLocal {
                        return lhs.element.startLocal < rhs.element.startLocal
                    }
                    return lhs.offset < rhs.offset
                }
                .map(\.element)

            let lodging = ordered.filter { $0.kind == .lodging }
            let transport = ordered.filter { $0.kind.isTransport }
            let zones = Self.computeZones(ordered)

            var chains: [String: [Reservation]] = [:]
            var current: [Reservation] = []
            var currentFirstID: String?
            for r in transport {
                if let last = current.last, let firstID = currentFirstID, connects(last, r, lodging: lodging) {
                    current.append(r)
                    chains[firstID] = current
                } else {
                    current = [r]
                    currentFirstID = r.id
                    chains[r.id] = current
                }
            }

            var startInstants: [String: Date] = [:]
            var endInstants: [String: Date] = [:]
            startInstants.reserveCapacity(ordered.count)
            endInstants.reserveCapacity(ordered.count)
            var tzCache: [String: TimeZone] = [:]
            var cal = Calendar(identifier: .gregorian)
            func cachedInstant(_ t: LocalDateTime, tz: String?) -> Date {
                guard let tzID = tz, !tzID.isEmpty else { return t.naiveUTCDate }
                let zone: TimeZone
                if let cached = tzCache[tzID] {
                    zone = cached
                } else if let resolved = TimeZone(identifier: tzID) {
                    tzCache[tzID] = resolved
                    zone = resolved
                } else {
                    return t.naiveUTCDate
                }
                cal.timeZone = zone
                return cal.date(from: DateComponents(
                    year: t.year, month: t.month, day: t.day,
                    hour: t.hour, minute: t.minute, second: t.second
                )) ?? t.naiveUTCDate
            }
            for r in ordered {
                let z = zones[r.id]
                startInstants[r.id] = cachedInstant(r.startLocal, tz: z?.0)
                if let endLocal = r.endLocal {
                    endInstants[r.id] = cachedInstant(endLocal, tz: z?.1)
                }
            }

            // Index transport legs by startDate and endDate for O(1) hotel check-in/out lookup.
            var transportByStartDate: [LocalDate: [Reservation]] = [:]
            var transportByStartOrEndDate: [LocalDate: [Reservation]] = [:]
            for t in transport {
                transportByStartDate[t.startDate, default: []].append(t)
                if let tEnd = t.endLocal {
                    transportByStartOrEndDate[t.startDate, default: []].append(t)
                    if tEnd.date != t.startDate {
                        transportByStartOrEndDate[tEnd.date, default: []].append(t)
                    }
                }
            }

            func starts(_ r: Reservation) -> Date {
                startInstants[r.id] ?? Self.instant(r.startLocal, tz: zones[r.id]?.0)
            }

            func ends(_ r: Reservation) -> Date {
                endInstants[r.id] ?? Self.instant(r.endLocal ?? r.startLocal, tz: zones[r.id]?.1)
            }

            func checkInTime(_ stay: Stay) -> Date {
                var latest = starts(stay.hotel)
                if let candidates = transportByStartOrEndDate[stay.date] {
                    for t in candidates where !Self.leaves(hotel: stay.hotel, transport: t) {
                        let arrival = ends(t)
                        if arrival > latest { latest = arrival }
                    }
                }
                return latest
            }

            func checkOutTime(_ stay: Stay) -> Date {
                var earliest = ends(stay.hotel)
                if let candidates = transportByStartDate[stay.date] {
                    for t in candidates where Self.maybeIn(hotel: stay.hotel, city: Self.cityOf(t.startLocation)) {
                        let dep = starts(t)
                        if dep < earliest { earliest = dep }
                    }
                }
                return earliest
            }

            var inJourney = Set<String>()
            for legs in chains.values where legs.count > 1 {
                for leg in legs {
                    inJourney.insert(leg.id)
                }
            }

            struct Entry {
                let day: LocalDate
                let effectiveTime: Date
                let tieBreak: Int
                let order: Int
                let item: TimelineItem
            }

            var entries: [Entry] = []
            entries.reserveCapacity(ordered.count + lodging.count)

            for r in ordered {
                if let legs = chains[r.id], legs.count > 1 {
                    entries.append(Entry(
                        day: r.startDate,
                        effectiveTime: starts(r),
                        tieBreak: 0,
                        order: entries.count,
                        item: .journey(Journey(legs: legs))
                    ))
                } else if inJourney.contains(r.id) {
                    continue
                } else if r.kind == .lodging {
                    let stay = Stay(hotel: r, isCheckout: false)
                    entries.append(Entry(
                        day: stay.date,
                        effectiveTime: checkInTime(stay),
                        tieBreak: 1,
                        order: entries.count,
                        item: .stay(stay)
                    ))
                    if r.endLocal != nil && r.endDate > r.startDate {
                        let leave = Stay(hotel: r, isCheckout: true)
                        entries.append(Entry(
                            day: leave.date,
                            effectiveTime: checkOutTime(leave),
                            tieBreak: -1,
                            order: entries.count,
                            item: .stay(leave)
                        ))
                    }
                } else {
                    entries.append(Entry(
                        day: r.startDate,
                        effectiveTime: starts(r),
                        tieBreak: 0,
                        order: entries.count,
                        item: .reservation(r)
                    ))
                }
            }

            entries.sort { a, b in
                if a.day != b.day { return a.day < b.day }
                if a.effectiveTime != b.effectiveTime { return a.effectiveTime < b.effectiveTime }
                if a.tieBreak != b.tieBreak { return a.tieBreak < b.tieBreak }
                return a.order < b.order
            }

            var days: [TimelineDay] = []
            var currentDay: LocalDate?
            var currentItems: [TimelineItem] = []

            for entry in entries {
                if currentDay == entry.day {
                    currentItems.append(entry.item)
                } else {
                    if let d = currentDay {
                        days.append(TimelineDay(date: d, items: currentItems))
                    }
                    currentDay = entry.day
                    currentItems = [entry.item]
                }
            }
            if let d = currentDay {
                days.append(TimelineDay(date: d, items: currentItems))
            }
            return days
        }
    }

    // MARK: - Connection & Location Helpers

    public func samePlace(_ a: Reservation, _ b: Reservation) -> Bool {
        guard let here = Self.placeKey(a.endLocation),
              let nextStart = Self.placeKey(b.startLocation) else {
            return false
        }
        if here == nextStart {
            return true
        }
        if let arriveCode = Self.iataOf(a.endLocation), let departCode = Self.iataOf(b.startLocation) {
            return iataCities.sameCity(arriveCode, departCode)
        }
        let arriveCity = Self.cityOf(a.endLocation) ?? Self.collapseCasefold(a.city)
        let departCity = Self.cityOf(b.startLocation)
        return Self.startsWithCity(b.startLocation, city: arriveCity)
            || Self.startsWithCity(a.endLocation, city: departCity)
    }

    public func connects(_ a: Reservation, _ b: Reservation, lodging: [Reservation]) -> Bool {
        guard let aEnd = a.endLocal, b.endLocal != nil else { return false }
        guard samePlace(a, b) else { return false }
        let wait = Self.layover(a, b)
        guard wait >= 0 && wait < Self.maxLayoverSeconds else { return false }
        let here = Self.nonEmpty(a.city) ?? Self.cityOf(a.endLocation)
        for h in lodging {
            if aEnd <= h.startLocal && h.startLocal < b.startLocal && Self.maybeIn(hotel: h, city: here) {
                return false
            }
        }
        return true
    }

    public static func placeKey(_ location: String?) -> String? {
        guard let location, !location.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        if let code = iataOf(location) {
            return code
        }
        return collapseCasefold(location)
    }

    private static func trimTrailingWhitespace(_ s: String) -> Substring {
        var end = s.endIndex
        while end > s.startIndex {
            let prev = s.index(before: end)
            if s[prev].isWhitespace {
                end = prev
            } else {
                break
            }
        }
        return s[..<end]
    }

    public static func iataOf(_ location: String?) -> String? {
        guard let location else { return nil }
        let trimmed = trimTrailingWhitespace(location)
        guard trimmed.count >= 5, trimmed.last == ")" else { return nil }
        let openIdx = trimmed.index(trimmed.endIndex, offsetBy: -5)
        guard trimmed[openIdx] == "(" else { return nil }
        let codeStart = trimmed.index(after: openIdx)
        let codeEnd = trimmed.index(before: trimmed.endIndex)
        let code = trimmed[codeStart..<codeEnd]
        guard code.count == 3, code.allSatisfy({ $0 >= "A" && $0 <= "Z" }) else { return nil }
        return String(code)
    }

    public static func cityOf(_ location: String?) -> String? {
        guard let location else { return nil }
        let trimmed = trimTrailingWhitespace(location)
        guard trimmed.count >= 5, trimmed.last == ")" else { return nil }
        let openIdx = trimmed.index(trimmed.endIndex, offsetBy: -5)
        guard trimmed[openIdx] == "(" else { return nil }
        let codeStart = trimmed.index(after: openIdx)
        let codeEnd = trimmed.index(before: trimmed.endIndex)
        let code = trimmed[codeStart..<codeEnd]
        guard code.count == 3, code.allSatisfy({ $0 >= "A" && $0 <= "Z" }) else { return nil }
        return collapseCasefold(String(trimmed[..<openIdx]))
    }

    public static func placeLabel(_ location: String?) -> String {
        guard let location, !location.isEmpty else { return "?" }
        if let code = iataOf(location) {
            return code
        }
        return location
    }

    public static func elapsed(
        start: LocalDateTime,
        startTz: String?,
        end: LocalDateTime,
        endTz: String?
    ) -> TimeInterval {
        if let a = start.toInstant(timeZoneIdentifier: startTz),
           let b = end.toInstant(timeZoneIdentifier: endTz) {
            return b.timeIntervalSince(a)
        }
        return end.naiveUTCDate.timeIntervalSince(start.naiveUTCDate)
    }

    public static func layover(_ a: Reservation, _ b: Reservation) -> TimeInterval {
        guard let aEnd = a.endLocal else { return 0 }
        return elapsed(start: aEnd, startTz: a.endTz, end: b.startLocal, endTz: b.startTz)
    }

    public static func instant(_ t: LocalDateTime, tz: String?) -> Date {
        if let aware = t.toInstant(timeZoneIdentifier: tz) {
            return aware
        }
        return t.naiveUTCDate
    }

    private static let fixedZoneAbbreviations: [String: String] = [
        "Asia/Tokyo": "JST",
        "Asia/Seoul": "KST",
        "Asia/Hong_Kong": "HKT",
        "Asia/Singapore": "SGT",
        "Asia/Kolkata": "IST",
        "Asia/Calcutta": "IST",
        "UTC": "UTC",
        "Etc/UTC": "UTC",
        "GMT": "GMT",
        "Etc/GMT": "GMT",
    ]

    /// Formats the timezone abbreviation for `tz` at wall-clock `t`, completely independent of
    /// `TimeZone.current` and `Locale.current` (e.g., `GMT`/`BST` for `Europe/London`, `JST` for
    /// `Asia/Tokyo`, `EST`/`EDT` for `America/New_York`, `WET`/`WEST` for `Europe/Lisbon`).
    public static func tzAbbreviation(_ t: LocalDateTime, tz: String?) -> String {
        guard let tzID = nonEmpty(tz),
              let zone = TimeZone(identifier: tzID),
              let date = t.toInstant(timeZoneIdentifier: tzID) else {
            return ""
        }
        if let fixed = fixedZoneAbbreviations[zone.identifier] ?? fixedZoneAbbreviations[tzID] {
            return fixed
        }
        let isDST = zone.isDaylightSavingTime(for: date)
        let style: TimeZone.NameStyle = isDST ? .shortDaylightSaving : .shortStandard

        let usName = zone.localizedName(for: style, locale: Locale(identifier: "en_US"))
        if let usName, !usName.hasPrefix("GMT") {
            return usName
        }
        let gbName = zone.localizedName(for: style, locale: Locale(identifier: "en_GB"))
        if let gbName, !gbName.hasPrefix("GMT") {
            return gbName
        }
        let fallback = usName ?? gbName ?? zone.abbreviation(for: date) ?? ""
        if fallback == "GMT+0" || fallback == "GMT-0" {
            return "GMT"
        }
        return fallback
    }

    public static func formatDuration(_ seconds: TimeInterval) -> String {
        let totalMinutes = max(0, Int((seconds / 60.0).rounded(.toNearestOrEven)))
        let days = totalMinutes / (24 * 60)
        let remAfterDays = totalMinutes % (24 * 60)
        let hours = remAfterDays / 60
        let minutes = remAfterDays % 60
        if days > 0 {
            return "\(days)d \(hours)h"
        }
        if hours > 0 {
            return String(format: "%dh %02dm", hours, minutes)
        }
        return "\(minutes)m"
    }

    // MARK: - Internal Helpers

    static func nonEmpty(_ s: String?) -> String? {
        guard let s, !s.isEmpty else { return nil }
        return s
    }

    private static func collapseCasefold(_ s: String?) -> String? {
        guard let s else { return nil }
        let words = s.lowercased().split(whereSeparator: { $0.isWhitespace })
        guard !words.isEmpty else { return nil }
        return words.joined(separator: " ")
    }

    private static func startsWithCity(_ location: String?, city: String?) -> Bool {
        guard let location, let city, !location.isEmpty, !city.isEmpty else {
            return false
        }
        let words = location.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let cityWords = city.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !cityWords.isEmpty, words.count >= cityWords.count else { return false }
        return Array(words.prefix(cityWords.count)) == cityWords
    }

    private static func computeZones(_ ordered: [Reservation]) -> [String: (String?, String?)] {
        var here: String?
        var zones: [String: (String?, String?)] = [:]
        zones.reserveCapacity(ordered.count)
        for r in ordered {
            let start = nonEmpty(r.startTz) ?? here
            let end = nonEmpty(r.endTz) ?? (!r.kind.isTransport ? start : nil) ?? here
            zones[r.id] = (start, end)
            here = nonEmpty(r.endTz) ?? nonEmpty(r.startTz) ?? here
        }
        return zones
    }

    private static func maybeIn(hotel: Reservation, city: String?) -> Bool {
        guard let hotelCity = collapseCasefold(hotel.city),
              let targetCity = collapseCasefold(city) else {
            return true
        }
        return hotelCity == targetCity
    }

    private static func leaves(hotel: Reservation, transport: Reservation) -> Bool {
        guard let city = collapseCasefold(hotel.city) else { return false }
        return cityOf(transport.startLocation) == city || startsWithCity(transport.startLocation, city: city)
    }
}
