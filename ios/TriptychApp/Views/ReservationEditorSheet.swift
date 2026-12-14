import SwiftUI
import TriptychCore

/// Full 16-field reservation editor for both Adding and Editing reservations.
/// Shows `· edited` badges on previously corrected fields, validates `end >= start`,
/// provides a searchable IANA timezone picker, optional email source picker for owners,
/// and queues a minimal `ReservationPatch` containing only changed fields on edit.
public struct ReservationEditorSheet: View {
    public let tripId: String
    public let role: TripRole
    public let sources: [TripSource]
    public let existing: Reservation?
    public let onSaveAdd: @MainActor @Sendable (ReservationFields, String?) async throws -> Void
    public let onSavePatch: @MainActor @Sendable (String, ReservationPatch) async throws -> Void
    public let onDelete: (@MainActor @Sendable (String) async throws -> Void)?

    @Environment(\.dismiss) private var dismiss

    @State private var selectedIngestId: String
    @State private var kind: ReservationKind
    @State private var title: String
    @State private var startDate: Date
    @State private var startTz: String
    @State private var hasEndDate: Bool
    @State private var endDate: Date
    @State private var endTz: String
    @State private var startLocation: String
    @State private var endLocation: String
    @State private var city: String
    @State private var provider: String
    @State private var address: String
    @State private var confirmationCode: String
    @State private var serviceNumber: String
    @State private var seat: String
    @State private var travelersText: String
    @State private var notes: String

    private enum EditorField: Hashable {
        case title
        case provider
        case confirmationCode
        case startLocation
        case endLocation
        case city
        case address
        case serviceNumber
        case seat
        case travelers
        case notes
    }

    @FocusState private var focusedField: EditorField?
    @State private var showStartTzPicker: Bool = false
    @State private var showEndTzPicker: Bool = false
    @State private var showDeleteConfirm: Bool = false
    @State private var validationError: String?
    @State private var isSaving: Bool = false

    public init(
        tripId: String,
        role: TripRole,
        sources: [TripSource],
        existing: Reservation?,
        defaultDate: LocalDate,
        onSaveAdd: @escaping @MainActor @Sendable (ReservationFields, String?) async throws -> Void,
        onSavePatch: @escaping @MainActor @Sendable (String, ReservationPatch) async throws -> Void,
        onDelete: (@MainActor @Sendable (String) async throws -> Void)?
    ) {
        self.tripId = tripId
        self.role = role
        self.sources = sources
        self.existing = existing
        self.onSaveAdd = onSaveAdd
        self.onSavePatch = onSavePatch
        self.onDelete = onDelete

        self._selectedIngestId = State(initialValue: sources.first?.ingestId ?? "")
        self._kind = State(initialValue: existing?.kind ?? .flight)
        self._title = State(initialValue: existing?.title ?? "")
        self._startDate = State(initialValue: Self.wallClockPickerDate(
            from: existing?.startLocal ?? LocalDateTime(date: defaultDate, hour: 9, minute: 0)
        ))
        self._startTz = State(initialValue: existing?.startTz ?? "")
        self._hasEndDate = State(initialValue: existing?.endLocal != nil)
        self._endDate = State(initialValue: Self.wallClockPickerDate(
            from: existing?.endLocal ?? LocalDateTime(date: defaultDate, hour: 11, minute: 0)
        ))
        self._endTz = State(initialValue: existing?.endTz ?? "")
        self._startLocation = State(initialValue: existing?.startLocation ?? "")
        self._endLocation = State(initialValue: existing?.endLocation ?? "")
        self._city = State(initialValue: existing?.city ?? "")
        self._provider = State(initialValue: existing?.provider ?? "")
        self._address = State(initialValue: existing?.address ?? "")
        self._confirmationCode = State(initialValue: existing?.confirmationCode ?? "")
        self._serviceNumber = State(initialValue: existing?.serviceNumber ?? "")
        self._seat = State(initialValue: existing?.seat ?? "")
        self._travelersText = State(initialValue: existing?.travelers.joined(separator: "\n") ?? "")
        self._notes = State(initialValue: existing?.notes ?? "")
    }

    private var editedSet: Set<String> {
        // `edited_fields` on manually added items (`sourceRunId == nil`) lists every populated field
        // so future reprocessing won't overwrite them. Only show "· edited" on extracted items whose
        // fields were corrected after AI extraction.
        guard let existing, existing.sourceRunId != nil else { return [] }
        return Set(existing.editedFields)
    }

