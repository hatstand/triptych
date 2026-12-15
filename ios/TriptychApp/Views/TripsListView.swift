import SwiftUI
import TriptychCore

/// Home screen showing Alerts, Upcoming trips (featured hero + compact list),
/// Shared with you (pending invites + shared trips), and Past trips.
public struct TripsListView: View {
    @Bindable public var model: AppModel
    @State private var searchText: String = ""

    public init(model: AppModel) {
        self.model = model
    }

    private var today: LocalDate {
        LocalDate(date: model.store.dateProvider.now, timeZone: model.store.dateProvider.timeZone)
    }

    private struct ReservationSearchMatch: Identifiable {
        let reservation: Reservation
        let matchedSnippet: String?

        var id: String { reservation.id }
    }

    private var normalizedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func matchingReservations(in env: TripEnvelope, query q: String) -> [ReservationSearchMatch] {
        guard !q.isEmpty else { return [] }
        let sorted = env.trip.reservations.sorted { $0.startLocal < $1.startLocal }
        return sorted.compactMap { r in
            if r.title.lowercased().contains(q) {
                let context = [r.provider, r.city].compactMap { v -> String? in
                    guard let v, !v.isEmpty, v != r.title else { return nil }
                    return v
                }.first
                return ReservationSearchMatch(reservation: r, matchedSnippet: context)
            }
            if let code = r.confirmationCode, code.lowercased().contains(q) {
                return ReservationSearchMatch(reservation: r, matchedSnippet: "Confirmation: \(code)")
            }
            if let svc = r.serviceNumber, svc.lowercased().contains(q) {
                return ReservationSearchMatch(reservation: r, matchedSnippet: "\(r.serviceLabel): \(svc)")
            }
            if let provider = r.provider, provider.lowercased().contains(q) {
                return ReservationSearchMatch(reservation: r, matchedSnippet: provider)
            }
            if let startLoc = r.startLocation, startLoc.lowercased().contains(q) {
                let route = [startLoc, r.endLocation].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " → ")
                return ReservationSearchMatch(reservation: r, matchedSnippet: route)
            }
            if let endLoc = r.endLocation, endLoc.lowercased().contains(q) {
                let route = [r.startLocation, endLoc].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " → ")
                return ReservationSearchMatch(reservation: r, matchedSnippet: route)
            }
            if let city = r.city, city.lowercased().contains(q) {
                return ReservationSearchMatch(reservation: r, matchedSnippet: city)
            }
            if let address = r.address, address.lowercased().contains(q) {
                return ReservationSearchMatch(reservation: r, matchedSnippet: address)
            }
            if let seat = r.seat, seat.lowercased().contains(q) {
                return ReservationSearchMatch(reservation: r, matchedSnippet: "Seat \(seat)")
            }
            if let traveler = r.travelers.first(where: { $0.lowercased().contains(q) }) {
                return ReservationSearchMatch(reservation: r, matchedSnippet: "Traveler: \(traveler)")
            }
            if let notes = r.notes, notes.lowercased().contains(q) {
                return ReservationSearchMatch(reservation: r, matchedSnippet: notes)
            }
            return nil
        }
    }

    private var filteredTrips: [TripEnvelope] {
        let q = normalizedQuery
        guard !q.isEmpty else { return model.store.trips }
        return model.store.trips.filter { env in
            env.trip.name.lowercased().contains(q)
                || (env.trip.destination?.lowercased().contains(q) ?? false)
                || (env.sharedBy?.lowercased().contains(q) ?? false)
                || !matchingReservations(in: env, query: q).isEmpty
        }
    }

    private var ownedTrips: [TripEnvelope] {
        filteredTrips.filter { $0.sharedBy == nil }
    }

    private var sharedTrips: [TripEnvelope] {
        filteredTrips
            .filter { $0.sharedBy != nil }
            .sorted { $0.summary.startDate < $1.summary.startDate }
    }

    private var upcomingOwnedTrips: [TripEnvelope] {
        ownedTrips
            .filter { $0.summary.endDate >= today }
            .sorted { $0.summary.startDate < $1.summary.startDate }
    }

    private var pastOwnedTrips: [TripEnvelope] {
        ownedTrips
            .filter { $0.summary.endDate < today }
            .sorted { $0.summary.startDate > $1.summary.startDate }
    }

    private var filteredInvites: [TripInvite] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return model.store.invites }
        return model.store.invites.filter {
            $0.tripName.lowercased().contains(q) || ($0.invitedBy?.lowercased().contains(q) ?? false)
        }
    }

    public var body: some View {
        ZStack {
            TriptychTheme.bg.ignoresSafeArea()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    syncStatusBanner

                    if !model.store.notifications.isEmpty && searchText.isEmpty {
                        alertsCard
                    }

                    upcomingSection

                    if !filteredInvites.isEmpty || !sharedTrips.isEmpty {
                        sharedSection
                    }

                    if !pastOwnedTrips.isEmpty {
                        pastSection
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 32)
            }
            .accessibilityIdentifier("trips.scrollView")
            .refreshable {
                await model.store.syncNow()
            }
        }
        .searchable(text: $searchText, prompt: "Search trips, cities, bookings")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                HStack(spacing: 8) {
                    BrandMarkView(size: 24)
                    Text("Triptych")
                        .font(TriptychTheme.Typography.brandName)
                        .tracking(0.3)
                        .foregroundStyle(TriptychTheme.ink)
                        .fixedSize()
                }
                .fixedSize()
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Triptych")
                .accessibilityIdentifier("trips.brandHeader")
            }
            .sharedBackgroundVisibility(.hidden)

            ToolbarItemGroup(placement: .topBarTrailing) {
                if shouldShowSyncPill {
                    Button {
                        model.activeSheet = .syncIssues
                    } label: {
                        syncToolbarPill
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("trips.syncStatusPill")
                }

                Button {
                    model.activeSheet = .inbox
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "tray")
                            .font(.system(size: 16, weight: .medium))
                        if model.store.activeInboxCount > 0 {
                            Text("\(model.store.activeInboxCount)")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(TriptychTheme.accent, in: Capsule())
                                .offset(x: 8, y: -6)
                        }
                    }
                }
                .accessibilityLabel("Inbox")
                .accessibilityIdentifier("trips.inboxButton")

                Button {
                    model.activeSheet = .addPlans
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                }
                .accessibilityLabel("Add Plans")
                .accessibilityIdentifier("trips.addPlansButton")

                Button {
                    model.activeSheet = .account
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 16, weight: .medium))
                }
                .accessibilityLabel("Settings")
                .accessibilityIdentifier("trips.settingsButton")
            }
        }
    }

    // MARK: - Sync Status Pill & Banner

    private var shouldShowSyncPill: Bool {
        let s = model.store.syncStatus
        return !s.isOnline || s.isSyncing || s.totalPendingCount > 0 || s.totalFailedCount > 0
    }

    private var syncToolbarPill: some View {
        let s = model.store.syncStatus
        let (icon, label, fg, bg): (String, String?, Color, Color) = {
            if s.totalFailedCount > 0 {
                return ("exclamationmark.triangle.fill", "\(s.totalFailedCount)", TriptychTheme.badgeFailedFg, TriptychTheme.badgeFailedBg)
            }
            if s.isSyncing {
                return ("arrow.triangle.2.circlepath", nil, TriptychTheme.link, TriptychTheme.tint)
            }
            if !s.isOnline && s.totalPendingCount > 0 {
                return ("wifi.slash", "\(s.totalPendingCount)", TriptychTheme.warningFg, TriptychTheme.warningBg)
            }
            if !s.isOnline {
                return ("wifi.slash", nil, TriptychTheme.muted, TriptychTheme.badgeNeutralBg)
            }
            return ("arrow.up.circle.fill", "\(s.totalPendingCount)", TriptychTheme.link, TriptychTheme.tint)
        }()

        return HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
            if let label {
                Text(label)
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .fixedSize()
            }
        }
        .foregroundStyle(fg)
        .padding(.horizontal, label == nil ? 7 : 8)
        .padding(.vertical, 4)
        .background(bg, in: Capsule())
        .fixedSize()
        .accessibilityLabel(s.totalFailedCount > 0 ? "\(s.totalFailedCount) failed sync" : (!s.isOnline ? "Offline" : "\(s.totalPendingCount) pending"))
    }

    @ViewBuilder
    private var syncStatusBanner: some View {
        let s = model.store.syncStatus
        if s.totalFailedCount > 0 {
            Button {
                model.activeSheet = .syncIssues
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(TriptychTheme.danger)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Couldn't sync \(s.totalFailedCount) \(s.totalFailedCount == 1 ? "change" : "changes")")
                            .font(TriptychTheme.Typography.bodyBold)
                            .foregroundStyle(TriptychTheme.ink)
                        Text("Tap to review, retry, or discard")
                            .font(TriptychTheme.Typography.small)
                            .foregroundStyle(TriptychTheme.muted)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(TriptychTheme.muted)
                }
                .triptychCard(accentBorder: TriptychTheme.danger, paddingV: 11)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("trips.failedSyncBanner")
        } else if !s.isOnline || s.totalPendingCount > 0 {
            Button {
                model.activeSheet = .syncIssues
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: !s.isOnline ? "wifi.slash" : "arrow.up.circle")
                        .foregroundStyle(!s.isOnline ? TriptychTheme.warningFg : TriptychTheme.link)
                    VStack(alignment: .leading, spacing: 2) {
                        if !s.isOnline && s.totalPendingCount > 0 {
                            Text("Offline · \(s.totalPendingCount) pending \(s.totalPendingCount == 1 ? "change" : "changes")")
                                .font(TriptychTheme.Typography.bodyBold)
                                .foregroundStyle(TriptychTheme.ink)
                            Text("Saved locally and will sync automatically when back online.")
                                .font(TriptychTheme.Typography.small)
                                .foregroundStyle(TriptychTheme.muted)
                        } else if !s.isOnline {
                            Text("Offline mode")
                                .font(TriptychTheme.Typography.bodyBold)
                                .foregroundStyle(TriptychTheme.ink)
                            Text("All trips and itineraries are available offline. Edits queue automatically.")
                                .font(TriptychTheme.Typography.small)
                                .foregroundStyle(TriptychTheme.muted)
                        } else {
                            Text("\(s.totalPendingCount) pending \(s.totalPendingCount == 1 ? "change" : "changes") syncing")
                                .font(TriptychTheme.Typography.bodyBold)
                                .foregroundStyle(TriptychTheme.ink)
                        }
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(TriptychTheme.muted)
                }
                .triptychCard(accentBorder: !s.isOnline ? TriptychTheme.attention : TriptychTheme.accent, paddingV: 11)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("trips.offlineSyncBanner")
        }
    }

    // MARK: - Alerts Card

    private var alertsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Alerts", systemImage: "bell.badge")
                    .font(TriptychTheme.Typography.sectionTitle)
                    .foregroundStyle(TriptychTheme.ink)
                Spacer()
                Button("Dismiss all") {
                    let latest = model.store.notifications.map(\.at).max()
                    Task {
                        do {
                            try await model.store.dismissNotifications(upTo: latest)
                        } catch {
                            model.showToast(error.localizedDescription, isError: true)
                        }
                    }
                }
                .font(TriptychTheme.Typography.small.weight(.semibold))
                .foregroundStyle(TriptychTheme.link)
                .accessibilityIdentifier("trips.alerts.dismissAll")
            }

            VStack(alignment: .leading, spacing: 8) {
                ForEach(model.store.notifications) { notification in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(TriptychFormatters.alertTimestamp(notification.at, timeZone: model.store.dateProvider.timeZone))
                            .font(TriptychTheme.Typography.small)
                            .foregroundStyle(TriptychTheme.muted)
                            .monospacedDigit()
                        if let tripId = notification.tripId {
                            Button {
                                model.openTrip(tripId)
                            } label: {
                                Text(notification.text)
                                    .font(TriptychTheme.Typography.body)
                                    .foregroundStyle(TriptychTheme.link)
                                    .multilineTextAlignment(.leading)
                            }
                            .buttonStyle(.plain)
                        } else {
                            Text(notification.text)
                                .font(TriptychTheme.Typography.body)
                                .foregroundStyle(TriptychTheme.ink)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .triptychCard(accentBorder: TriptychTheme.attention)
        .accessibilityIdentifier("trips.alertsCard")
    }

    // MARK: - Upcoming Section

    private var upcomingSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Upcoming trips")
                .font(TriptychTheme.Typography.sectionTitle)
                .foregroundStyle(TriptychTheme.ink)

            if let featured = upcomingOwnedTrips.first {
                featuredTripCard(featured)

                if upcomingOwnedTrips.count > 1 {
                    ForEach(upcomingOwnedTrips.dropFirst()) { env in
                        compactTripCard(env)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Text(searchText.isEmpty
                         ? "No upcoming trips yet. Forward a confirmation email or tap + to add plans."
                         : "No trips match \"\(searchText)\".")
                        .font(TriptychTheme.Typography.body)
                        .foregroundStyle(TriptychTheme.muted)
                    if searchText.isEmpty {
                        Button {
                            model.activeSheet = .addPlans
                        } label: {
                            Label("Add plans", systemImage: "plus")
                        }
                        .buttonStyle(TriptychPrimaryButtonStyle())
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .triptychCard()
            }
        }
    }

    // MARK: - Shared Section

    private var sharedSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Shared with you")
                .font(TriptychTheme.Typography.sectionTitle)
                .foregroundStyle(TriptychTheme.ink)

            ForEach(filteredInvites) { invite in
                inviteCard(invite)
            }

            ForEach(sharedTrips) { env in
                compactTripCard(env)
            }
        }
    }

    private func inviteCard(_ invite: TripInvite) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(invite.tripName)
                    .font(TriptychTheme.Typography.tripCardName)
                    .foregroundStyle(TriptychTheme.ink)
                Text("\(invite.invitedBy ?? "Someone") invited you to \(invite.role == .edit ? "edit" : "see") this trip")
                    .font(TriptychTheme.Typography.small)
                    .foregroundStyle(TriptychTheme.muted)
            }

            HStack(spacing: 10) {
                Button("Accept") {
                    Task {
                        do {
                            try await model.store.acceptInvite(tripId: invite.tripId)
                            model.showToast("Accepted invite to \(invite.tripName)")
                        } catch {
                            model.showToast(error.localizedDescription, isError: true)
                        }
                    }
                }
                .buttonStyle(TriptychPrimaryButtonStyle())
                .accessibilityIdentifier("invite.accept.\(invite.tripId)")

                Button("Decline") {
                    Task {
                        do {
                            try await model.store.declineInvite(tripId: invite.tripId)
                            model.showToast("Declined invite")
                        } catch {
                            model.showToast(error.localizedDescription, isError: true)
                        }
                    }
                }
                .buttonStyle(TriptychSecondaryButtonStyle())
                .accessibilityIdentifier("invite.decline.\(invite.tripId)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .triptychCard(accentBorder: TriptychTheme.accent)
        .accessibilityIdentifier("invite.card.\(invite.tripId)")
    }

    // MARK: - Past Section

    private var pastSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Past trips")
                .font(TriptychTheme.Typography.sectionTitle)
                .foregroundStyle(TriptychTheme.ink)

            ForEach(pastOwnedTrips) { env in
                compactTripCard(env)
            }
        }
    }

    // MARK: - Trip Cards

    private func featuredTripCard(_ env: TripEnvelope) -> some View {
        let isOngoing = OngoingTripPolicy.isOngoing(trip: env.trip, summary: env.summary)
        let daysUntil = today.daysUntil(env.summary.startDate)
        let badgeText = isOngoing ? "Under way" : (daysUntil == 1 ? "Next · tomorrow" : "Next · in \(max(0, daysUntil)) days")
        let matches = matchingReservations(in: env, query: normalizedQuery)

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                let singleTarget = (!normalizedQuery.isEmpty && matches.count == 1 && !env.trip.name.lowercased().contains(normalizedQuery))
                    ? matches[0].reservation.id
                    : nil
                model.openTrip(env.trip.id, scrollToToday: isOngoing, targetReservationId: singleTarget)
            } label: {
                VStack(alignment: .leading, spacing: 0) {
                    if let photo = env.trip.photo ?? env.summary.photo {
                        TripPhotoView(
                            store: model.store,
                            tripId: env.trip.id,
                            photo: photo,
                            sizeVariant: .card,
                            frameAspect: 2.5,
                            maxPixelSize: 960,
                            cornerRadius: 0
                        )
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            StatusBadge(
                                text: badgeText,
                                background: TriptychTheme.tint,
                                foreground: TriptychTheme.link
                            )
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(TriptychTheme.muted)
                        }

                        Text(env.trip.name)
                            .font(.system(size: 21, weight: .bold))
                            .foregroundStyle(TriptychTheme.ink)
                            .multilineTextAlignment(.leading)

                        Text(TriptychFormatters.dateRange(startISO: env.summary.startDate.isoString, endISO: env.summary.endDate.isoString))
                            .font(TriptychTheme.Typography.facts.weight(.medium))
                            .foregroundStyle(TriptychTheme.ink.opacity(0.85))

                        HStack(spacing: 6) {
                            if let destination = env.trip.destination, !destination.isEmpty {
                                Text(destination)
                                Text("·")
                            }
                            Text("\(env.summary.reservationCount) \(env.summary.reservationCount == 1 ? "item" : "items")")
                        }
                        .font(TriptychTheme.Typography.small)
                        .foregroundStyle(TriptychTheme.muted)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("trip.card.\(env.trip.id)")

            if !matches.isEmpty {
                searchMatchesList(tripId: env.trip.id, matches: matches)
            }
        }
        .background(TriptychTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: TriptychTheme.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: TriptychTheme.cardRadius, style: .continuous)
                .strokeBorder(isOngoing ? TriptychTheme.accent.opacity(0.55) : TriptychTheme.line, lineWidth: isOngoing ? 1.5 : 1)
        }
    }

    private func compactTripCard(_ env: TripEnvelope) -> some View {
        let isOngoing = OngoingTripPolicy.isOngoing(trip: env.trip, summary: env.summary)
        let daysUntil = today.daysUntil(env.summary.startDate)
        let matches = matchingReservations(in: env, query: normalizedQuery)

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                let singleTarget = (!normalizedQuery.isEmpty && matches.count == 1 && !env.trip.name.lowercased().contains(normalizedQuery))
                    ? matches[0].reservation.id
                    : nil
                model.openTrip(env.trip.id, scrollToToday: isOngoing, targetReservationId: singleTarget)
            } label: {
                HStack(spacing: 12) {
                    TripPhotoView(
                        store: model.store,
                        tripId: env.trip.id,
                        photo: env.trip.photo ?? env.summary.photo,
                        sizeVariant: .thumb,
                        frameAspect: 1.0,
                        maxPixelSize: 216,
                        cornerRadius: TriptychTheme.thumbRadius
                    )
                    .frame(width: 72, height: 72)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(TriptychFormatters.dateRange(startISO: env.summary.startDate.isoString, endISO: env.summary.endDate.isoString))
                            .font(TriptychTheme.Typography.small.weight(.semibold))
                            .foregroundStyle(TriptychTheme.muted)

                        Text(env.trip.name)
                            .font(TriptychTheme.Typography.tripCardName)
                            .foregroundStyle(TriptychTheme.ink)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        if let sharedBy = env.sharedBy {
                            Text("Shared by \(sharedBy)\(env.role == .view ? " · view only" : "")")
                                .font(TriptychTheme.Typography.small)
                                .foregroundStyle(TriptychTheme.muted)
                                .lineLimit(1)
                        }

                        HStack(spacing: 4) {
                            Text("\(env.summary.reservationCount) \(env.summary.reservationCount == 1 ? "item" : "items")")
                            if env.summary.startDate > today {
                                Text("· in \(daysUntil) \(daysUntil == 1 ? "day" : "days")")
                            } else if env.summary.endDate >= today {
                                Text("· now")
                                    .foregroundStyle(TriptychTheme.link)
                                    .fontWeight(.semibold)
                            }
                        }
                        .font(TriptychTheme.Typography.small)
                        .foregroundStyle(TriptychTheme.muted)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(TriptychTheme.muted)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("trip.card.\(env.trip.id)")

            if !matches.isEmpty {
                searchMatchesList(tripId: env.trip.id, matches: matches)
            }
        }
        .background(TriptychTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: TriptychTheme.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: TriptychTheme.cardRadius, style: .continuous)
                .strokeBorder(TriptychTheme.line, lineWidth: 1)
        }
    }

    private func searchMatchesList(tripId: String, matches: [ReservationSearchMatch]) -> some View {
        let visible = Array(matches.prefix(5))
        return VStack(alignment: .leading, spacing: 0) {
            Divider().overlay(TriptychTheme.line)
            ForEach(Array(visible.enumerated()), id: \.element.id) { idx, match in
                let r = match.reservation
                let color = TriptychTheme.color(forKindRaw: r.kind.rawValue)
                Button {
                    model.openTrip(tripId, scrollToToday: false, targetReservationId: r.id)
                } label: {
                    HStack(spacing: 10) {
                        ZStack {
                            Circle()
                                .fill(color.opacity(0.14))
                                .frame(width: 26, height: 26)
                            Image(systemName: TriptychTheme.symbolName(forKindRaw: r.kind.rawValue))
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(color)
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            Text(r.title)
                                .font(TriptychTheme.Typography.facts.weight(.semibold))
                                .foregroundStyle(TriptychTheme.ink)
                                .lineLimit(1)

                            HStack(spacing: 4) {
                                Text(TriptychFormatters.shortISODate(r.startDate.isoString))
                                if let snippet = match.matchedSnippet, !snippet.isEmpty {
                                    Text("·")
                                    Text(snippet)
                                        .lineLimit(1)
                                }
                            }
                            .font(TriptychTheme.Typography.small)
                            .foregroundStyle(TriptychTheme.muted)
                        }

                        Spacer(minLength: 4)

                        Image(systemName: "arrow.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(TriptychTheme.link)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("search.match.\(tripId).\(r.id)")

                if idx < visible.count - 1 {
                    Divider()
                        .overlay(TriptychTheme.line.opacity(0.6))
                        .padding(.leading, 50)
                }
            }

            if matches.count > visible.count {
                Text("+\(matches.count - visible.count) more matching \(matches.count - visible.count == 1 ? "item" : "items")")
                    .font(TriptychTheme.Typography.small)
                    .foregroundStyle(TriptychTheme.muted)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
            }
        }
        .background(TriptychTheme.bg.opacity(0.55))
    }
}
