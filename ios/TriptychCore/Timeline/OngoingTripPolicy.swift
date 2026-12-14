import Foundation

/// Policy governing smart ongoing-trip resume and scroll-to-today targeting.
public enum OngoingTripPolicy {
    /// Determines the active local timezone for a trip at `now`, falling back to `deviceTimeZone`.
    public static func activeTimeZone(
        for trip: Trip,
        now: Date = Date(),
        deviceTimeZone: TimeZone = .current
    ) -> TimeZone {
        let ordered = trip.reservations.sorted { $0.startLocal < $1.startLocal }
        var latestStartedTZ: TimeZone?
        var firstKnownTZ: TimeZone?

        for r in ordered {
            let startZone = r.startTz.flatMap(TimeZone.init(identifier:))
            let endZone = r.endTz.flatMap(TimeZone.init(identifier:))
            if firstKnownTZ == nil {
                firstKnownTZ = startZone ?? endZone
            }
            let startInstant = r.startLocal.toInstant(timeZoneIdentifier: r.startTz) ?? r.startLocal.naiveUTCDate
            let endInstant = (r.endLocal ?? r.startLocal).toInstant(timeZoneIdentifier: r.endTz ?? r.startTz)
                ?? (r.endLocal ?? r.startLocal).naiveUTCDate

            if startInstant <= now && now <= endInstant {
                if let z = endZone ?? startZone {
                    return z
                }
            }
            if startInstant <= now {
                if let z = endZone ?? startZone {
                    latestStartedTZ = z
                }
            }
        }
        return latestStartedTZ ?? firstKnownTZ ?? deviceTimeZone
    }

    /// Returns today's calendar date evaluated in the trip's active local timezone (or device timezone).
    public static func today(
        for trip: Trip,
        now: Date = Date(),
        deviceTimeZone: TimeZone = .current
    ) -> LocalDate {
        let tz = activeTimeZone(for: trip, now: now, deviceTimeZone: deviceTimeZone)
        return LocalDate(date: now, timeZone: tz)
    }

    /// A trip is ongoing when `start_date <= today <= end_date` in its active local timezone.
    public static func isOngoing(
        trip: Trip,
        summary: TripSummary? = nil,
        now: Date = Date(),
        deviceTimeZone: TimeZone = .current
    ) -> Bool {
        guard !trip.reservations.isEmpty || summary != nil else { return false }
        let s = summary ?? trip.computedSummary(fallbackDate: today(for: trip, now: now, deviceTimeZone: deviceTimeZone))
        let currentDay = today(for: trip, now: now, deviceTimeZone: deviceTimeZone)
        return s.startDate <= currentDay && currentDay <= s.endDate
    }

    /// Evaluates whether the app should automatically reopen `lastViewedTripId` on launch.
    public static func tripToAutoReopen(
        lastViewedTripId: String?,
        trips: [TripEnvelope],
        now: Date = Date(),
        deviceTimeZone: TimeZone = .current
    ) -> TripEnvelope? {
        guard let lastViewedTripId,
              let envelope = trips.first(where: { $0.trip.id == lastViewedTripId }) else {
            return nil
        }
        guard isOngoing(trip: envelope.trip, summary: envelope.summary, now: now, deviceTimeZone: deviceTimeZone) else {
            return nil
        }
        return envelope
    }

    /// Picks the day ID to scroll to inside an ongoing trip: today if present, else the first day >= today
    /// (for gap days), else the last day of the trip if all entries precede today.
    public static func scrollTargetDay(
        days: [TimelineDay],
        trip: Trip,
        now: Date = Date(),
        deviceTimeZone: TimeZone = .current
    ) -> LocalDate? {
        guard !days.isEmpty else { return nil }
        let currentDay = today(for: trip, now: now, deviceTimeZone: deviceTimeZone)
        if days.contains(where: { $0.date == currentDay }) {
            return currentDay
        }
        if let upcoming = days.first(where: { $0.date >= currentDay }) {
            return upcoming.date
        }
        return days.last?.date
    }
}
