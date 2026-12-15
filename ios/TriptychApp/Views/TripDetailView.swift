import SwiftUI
import TriptychCore

/// Chronological day-by-day Trip Timeline with iOS 26 `.scrollPosition(id:anchor:)` auto-scroll
/// to today for ongoing trips, 3-column clock/rail/card layout, expandable connecting journeys,
/// hotel check-in/check-out cards, and full trip/reservation management.
public struct TripDetailView: View {
    private static let clockColumnWidth: CGFloat = 48
    private static let clockTrailingPadding: CGFloat = 4
    private static let railColumnWidth: CGFloat = 30
    private static let cardLeadingPadding: CGFloat = 8

    @Bindable public var model: AppModel
    public let tripId: String
    public let scrollToTodayOnAppear: Bool
    public let isColdStartAutoRestore: Bool
    public let targetReservationId: String?

    @State private var days: [TimelineDay] = []
    @State private var scrolledDayID: LocalDate?
    @State private var hasAppliedInitialScroll: Bool = false
    @State private var expandedJourneys: Set<String> = []
    @State private var highlightedReservationId: String?

    // Sheets & Alerts
    @State private var editingReservation: Reservation?
    @State private var showAddReservation: Bool = false
    @State private var showShareSheet: Bool = false
    @State private var showAskSheet: Bool = false
    @State private var showRenameAlert: Bool = false
    @State private var renameText: String = ""
    @State private var showMergeSheet: Bool = false
    @State private var showDeleteConfirm: Bool = false
    @State private var showLeaveConfirm: Bool = false

    public init(
        model: AppModel,
        tripId: String,
        scrollToTodayOnAppear: Bool = false,
        isColdStartAutoRestore: Bool = false,
        targetReservationId: String? = nil,
        initialDays: [TimelineDay] = []
    ) {
        self.model = model
        self.tripId = tripId
        self.scrollToTodayOnAppear = scrollToTodayOnAppear
        self.isColdStartAutoRestore = isColdStartAutoRestore
        self.targetReservationId = targetReservationId
        self._days = State(initialValue: initialDays)
    }

    private var envelope: TripEnvelope? {
        model.store.tripEnvelope(id: tripId)
    }

    private var otherOwnedTrips: [TripEnvelope] {
        model.store.trips
            .filter { $0.role == .owner && $0.trip.id != tripId }
            .sorted { $0.summary.startDate > $1.summary.startDate }
    }

    public var body: some View {
        ZStack {
            TriptychTheme.bg.ignoresSafeArea()
            if let env = envelope {
                tripContent(env)
            } else {
                ContentUnavailableView(
                    "Trip Not Found",
                    systemImage: "airplane.departure",
                    description: Text("This trip may have been deleted or merged.")
                )
            }
        }
        .navigationBarTitleDisplayMode(.inline)
    }

