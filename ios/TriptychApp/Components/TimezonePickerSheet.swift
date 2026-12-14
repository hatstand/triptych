import SwiftUI

/// Searchable IANA timezone picker used in `ReservationEditorSheet`.
public struct TimezonePickerSheet: View {
    @Binding public var selection: String
    @Environment(\.dismiss) private var dismiss
    @State private var query: String = ""

    private static let allIdentifiers: [String] = TimeZone.knownTimeZoneIdentifiers.sorted()

    private static let commonIdentifiers: [String] = [
        "UTC",
        "Europe/London",
        "Europe/Paris",
        "Europe/Berlin",
        "Europe/Lisbon",
        "Europe/Madrid",
        "Europe/Rome",
        "Europe/Zurich",
        "America/New_York",
        "America/Chicago",
        "America/Denver",
        "America/Los_Angeles",
        "America/Toronto",
        "Asia/Tokyo",
        "Asia/Singapore",
        "Asia/Hong_Kong",
        "Asia/Dubai",
        "Australia/Sydney",
    ]

    public init(selection: Binding<String>) {
        self._selection = selection
    }

    private var filtered: [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return Self.allIdentifiers
        }
        let needle = trimmed.lowercased().replacingOccurrences(of: " ", with: "_")
        return Self.allIdentifiers.filter { id in
            id.lowercased().contains(needle)
                || id.replacingOccurrences(of: "_", with: " ").lowercased().contains(trimmed.lowercased())
        }
    }

    public var body: some View {
        NavigationStack {
            List {
                if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if !selection.isEmpty {
                        Section {
                            Button(role: .destructive) {
                                selection = ""
                                dismiss()
                            } label: {
                                Label("Clear timezone (infer automatically)", systemImage: "xmark.circle")
                            }
                            .accessibilityIdentifier("timezone.clear")
                        }
                    }

                    Section("Common") {
                        ForEach(Self.commonIdentifiers, id: \.self) { id in
                            row(for: id)
                        }
                    }
                }

                Section(query.isEmpty ? "All IANA Timezones" : "Matches") {
                    ForEach(filtered, id: \.self) { id in
                        row(for: id)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(TriptychTheme.bg)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search city or zone (e.g. Europe/Lisbon)")
            .navigationTitle("Select Timezone")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("timezone.cancel")
                }
            }
        }
    }

    private func row(for identifier: String) -> some View {
        Button {
            selection = identifier
            dismiss()
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(identifier)
                        .font(TriptychTheme.Typography.body)
                        .foregroundStyle(TriptychTheme.ink)
                    if let tz = TimeZone(identifier: identifier) {
                        Text(offsetSummary(for: tz))
                            .font(TriptychTheme.Typography.small)
                            .foregroundStyle(TriptychTheme.muted)
                    }
                }
                Spacer()
                if selection == identifier {
                    Image(systemName: "checkmark")
                        .fontWeight(.semibold)
                        .foregroundStyle(TriptychTheme.link)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("timezone.row.\(identifier)")
    }

    private func offsetSummary(for tz: TimeZone) -> String {
        let abbr = tz.abbreviation() ?? ""
        let seconds = tz.secondsFromGMT()
        let hours = seconds / 3600
        let minutes = abs(seconds % 3600) / 60
        let sign = seconds >= 0 ? "+" : "-"
        let gmt = minutes == 0
            ? "UTC\(sign)\(abs(hours))"
            : String(format: "UTC%@%d:%02d", sign, abs(hours), minutes)
        return abbr.isEmpty ? gmt : "\(abbr) · \(gmt)"
    }
}