    public var body: some View {
        NavigationStack {
            Form {
                if let validationError {
                    Section {
                        Text(validationError)
                            .font(TriptychTheme.Typography.small.weight(.semibold))
                            .foregroundStyle(TriptychTheme.dangerText)
                            .accessibilityIdentifier("editor.validationError")
                    }
                }

                if existing == nil && role == .owner && !sources.isEmpty {
                    Section("Source email") {
                        Picker("Which email was it in?", selection: $selectedIngestId) {
                            ForEach(sources) { src in
                                Text(src.label).tag(src.ingestId)
                            }
                            Text("None of these").tag("")
                        }
                        .accessibilityIdentifier("editor.sourcePicker")
                    }
                }

                Section("Details") {
                    Picker(selection: $kind) {
                        ForEach(ReservationKind.allCases) { k in
                            Label(k.displayName, systemImage: TriptychTheme.symbolName(forKindRaw: k.rawValue))
                                .tag(k)
                        }
                    } label: {
                        fieldLabel("Kind", key: "kind")
                    }
                    .accessibilityIdentifier("editor.kindPicker")

                    tappableFieldRow("Title", key: "title", field: .title) {
                        TextField("e.g. BA 452 MAN → LHR", text: $title)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .focused($focusedField, equals: .title)
                            .accessibilityIdentifier("editor.titleField")
                    }

                    tappableFieldRow("Provider", key: "provider", field: .provider) {
                        TextField("Airline, hotel, or operator", text: $provider)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .focused($focusedField, equals: .provider)
                            .accessibilityIdentifier("editor.providerField")
                    }

                    tappableFieldRow("Confirmation", key: "confirmation_code", field: .confirmationCode) {
                        TextField("Booking reference", text: $confirmationCode)
                            .font(TriptychTheme.Typography.mono)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .focused($focusedField, equals: .confirmationCode)
                            .accessibilityIdentifier("editor.confirmationField")
                    }
                }

                Section("Schedule") {
                    DatePicker(selection: $startDate, displayedComponents: [.date, .hourAndMinute]) {
                        fieldLabel("Starts", key: "start_local")
                    }
                    .environment(\.timeZone, Self.wallClockTimeZone)
                    .accessibilityIdentifier("editor.startDatePicker")

                    Button {
                        showStartTzPicker = true
                    } label: {
                        HStack {
                            fieldLabel("Start timezone", key: "start_tz")
                            Spacer()
                            Text(startTz.isEmpty ? "Auto" : startTz)
                                .font(TriptychTheme.Typography.small)
                                .foregroundStyle(startTz.isEmpty ? TriptychTheme.muted : TriptychTheme.link)
                        }
                    }
                    .accessibilityIdentifier("editor.startTzButton")

                    Toggle(isOn: $hasEndDate) {
                        if hasEndDate {
                            Text("Has end time")
                                .font(TriptychTheme.Typography.small)
                                .foregroundStyle(TriptychTheme.muted)
                        } else {
                            fieldLabel("Has end time", key: "end_local")
                        }
                    }
                    .accessibilityIdentifier("editor.hasEndToggle")

                    if hasEndDate {
                        DatePicker(selection: $endDate, displayedComponents: [.date, .hourAndMinute]) {
                            fieldLabel("Ends", key: "end_local")
                        }
                        .environment(\.timeZone, Self.wallClockTimeZone)
                        .accessibilityIdentifier("editor.endDatePicker")

                        Button {
                            showEndTzPicker = true
                        } label: {
                            HStack {
                                fieldLabel("End timezone", key: "end_tz")
                                Spacer()
                                Text(endTz.isEmpty ? "Auto" : endTz)
                                    .font(TriptychTheme.Typography.small)
                                    .foregroundStyle(endTz.isEmpty ? TriptychTheme.muted : TriptychTheme.link)
                            }
                        }
                        .accessibilityIdentifier("editor.endTzButton")
                    }

                    if let validationError {
                        Text(validationError)
                            .font(TriptychTheme.Typography.small.weight(.semibold))
                            .foregroundStyle(TriptychTheme.dangerText)
                    }
                }

                Section("Locations") {
                    tappableFieldRow("From", key: "start_location", field: .startLocation) {
                        TextField("Departure airport, station, or stop", text: $startLocation)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .focused($focusedField, equals: .startLocation)
                            .accessibilityIdentifier("editor.startLocationField")
                    }
                    tappableFieldRow("To", key: "end_location", field: .endLocation) {
                        TextField("Arrival airport, station, or stop", text: $endLocation)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .focused($focusedField, equals: .endLocation)
                            .accessibilityIdentifier("editor.endLocationField")
                    }
                    tappableFieldRow("City", key: "city", field: .city) {
                        TextField("Destination city", text: $city)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .focused($focusedField, equals: .city)
                            .accessibilityIdentifier("editor.cityField")
                    }
                    tappableFieldRow("Address", key: "address", field: .address) {
                        TextField("Street address", text: $address)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .focused($focusedField, equals: .address)
                            .accessibilityIdentifier("editor.addressField")
                    }
                }

                Section("Booking Info") {
                    tappableFieldRow("Flight, train or sailing number", key: "service_number", field: .serviceNumber) {
                        TextField("e.g. JL 44 or Nozomi 23", text: $serviceNumber)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .focused($focusedField, equals: .serviceNumber)
                            .accessibilityIdentifier("editor.serviceNumberField")
                    }
                    tappableFieldRow("Seat", key: "seat", field: .seat) {
                        TextField("e.g. 12A", text: $seat)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .focused($focusedField, equals: .seat)
                            .accessibilityIdentifier("editor.seatField")
                    }
                    tappableFieldRow("Travelers (one per line)", key: "travelers", field: .travelers) {
                        TextField("Traveler names", text: $travelersText, axis: .vertical)
                            .lineLimit(2...5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .focused($focusedField, equals: .travelers)
                            .accessibilityIdentifier("editor.travelersField")
                    }
                    tappableFieldRow("Notes", key: "notes", field: .notes) {
                        TextField("Terminal, check-in details, etc.", text: $notes, axis: .vertical)
                            .lineLimit(2...6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .focused($focusedField, equals: .notes)
                            .accessibilityIdentifier("editor.notesField")
                    }
                }

                if existing != nil, onDelete != nil {
                    Section {
                        Button(role: .destructive) {
                            showDeleteConfirm = true
                        } label: {
                            HStack {
                                Spacer()
                                Label("Remove item", systemImage: "trash")
                                    .fontWeight(.semibold)
                                Spacer()
                            }
                        }
                        .accessibilityIdentifier("editor.removeItemButton")
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(TriptychTheme.bg)
            .navigationTitle(existing == nil ? "Add to Trip" : "Edit Reservation")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("editor.cancelButton")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(existing == nil ? "Add" : "Save") {
                        save()
                    }
                    .fontWeight(.semibold)
                    .disabled(isSaving || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("editor.saveButton")
                }
            }
            .sheet(isPresented: $showStartTzPicker) {
                TimezonePickerSheet(selection: $startTz)
            }
            .sheet(isPresented: $showEndTzPicker) {
                TimezonePickerSheet(selection: $endTz)
            }
            .confirmationDialog("Remove this item?", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
                Button("Remove item", role: .destructive) {
                    guard let existing, let onDelete else { return }
                    isSaving = true
                    Task {
                        do {
                            try await onDelete(existing.id)
                            await MainActor.run { dismiss() }
                        } catch {
                            await MainActor.run {
                                validationError = error.localizedDescription
                                isSaving = false
                            }
                        }
                    }
                }
                Button("Cancel", role: .cancel) {}
            }
        }
    }

    private func tappableFieldRow<Content: View>(
        _ label: String,
        key: String,
        field: EditorField,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            fieldLabel(label, key: key)
            content()
                .padding(.vertical, 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            focusedField = field
        }
    }

    private func fieldLabel(_ label: String, key: String) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(TriptychTheme.Typography.small)
                .foregroundStyle(TriptychTheme.muted)
            if editedSet.contains(key) {
                Text("· edited")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(TriptychTheme.link)
                    .accessibilityIdentifier("editor.editedBadge.\(key)")
            }
        }
    }

    private func save() {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else {
            let msg = "Title is required."
            validationError = msg
            UIAccessibility.post(notification: .announcement, argument: msg)
            return
        }

        let startLocal = Self.localDateTime(fromPickerDate: startDate)
        let endLocal: LocalDateTime? = hasEndDate ? Self.localDateTime(fromPickerDate: endDate) : nil
        let cleanStartTz = cleanOptional(startTz)
        let cleanEndTz = hasEndDate ? cleanOptional(endTz) : nil

        // Validate end >= start (instant-aware when both IANA zones are valid, else naive wall-clock)
        if let endLocal {
            if let sInst = startLocal.toInstant(timeZoneIdentifier: cleanStartTz),
               let eInst = endLocal.toInstant(timeZoneIdentifier: cleanEndTz ?? cleanStartTz) {
                if eInst < sInst {
                    let msg = "End time must be on or after start time."
                    validationError = msg
                    UIAccessibility.post(notification: .announcement, argument: msg)
                    return
                }
            } else if endLocal < startLocal {
                let msg = "End time must be on or after start time."
                validationError = msg
                UIAccessibility.post(notification: .announcement, argument: msg)
                return
            }
        }

        let travelers = travelersText
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let fields = ReservationFields(
            kind: kind,
            title: trimmedTitle,
            provider: cleanOptional(provider),
            confirmationCode: cleanOptional(confirmationCode),
            startLocal: startLocal,
            startTz: cleanStartTz,
            endLocal: endLocal,
            endTz: cleanEndTz,
            startLocation: cleanOptional(startLocation),
            endLocation: cleanOptional(endLocation),
            address: cleanOptional(address),
            city: cleanOptional(city),
            serviceNumber: cleanOptional(serviceNumber),
            seat: cleanOptional(seat),
            travelers: travelers,
            notes: cleanOptional(notes)
        )

        validationError = nil
        isSaving = true

        Task {
            do {
                if let existing {
                    let normalizedOriginal = Self.normalized(existing.fields)
                    let patch = ReservationPatch.diff(from: normalizedOriginal, to: fields)
                    if !patch.isEmpty {
                        try await onSavePatch(existing.id, patch)
                    }
                } else {
                    let ingest = selectedIngestId.isEmpty ? nil : selectedIngestId
                    try await onSaveAdd(fields, ingest)
                }
                await MainActor.run { dismiss() }
            } catch {
                await MainActor.run {
                    validationError = error.localizedDescription
                    isSaving = false
                }
            }
        }
    }

    private static let wallClockTimeZone = TimeZone(secondsFromGMT: 0)!

    private func cleanOptional(_ raw: String) -> String? {
        Self.cleanOptionalStatic(raw)
    }

    private static func cleanOptionalStatic(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// Normalizes stored fields with the same trimming rules as the form so untouched fields
    /// with legacy whitespace never produce spurious `· edited` patches.
    private static func normalized(_ f: ReservationFields) -> ReservationFields {
        ReservationFields(
            kind: f.kind,
            title: f.title.trimmingCharacters(in: .whitespacesAndNewlines),
            provider: cleanOptionalStatic(f.provider),
            confirmationCode: cleanOptionalStatic(f.confirmationCode),
            startLocal: f.startLocal,
            startTz: cleanOptionalStatic(f.startTz),
            endLocal: f.endLocal,
            endTz: f.endLocal != nil ? cleanOptionalStatic(f.endTz) : nil,
            startLocation: cleanOptionalStatic(f.startLocation),
            endLocation: cleanOptionalStatic(f.endLocation),
            address: cleanOptionalStatic(f.address),
            city: cleanOptionalStatic(f.city),
            serviceNumber: cleanOptionalStatic(f.serviceNumber),
            seat: cleanOptionalStatic(f.seat),
            travelers: f.travelers.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty },
            notes: cleanOptionalStatic(f.notes)
        )
    }

    /// Maps wall-clock `LocalDateTime` components to a `Date` in GMT (DST-free) so
    /// DatePicker displays the exact wall-clock time without ever shifting across DST gaps.
    private static func wallClockPickerDate(from local: LocalDateTime) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = wallClockTimeZone
        return cal.date(from: DateComponents(
            year: local.year,
            month: local.month,
            day: local.day,
            hour: local.hour,
            minute: local.minute
        )) ?? Date()
    }

    private static func localDateTime(fromPickerDate date: Date) -> LocalDateTime {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = wallClockTimeZone
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        return LocalDateTime(
            year: c.year ?? 2026,
            month: c.month ?? 1,
            day: c.day ?? 1,
            hour: c.hour ?? 0,
            minute: c.minute ?? 0
        )
    }
}