    private func tripContent(_ env: TripEnvelope) -> some View {
        let trip = env.trip
        let tripToday = OngoingTripPolicy.today(for: trip, now: model.store.dateProvider.now)
        let isOngoing = OngoingTripPolicy.isOngoing(trip: trip, summary: env.summary, now: model.store.dateProvider.now)

        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    headerBlock(env, isOngoing: isOngoing, scrollProxy: proxy)
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .padding(.bottom, 16)

                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(days.enumerated()), id: \.element.id) { dayIdx, day in
                            daySection(
                                day: day,
                                dayIndex: dayIdx,
                                startDate: env.summary.startDate,
                                today: tripToday,
                                env: env
                            )
                            .padding(.horizontal, 16)
                            .id(day.date)
                            .accessibilityElement(children: .contain)
                            .accessibilityIdentifier("timeline.day.\(day.date.isoString)")
                        }
                    }
                    .scrollTargetLayout()
                }
                .padding(.bottom, 40)
            }
            .scrollPosition(id: $scrolledDayID, anchor: .top)
            .background(TriptychTheme.bg)
            .accessibilityIdentifier("tripDetail.scrollView")
            .task(id: trip) {
                let built = await model.store.buildTimeline(for: trip)
                days = built
                guard !hasAppliedInitialScroll else { return }

                if let targetId = targetReservationId {
                    // Auto-expand the containing Journey if the matched reservation is a leg.
                    for day in built {
                        for item in day.items {
                            if case .journey(let j) = item, j.legs.contains(where: { $0.id == targetId }) {
                                expandedJourneys.insert(j.id)
                            }
                        }
                    }
                    try? await Task.sleep(for: .milliseconds(120))
                    guard !Task.isCancelled else { return }
                    hasAppliedInitialScroll = true
                    withAnimation(.easeOut(duration: 0.22)) {
                        highlightedReservationId = targetId
                        proxy.scrollTo("item.\(targetId)", anchor: .center)
                    }
                    try? await Task.sleep(for: .milliseconds(250))
                    guard !Task.isCancelled else { return }
                    UIAccessibility.post(notification: .layoutChanged, argument: nil)
                    try? await Task.sleep(for: .seconds(2.2))
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeOut(duration: 0.4)) {
                        if highlightedReservationId == targetId {
                            highlightedReservationId = nil
                        }
                    }
                    return
                }

                guard scrollToTodayOnAppear else { return }
                guard let targetDay = OngoingTripPolicy.scrollTargetDay(days: built, trip: trip) else { return }
                // Wait for SwiftUI to commit the newly built day rows into the scroll target layout.
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return }
                hasAppliedInitialScroll = true
                withAnimation(.easeOut(duration: 0.15)) {
                    scrolledDayID = targetDay
                    proxy.scrollTo(targetDay, anchor: .top)
                }
                try? await Task.sleep(for: .milliseconds(220))
                guard !Task.isCancelled else { return }
                UIAccessibility.post(notification: .layoutChanged, argument: nil)
                if isColdStartAutoRestore {
                    PerfMonitor.shared.recordLaunchMilestone(.ongoingTripRestoredAndScrolled)
                }
                model.store.refreshPerfSnapshot()
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if model.store.syncStatus.totalFailedCount > 0 || model.store.syncStatus.totalPendingCount > 0 || !model.store.syncStatus.isOnline {
                    let s = model.store.syncStatus
                    let isFailed = s.totalFailedCount > 0
                    let isPending = !isFailed && s.totalPendingCount > 0
                    Button {
                        model.activeSheet = .syncIssues
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: isFailed ? "exclamationmark.triangle.fill" : (s.isOnline ? "arrow.up.circle.fill" : "wifi.slash"))
                                .font(.system(size: 11, weight: .semibold))
                            if isFailed {
                                Text("\(s.totalFailedCount) failed")
                                    .font(.system(size: 11, weight: .semibold))
                            } else if isPending {
                                Text("\(s.totalPendingCount) pending")
                                    .font(.system(size: 11, weight: .semibold))
                            } else {
                                Text("Offline")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                        }
                        .foregroundStyle(isFailed ? TriptychTheme.badgeFailedFg : (isPending ? TriptychTheme.link : TriptychTheme.muted))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            isFailed ? TriptychTheme.badgeFailedBg : (isPending ? TriptychTheme.tint : TriptychTheme.badgeNeutralBg),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("tripDetail.syncBadge")
                }

                Button {
                    showAskSheet = true
                } label: {
                    Image(systemName: "sparkles")
                }
                .accessibilityLabel("Ask Gemma")
                .accessibilityIdentifier("tripDetail.askButton")

                if env.role.allows(.edit) {
                    Button {
                        showAddReservation = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Add reservation")
                    .accessibilityIdentifier("tripDetail.addReservationButton")
                }

                Menu {
                    if env.role == .owner {
                        Button {
                            showShareSheet = true
                        } label: {
                            Label("Share trip", systemImage: "person.2")
                        }
                    }

                    if env.role.allows(.edit) {
                        Button {
                            renameText = trip.name
                            showRenameAlert = true
                        } label: {
                            Label("Rename trip", systemImage: "pencil")
                        }
                    }

                    if env.role == .owner && !otherOwnedTrips.isEmpty {
                        Button {
                            showMergeSheet = true
                        } label: {
                            Label("Merge into another trip", systemImage: "arrow.triangle.merge")
                        }
                    }

                    if env.role != .owner {
                        let currentlyInFeed = env.inFeed ?? true
                        Button {
                            Task {
                                do {
                                    try await model.store.setFeedShown(tripId: trip.id, shown: !currentlyInFeed)
                                    model.showToast(currentlyInFeed ? "Hidden from calendar feed" : "Shown in calendar feed")
                                } catch {
                                    model.showToast(error.localizedDescription, isError: true)
                                }
                            }
                        } label: {
                            Label(
                                currentlyInFeed ? "Hide from my calendar" : "Show in my calendar",
                                systemImage: currentlyInFeed ? "calendar.badge.minus" : "calendar.badge.plus"
                            )
                        }

                        Button(role: .destructive) {
                            showLeaveConfirm = true
                        } label: {
                            Label("Leave trip", systemImage: "rectangle.portrait.and.arrow.right")
                        }
                    }

                    if env.role == .owner {
                        Divider()
                        Button(role: .destructive) {
                            showDeleteConfirm = true
                        } label: {
                            Label("Delete trip", systemImage: "trash")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("Trip actions")
                .accessibilityIdentifier("tripDetail.menuButton")
            }
        }
        .sheet(isPresented: $showAddReservation) {
            ReservationEditorSheet(
                tripId: trip.id,
                role: env.role,
                sources: env.sources,
                existing: nil,
                defaultDate: env.summary.startDate,
                onSaveAdd: { fields, ingestId in
                    try await model.store.addReservation(tripId: trip.id, fields: fields, ingestId: ingestId)
                    model.showToast("Added \(fields.title)")
                },
                onSavePatch: { _, _ in },
                onDelete: nil
            )
        }
        .sheet(item: $editingReservation) { reservation in
            ReservationEditorSheet(
                tripId: trip.id,
                role: env.role,
                sources: env.sources,
                existing: reservation,
                defaultDate: reservation.startDate,
                onSaveAdd: { _, _ in },
                onSavePatch: { resId, patch in
                    try await model.store.patchReservation(tripId: trip.id, reservationId: resId, patch: patch)
                    model.showToast("Saved changes")
                },
                onDelete: { resId in
                    try await model.store.deleteReservation(tripId: trip.id, reservationId: resId)
                    model.showToast("Removed item")
                    if model.store.tripEnvelope(id: trip.id) == nil {
                        model.replaceOpenTrip(with: nil)
                    }
                }
            )
        }
        .sheet(isPresented: $showShareSheet) {
            ShareTripSheet(model: model, tripId: trip.id)
        }
        .sheet(isPresented: $showAskSheet) {
            AskTripSheet(
                tripName: trip.name,
                isOnline: model.store.syncStatus.isOnline,
                onAsk: { question in
                    try await model.store.askTrip(tripId: trip.id, question: question)
                }
            )
        }
        .sheet(isPresented: $showMergeSheet) {
            mergeTripSheet(source: env)
        }
        .alert("Rename trip", isPresented: $showRenameAlert) {
            TextField("Trip name", text: $renameText)
            Button("Cancel", role: .cancel) {}
            Button("Rename") {
                let updated = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !updated.isEmpty else { return }
                Task {
                    do {
                        try await model.store.renameTrip(tripId: trip.id, name: updated)
                        model.showToast("Renamed trip")
                    } catch {
                        model.showToast(error.localizedDescription, isError: true)
                    }
                }
            }
        }
        .confirmationDialog("Delete this trip?", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
            Button("Delete trip", role: .destructive) {
                Task {
                    do {
                        try await model.store.deleteTrip(tripId: trip.id)
                        model.replaceOpenTrip(with: nil)
                        model.showToast("Deleted trip")
                    } catch {
                        model.showToast(error.localizedDescription, isError: true)
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("All reservations in \(trip.name) will be removed.")
        }
        .confirmationDialog("Leave this trip?", isPresented: $showLeaveConfirm, titleVisibility: .visible) {
            Button("Leave trip", role: .destructive) {
                Task {
                    do {
                        try await model.store.leaveTrip(tripId: trip.id)
                        model.replaceOpenTrip(with: nil)
                        model.showToast("Left trip")
                    } catch {
                        model.showToast(error.localizedDescription, isError: true)
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You'll need a new invite to see this trip again.")
        }
    }

    // MARK: - Header & Hero Photo

    private func headerBlock(_ env: TripEnvelope, isOngoing: Bool, scrollProxy: ScrollViewProxy) -> some View {
        let trip = env.trip
        return VStack(alignment: .leading, spacing: 12) {
            if let photo = trip.photo ?? env.summary.photo {
                VStack(alignment: .trailing, spacing: 5) {
                    TripPhotoView(
                        store: model.store,
                        tripId: trip.id,
                        photo: photo,
                        sizeVariant: .full,
                        frameAspect: 2.5,
                        maxPixelSize: 1200,
                        cornerRadius: TriptychTheme.cardRadius
                    )
                    PhotoCreditView(photo: photo)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top) {
                    Text(trip.name)
                        .font(TriptychTheme.Typography.pageTitle)
                        .foregroundStyle(TriptychTheme.ink)
                        .accessibilityIdentifier("tripDetail.title")
                    Spacer(minLength: 8)
                    if isOngoing, let targetDay = OngoingTripPolicy.scrollTargetDay(days: days, trip: trip) {
                        Button {
                            withAnimation(.snappy(duration: 0.35)) {
                                scrolledDayID = targetDay
                                scrollProxy.scrollTo(targetDay, anchor: .top)
                            }
                        } label: {
                            Label("Today", systemImage: "calendar.circle.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(TriptychTheme.link)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(TriptychTheme.tint, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("tripDetail.jumpToTodayButton")
                    }
                }

                HStack(spacing: 6) {
                    Text(TriptychFormatters.dateRange(
                        startISO: env.summary.startDate.isoString,
                        endISO: env.summary.endDate.isoString,
                        includeWeekday: true
                    ))
                    if let dest = trip.destination, !dest.isEmpty {
                        Text("· \(dest)")
                    }
                }
                .font(TriptychTheme.Typography.body)
                .foregroundStyle(TriptychTheme.muted)

                if let sharedBy = env.sharedBy {
                    Text("Shared by \(sharedBy)\(env.role == .view ? " · view only" : "")")
                        .font(TriptychTheme.Typography.small)
                        .foregroundStyle(TriptychTheme.muted)
                }

                kindCountsRow(trip.reservations)
                    .padding(.top, 4)
            }
        }
    }

    private func kindCountsRow(_ reservations: [Reservation]) -> some View {
        let counts: [(ReservationKind, Int)] = ReservationKind.allCases.compactMap { kind in
            let n = reservations.filter { $0.kind == kind }.count
            return n > 0 ? (kind, n) : nil
        }

        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(counts, id: \.0) { kind, count in
                    let color = TriptychTheme.color(forKindRaw: kind.rawValue)
                    HStack(spacing: 5) {
                        Image(systemName: TriptychTheme.symbolName(forKindRaw: kind.rawValue))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(color)
                        Text("\(count) \(TriptychTheme.pluralNoun(forKindRaw: kind.rawValue, count: count))")
                            .font(TriptychTheme.Typography.small.weight(.medium))
                            .foregroundStyle(TriptychTheme.ink)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(TriptychTheme.card, in: Capsule())
                    .overlay {
                        Capsule().strokeBorder(TriptychTheme.line, lineWidth: 1)
                    }
                }
            }
        }
    }

    // MARK: - Day Group & 3-Column Timeline Entries

    private func daySection(
        day: TimelineDay,
        dayIndex: Int,
        startDate: LocalDate,
        today: LocalDate,
        env: TripEnvelope
    ) -> some View {
        let dayNum = max(1, startDate.daysUntil(day.date) + 1)
        let isToday = (day.date == today)

        return VStack(alignment: .leading, spacing: 0) {
            // Day heading uses the exact same 3-column geometry as `timelineRow` so the 2pt vertical
            // rail stays aligned to the pixel and unbroken through every day header after Day 1.
            HStack(alignment: .top, spacing: 0) {
                Color.clear
                    .frame(width: Self.clockColumnWidth + Self.clockTrailingPadding, height: 1)

                Rectangle()
                    .fill(dayIndex > 0 ? TriptychTheme.line : Color.clear)
                    .frame(width: 2)
                    .frame(maxHeight: .infinity)
                    .frame(width: Self.railColumnWidth)

                HStack(spacing: 8) {
                    Text(TriptychFormatters.timelineDayHeading(day.date.isoString))
                        .font(TriptychTheme.Typography.dayHeading)
                        .foregroundStyle(isToday ? TriptychTheme.link : TriptychTheme.muted)

                    if isToday {
                        StatusBadge(
                            text: "Today · Day \(dayNum)",
                            background: TriptychTheme.tint,
                            foreground: TriptychTheme.link
                        )
                        .accessibilityIdentifier("timeline.todayBadge")
                    } else {
                        Text("Day \(dayNum)")
                            .font(TriptychTheme.Typography.small)
                            .foregroundStyle(TriptychTheme.muted.opacity(0.85))
                    }
                }
                .padding(.leading, Self.cardLeadingPadding)
                .padding(.top, dayIndex == 0 ? 4 : 18)
                .padding(.bottom, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .fixedSize(horizontal: false, vertical: true)

            ForEach(Array(day.items.enumerated()), id: \.element.id) { itemIdx, item in
                let isVeryFirst = (dayIndex == 0 && itemIdx == 0)
                let isVeryLast = (dayIndex == days.count - 1 && itemIdx == day.items.count - 1)
                timelineRow(
                    item: item,
                    env: env,
                    connectTop: !isVeryFirst,
                    connectBottom: !isVeryLast
                )
            }
        }
    }

    private func timelineRow(
        item: TimelineItem,
        env: TripEnvelope,
        connectTop: Bool,
        connectBottom: Bool
    ) -> some View {
        let accentColor = TriptychTheme.color(forKindRaw: item.kind.rawValue)
        let clockInfo = clockSpec(for: item)
        let iconName: String = {
            if case .stay(let s) = item, s.isCheckout {
                return "rectangle.portrait.and.arrow.right"
            }
            return TriptychTheme.symbolName(forKindRaw: item.kind.rawValue)
        }()

        return HStack(alignment: .top, spacing: 0) {
            // Column 1: Clock (48pt)
            VStack(alignment: .trailing, spacing: 0) {
                if let start = clockInfo.start {
                    clockStamp(time: start.time, tz: start.tz, dayLabel: nil)
                        .padding(.top, 10)
                }
                if let arrival = clockInfo.arrival {
                    Spacer(minLength: 16)
                    clockStamp(time: arrival.time, tz: arrival.tz, dayLabel: arrival.dayLabel)
                        .padding(.bottom, 14)
                }
            }
            .frame(width: Self.clockColumnWidth, alignment: .trailing)
            .padding(.trailing, Self.clockTrailingPadding)

            // Column 2: Continuous Rail + Node + Optional Arrival Stop (30pt)
            VStack(spacing: 0) {
                Rectangle()
                    .fill(connectTop ? TriptychTheme.line : Color.clear)
                    .frame(width: 2, height: 10)

                ZStack {
                    Circle()
                        .fill(TriptychTheme.card)
                    Circle()
                        .strokeBorder(accentColor, lineWidth: 2)
                    Image(systemName: iconName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(accentColor)
                }
                .frame(width: 30, height: 30)

                if clockInfo.arrival != nil {
                    Rectangle()
                        .fill(TriptychTheme.line)
                        .frame(width: 2)
                        .frame(maxHeight: .infinity)

                    ZStack {
                        Circle().fill(TriptychTheme.card)
                        Circle().strokeBorder(accentColor, lineWidth: 2)
                    }
                    .frame(width: 11, height: 11)

                    Rectangle()
                        .fill(connectBottom ? TriptychTheme.line : Color.clear)
                        .frame(width: 2, height: 16)
                } else {
                    Rectangle()
                        .fill(connectBottom ? TriptychTheme.line : Color.clear)
                        .frame(width: 2)
                        .frame(maxHeight: .infinity)
                }
            }
            .frame(width: Self.railColumnWidth)

            // Column 3: Kind-accented Card
            Group {
                switch item {
                case .reservation(let r):
                    reservationCard(r, env: env, onRail: true)
                case .journey(let j):
                    journeyCard(j, env: env)
                case .stay(let s):
                    stayCard(s, env: env)
                }
            }
            .padding(.leading, Self.cardLeadingPadding)
            .padding(.bottom, 12)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private struct ClockEntry {
        let time: String
        let tz: String
        let dayLabel: String?
    }

    private func clockSpec(for item: TimelineItem) -> (start: ClockEntry?, arrival: ClockEntry?) {
        switch item {
        case .stay:
            return (nil, nil)
        case .journey(let j):
            guard let first = j.legs.first, let last = j.legs.last else { return (nil, nil) }
            let start = ClockEntry(
                time: first.startLocal.timeString,
                tz: TimelineEngine.tzAbbreviation(first.startLocal, tz: first.startTz),
                dayLabel: nil
            )
            let arrival: ClockEntry? = last.endLocal.map { end in
                ClockEntry(
                    time: end.timeString,
                    tz: TimelineEngine.tzAbbreviation(end, tz: last.endTz),
                    dayLabel: end.date != first.startDate ? TriptychFormatters.shortWeekday(end.date.isoString) : nil
                )
            }
            return (start, arrival)
        case .reservation(let r):
            let start = ClockEntry(
                time: r.startLocal.timeString,
                tz: TimelineEngine.tzAbbreviation(r.startLocal, tz: r.startTz),
                dayLabel: nil
            )
            let arrival: ClockEntry?
            if r.kind.isTransport, let end = r.endLocal {
                arrival = ClockEntry(
                    time: end.timeString,
                    tz: TimelineEngine.tzAbbreviation(end, tz: r.endTz),
                    dayLabel: end.date != r.startDate ? TriptychFormatters.shortWeekday(end.date.isoString) : nil
                )
            } else {
                arrival = nil
            }
            return (start, arrival)
        }
    }

    private func clockStamp(time: String, tz: String, dayLabel: String?) -> some View {
        VStack(alignment: .trailing, spacing: 1) {
            if let dayLabel, !dayLabel.isEmpty {
                Text(dayLabel)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(TriptychTheme.muted)
            }
            Text(time)
                .font(TriptychTheme.Typography.clockTime)
                .foregroundStyle(TriptychTheme.ink)
            if !tz.isEmpty {
                Text(tz)
                    .font(TriptychTheme.Typography.clockZone)
                    .foregroundStyle(TriptychTheme.muted)
            }
        }
    }

    // MARK: - Cards (Reservation, Journey, Stay)

    private func reservationCard(_ r: Reservation, env: TripEnvelope, onRail: Bool) -> some View {
        let color = TriptychTheme.color(forKindRaw: r.kind.rawValue)

        let isHighlighted = (highlightedReservationId == r.id)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if !onRail {
                    Image(systemName: TriptychTheme.symbolName(forKindRaw: r.kind.rawValue))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(color)
                }
                Text(r.title)
                    .font(TriptychTheme.Typography.bodyBold)
                    .foregroundStyle(TriptychTheme.ink)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 4)
                if env.role.allows(.edit) {
                    Button("Edit") {
                        editingReservation = r
                    }
                    .font(TriptychTheme.Typography.small.weight(.semibold))
                    .foregroundStyle(TriptychTheme.link)
                    .accessibilityIdentifier("reservation.edit.\(r.id)")
                }
            }

            if onRail && r.kind.isTransport {
                if let end = r.endLocal {
                    let secs = TimelineEngine.elapsed(start: r.startLocal, startTz: r.startTz, end: end, endTz: r.endTz)
                    Text(TimelineEngine.formatDuration(secs))
                        .font(TriptychTheme.Typography.small)
                        .foregroundStyle(TriptychTheme.muted)
                }
            } else if !onRail || r.endLocal != nil {
                whenLine(for: r, includeStart: !onRail)
            }

            if (r.startLocation != nil || r.endLocation != nil), r.startLocation != r.address {
                let route = [r.startLocation, r.endLocation].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " → ")
                if !route.isEmpty {
                    Text(route)
                        .font(TriptychTheme.Typography.body)
                        .foregroundStyle(TriptychTheme.ink)
                }
            }

            if let address = r.address, !address.isEmpty {
                Text(address)
                    .font(TriptychTheme.Typography.small)
                    .foregroundStyle(TriptychTheme.muted)
            }

            factsView(for: r, addedByMap: env.addedBy)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .triptychCard(accentBorder: color, paddingH: 14, paddingV: 12)
        .overlay {
            if isHighlighted {
                RoundedRectangle(cornerRadius: TriptychTheme.cardRadius, style: .continuous)
                    .strokeBorder(TriptychTheme.accent, lineWidth: 2.5)
            }
        }
        .id("item.\(r.id)")
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reservation.card.\(r.id)")
    }

    @ViewBuilder
    private func whenLine(for r: Reservation, includeStart: Bool) -> some View {
        let startPart: String = {
            guard includeStart else { return "" }
            let abbr = TimelineEngine.tzAbbreviation(r.startLocal, tz: r.startTz)
            return abbr.isEmpty ? r.startLocal.timeString : "\(r.startLocal.timeString) \(abbr)"
        }()

        let endPart: String = {
            guard let end = r.endLocal else { return "" }
            let connector = (r.kind.isTransport || r.kind == .car) ? "→" : "until"
            let dayPrefix = end.date != r.startDate ? "\(TriptychFormatters.shortWeekday(end.date.isoString)) " : ""
            let endAbbr = (r.endTz != nil && r.endTz != r.startTz) ? " \(TimelineEngine.tzAbbreviation(end, tz: r.endTz))" : ""
            let dur: String
            if r.kind.isTransport {
                let secs = TimelineEngine.elapsed(start: r.startLocal, startTz: r.startTz, end: end, endTz: r.endTz)
                dur = " · \(TimelineEngine.formatDuration(secs))"
            } else {
                dur = ""
            }
            return "\(connector) \(dayPrefix)\(end.timeString)\(endAbbr)\(dur)"
        }()

        let combined = [startPart, endPart].filter { !$0.isEmpty }.joined(separator: " ")
        if !combined.isEmpty {
            Text(combined)
                .font(TriptychTheme.Typography.facts.weight(.medium))
                .foregroundStyle(TriptychTheme.ink.opacity(0.9))
        }
    }

    private func journeyCard(_ j: Journey, env: TripEnvelope) -> some View {
        let color = TriptychTheme.color(forKindRaw: j.kind.rawValue)
        let isExpanded = expandedJourneys.contains(j.id)
        let samePlaceWaits = j.connections
            .filter { !$0.changes }
            .map { "· \($0.waitFormatted) \($0.whereDescription)" }
            .joined(separator: " ")

        return VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.snappy(duration: 0.22)) {
                    if isExpanded {
                        expandedJourneys.remove(j.id)
                    } else {
                        expandedJourneys.insert(j.id)
                    }
                }
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(j.stops.joined(separator: " → "))
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(TriptychTheme.ink)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 6)
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(TriptychTheme.muted)
                    }

                    Text("\(j.summary) · \(j.durationFormatted) total \(samePlaceWaits)".trimmingCharacters(in: .whitespaces))
                        .font(TriptychTheme.Typography.small)
                        .foregroundStyle(TriptychTheme.muted)

                    ForEach(j.connections) { conn in
                        if let warning = conn.warning {
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(TriptychTheme.warningFg)
                                    .padding(.top, 1)
                                Text(warning)
                                    .font(TriptychTheme.Typography.small.weight(.semibold))
                                    .foregroundStyle(TriptychTheme.warningFg)
                                    .multilineTextAlignment(.leading)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(TriptychTheme.warningBg, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .accessibilityIdentifier("journey.warning.\(j.id)")
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("journey.toggle.\(j.id)")

            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(j.legs.enumerated()), id: \.element.id) { idx, leg in
                        if idx > 0 {
                            let conn = j.connections[idx - 1]
                            HStack(spacing: 6) {
                                Image(systemName: conn.changes ? "arrow.left.arrow.right" : "clock")
                                    .font(.system(size: 12, weight: .semibold))
                                Text("\(conn.waitFormatted) layover \(conn.whereDescription)")
                                    .font(TriptychTheme.Typography.small.weight(conn.changes ? .semibold : .regular))
                            }
                            .foregroundStyle(conn.changes ? TriptychTheme.warningFg : TriptychTheme.muted)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                        }
                        reservationCard(leg, env: env, onRail: false)
                    }
                }
                .padding(.top, 2)
                .accessibilityIdentifier("journey.legs.\(j.id)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .triptychCard(accentBorder: color, paddingH: 14, paddingV: 12)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("journey.card.\(j.id)")
    }

    private func stayCard(_ s: Stay, env: TripEnvelope) -> some View {
        let h = s.hotel
        let color = TriptychTheme.lodging

        let isHighlighted = (!s.isCheckout && highlightedReservationId == h.id)
        return Group {
            if s.isCheckout {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        Text("Check out")
                            .font(TriptychTheme.Typography.bodyBold)
                        Text("· \(h.title)")
                            .font(TriptychTheme.Typography.body)
                    }
                    .foregroundStyle(TriptychTheme.ink)

                    let endTime = h.endLocal?.timeString ?? ""
                    Text("By \(endTime) · \(s.nights) \(s.nights == 1 ? "night" : "nights")")
                        .font(TriptychTheme.Typography.small)
                        .foregroundStyle(TriptychTheme.muted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .triptychCard(accentBorder: color.opacity(0.65), paddingH: 14, paddingV: 10)
                .accessibilityIdentifier("stay.checkout.\(h.id)")
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(h.title)
                            .font(TriptychTheme.Typography.bodyBold)
                            .foregroundStyle(TriptychTheme.ink)
                        Spacer(minLength: 4)
                        if env.role.allows(.edit) {
                            Button("Edit") {
                                editingReservation = h
                            }
                            .font(TriptychTheme.Typography.small.weight(.semibold))
                            .foregroundStyle(TriptychTheme.link)
                            .accessibilityIdentifier("reservation.edit.\(h.id)")
                        }
                    }

                    let nightsText: String = {
                        guard s.nights > 0, let end = h.endLocal else { return "" }
                        let dayName = TriptychFormatters.shortWeekday(end.date.isoString)
                        return " · \(s.nights) \(s.nights == 1 ? "night" : "nights"), check out \(dayName) \(end.timeString)"
                    }()

                    Text("Check-in from \(h.startLocal.timeString)\(nightsText)")
                        .font(TriptychTheme.Typography.facts)
                        .foregroundStyle(TriptychTheme.ink.opacity(0.9))

                    if let address = h.address, !address.isEmpty {
                        Text(address)
                            .font(TriptychTheme.Typography.small)
                            .foregroundStyle(TriptychTheme.muted)
                    }

                    factsView(for: h, addedByMap: env.addedBy)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .triptychCard(accentBorder: color, paddingH: 14, paddingV: 12)
                .overlay {
                    if isHighlighted {
                        RoundedRectangle(cornerRadius: TriptychTheme.cardRadius, style: .continuous)
                            .strokeBorder(TriptychTheme.accent, lineWidth: 2.5)
                    }
                }
                .id("item.\(h.id)")
                .accessibilityIdentifier("stay.checkin.\(h.id)")
            }
        }
    }

    @ViewBuilder
    private func factsView(for r: Reservation, addedByMap: [String: String]) -> some View {
        let hasProvider = (r.provider != nil && !r.provider!.isEmpty && r.provider != r.title)
        let hasCode = (r.confirmationCode != nil && !r.confirmationCode!.isEmpty)
        let hasService = (r.serviceNumber != nil && !r.serviceNumber!.isEmpty)
        let hasSeat = (r.seat != nil && !r.seat!.isEmpty)
        let hasTravelers = !r.travelers.isEmpty
        let hasNotes = (r.notes != nil && !r.notes!.isEmpty)
        let adderEmail = r.addedBy.flatMap { addedByMap[$0] }

        if hasProvider || hasCode || hasService || hasSeat || hasTravelers || hasNotes || adderEmail != nil {
            VStack(alignment: .leading, spacing: 5) {
                if hasProvider, let provider = r.provider {
                    factRow(label: "Provider", value: provider)
                }
                if hasCode, let code = r.confirmationCode {
                    HStack(alignment: .center, spacing: 8) {
                        Text("Confirmation")
                            .font(TriptychTheme.Typography.small)
                            .foregroundStyle(TriptychTheme.muted)
                            .frame(width: 86, alignment: .leading)
                        CopyableCodeView(value: code, accessibilityID: "reservation.code.\(r.id)")
                    }
                }
                if hasService, let svc = r.serviceNumber {
                    factRow(label: r.serviceLabel, value: svc)
                }
                if hasSeat, let seat = r.seat {
                    factRow(label: "Seat", value: seat)
                }
                if hasTravelers {
                    factRow(label: "Travelers", value: r.travelers.joined(separator: ", "))
                }
                if hasNotes, let notes = r.notes {
                    Text(notes)
                        .font(TriptychTheme.Typography.small)
                        .foregroundStyle(TriptychTheme.muted)
                        .padding(.top, 2)
                }
                if let adderEmail {
                    Text("Added by \(adderEmail)")
                        .font(TriptychTheme.Typography.small)
                        .foregroundStyle(TriptychTheme.muted)
                }
            }
            .padding(.top, 2)
        }
    }

    private func factRow(label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(TriptychTheme.Typography.small)
                .foregroundStyle(TriptychTheme.muted)
                .frame(width: 86, alignment: .leading)
            Text(value)
                .font(TriptychTheme.Typography.facts)
                .foregroundStyle(TriptychTheme.ink)
                .multilineTextAlignment(.leading)
        }
    }

    // MARK: - Merge Trip Sheet

    private func mergeTripSheet(source: TripEnvelope) -> some View {
        NavigationStack {
            List {
                Section {
                    Text("Move everything in \(source.trip.name) into another trip. \(source.trip.name) will then be deleted.")
                        .font(TriptychTheme.Typography.small)
                        .foregroundStyle(TriptychTheme.muted)
                }

                Section("Choose destination trip") {
                    ForEach(otherOwnedTrips) { target in
                        Button {
                            showMergeSheet = false
                            Task {
                                do {
                                    try await model.store.mergeTrips(tripId: source.trip.id, into: target.trip.id)
                                    model.replaceOpenTrip(with: target.trip.id)
                                    model.showToast("Merged into \(target.trip.name)")
                                } catch {
                                    model.showToast(error.localizedDescription, isError: true)
                                }
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(target.trip.name)
                                    .font(TriptychTheme.Typography.bodyBold)
                                    .foregroundStyle(TriptychTheme.ink)
                                Text(TriptychFormatters.dateRange(
                                    startISO: target.summary.startDate.isoString,
                                    endISO: target.summary.endDate.isoString
                                ))
                                .font(TriptychTheme.Typography.small)
                                .foregroundStyle(TriptychTheme.muted)
                            }
                        }
                        .accessibilityIdentifier("merge.target.\(target.trip.id)")
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(TriptychTheme.bg)
            .navigationTitle("Merge Trip")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showMergeSheet = false }
                }
            }
        }
    }
}
