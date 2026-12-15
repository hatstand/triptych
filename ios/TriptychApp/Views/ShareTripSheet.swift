import SwiftUI
import TriptychCore

/// Owner trip sharing sheet: invite/manage people and create/copy/share/revoke read-only links.
public struct ShareTripSheet: View {
    @Bindable public var model: AppModel
    public let tripId: String

    @Environment(\.dismiss) private var dismiss
    @State private var inviteEmail: String = ""
    @State private var inviteRole: TripRole = .view
    @State private var newLinkLabel: String = ""
    @State private var expireAfterTrip: Bool = false
    @State private var isWorking: Bool = false
    @State private var errorMessage: String?

    public init(model: AppModel, tripId: String) {
        self.model = model
        self.tripId = tripId
    }

    private var envelope: TripEnvelope? {
        model.store.tripEnvelope(id: tripId)
    }

    private var isOnline: Bool {
        model.store.syncStatus.isOnline
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if !isOnline {
                        HStack(spacing: 10) {
                            Image(systemName: "wifi.slash")
                                .foregroundStyle(TriptychTheme.warningFg)
                            Text("Sharing changes require an internet connection.")
                                .font(TriptychTheme.Typography.small)
                                .foregroundStyle(TriptychTheme.muted)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .triptychCard(accentBorder: TriptychTheme.attention)
                    }

                    if let errorMessage {
                        Text(errorMessage)
                            .font(TriptychTheme.Typography.small)
                            .foregroundStyle(TriptychTheme.dangerText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .triptychCard(accentBorder: TriptychTheme.danger)
                    }

                    peopleSection
                    linksSection
                }
                .padding(16)
            }
            .background(TriptychTheme.bg)
            .navigationTitle("Share Trip")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("share.doneButton")
                }
            }
        }
    }

    // MARK: - People

    private var peopleSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("People")
                .font(TriptychTheme.Typography.sectionTitle)
                .foregroundStyle(TriptychTheme.ink)

            Text("Invite someone by the email address they use with Triptych. Viewers see everything except confirmation codes; editors can also add, edit, and remove bookings.")
                .font(TriptychTheme.Typography.small)
                .foregroundStyle(TriptychTheme.muted)

            if let members = envelope?.members, !members.isEmpty {
                VStack(spacing: 10) {
                    ForEach(members) { member in
                        HStack(alignment: .center, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(member.email)
                                    .font(TriptychTheme.Typography.bodyBold)
                                    .foregroundStyle(TriptychTheme.ink)
                                Text("\(member.accepted ? "Can" : "Invited to") \(member.role == .edit ? "edit" : "view")")
                                    .font(TriptychTheme.Typography.small)
                                    .foregroundStyle(TriptychTheme.muted)
                            }
                            Spacer()
                            Button(member.role == .edit ? "Make viewer" : "Make editor") {
                                let newRole: TripRole = member.role == .edit ? .view : .edit
                                runAction {
                                    _ = try await model.store.inviteMember(tripId: tripId, email: member.email, role: newRole)
                                }
                            }
                            .font(TriptychTheme.Typography.small.weight(.semibold))
                            .foregroundStyle(TriptychTheme.link)
                            .disabled(!isOnline || isWorking)

                            Button("Remove") {
                                runAction {
                                    _ = try await model.store.removeMember(tripId: tripId, email: member.email)
                                }
                            }
                            .font(TriptychTheme.Typography.small.weight(.semibold))
                            .foregroundStyle(TriptychTheme.dangerText)
                            .disabled(!isOnline || isWorking)
                        }
                        if member.id != members.last?.id {
                            Divider().overlay(TriptychTheme.line)
                        }
                    }
                }
                .padding(.vertical, 4)
            }

            VStack(spacing: 8) {
                TextField("friend@example.com", text: $inviteEmail)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.emailAddress)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 9)
                    .background(TriptychTheme.bg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(TriptychTheme.line, lineWidth: 1)
                    }
                    .accessibilityIdentifier("share.inviteEmailField")

                HStack(spacing: 8) {
                    Picker("Role", selection: $inviteRole) {
                        Text("Can view").tag(TripRole.view)
                        Text("Can edit").tag(TripRole.edit)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("share.inviteRolePicker")

                    Button("Invite") {
                        let email = inviteEmail.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !email.isEmpty else { return }
                        runAction {
                            _ = try await model.store.inviteMember(tripId: tripId, email: email, role: inviteRole)
                            inviteEmail = ""
                            model.showToast("Invited \(email)")
                        }
                    }
                    .buttonStyle(TriptychPrimaryButtonStyle())
                    .disabled(!isOnline || isWorking || inviteEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("share.inviteButton")
                }
            }
        }
        .triptychCard()
    }

    // MARK: - Links

    private var linksSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Read-only links")
                .font(TriptychTheme.Typography.sectionTitle)
                .foregroundStyle(TriptychTheme.ink)

            Text("Anyone with a link sees the itinerary without confirmation codes, seats, travelers, or notes.")
                .font(TriptychTheme.Typography.small)
                .foregroundStyle(TriptychTheme.muted)

            if let links = envelope?.links, !links.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(links) { link in
                        let shareURL = link.url(baseURL: model.store.serverURL)
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(link.label?.isEmpty == false ? link.label! : "Link")
                                    .font(TriptychTheme.Typography.bodyBold)
                                    .foregroundStyle(TriptychTheme.ink)
                                Spacer()
                                Button("Revoke") {
                                    runAction {
                                        _ = try await model.store.revokeShareLink(tripId: tripId, linkId: link.id)
                                        model.showToast("Revoked share link")
                                    }
                                }
                                .font(TriptychTheme.Typography.small.weight(.semibold))
                                .foregroundStyle(TriptychTheme.dangerText)
                                .disabled(!isOnline || isWorking)
                            }

                            HStack(spacing: 4) {
                                let tz = model.store.dateProvider.timeZone
                                Text("Made \(TriptychFormatters.shortDate(link.createdAt, timeZone: tz))")
                                if let used = link.lastUsedAt {
                                    Text("· opened \(TriptychFormatters.shortDate(used, timeZone: tz))")
                                } else {
                                    Text("· not opened yet")
                                }
                                if let exp = link.expiresAt {
                                    Text("· expires \(TriptychFormatters.shortDate(exp, timeZone: tz))")
                                }
                            }
                            .font(.system(size: 12))
                            .foregroundStyle(TriptychTheme.muted)

                            HStack(spacing: 8) {
                                CopyableCodeView(value: shareURL.absoluteString, accessibilityID: "share.copyLink.\(link.id)")
                                SwiftUI.ShareLink(item: shareURL) {
                                    Image(systemName: "square.and.arrow.up")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(TriptychTheme.link)
                                        .padding(7)
                                        .background(TriptychTheme.bg, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                        .overlay {
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .strokeBorder(TriptychTheme.line, lineWidth: 1)
                                        }
                                }
                            }
                        }
                        if link.id != links.last?.id {
                            Divider().overlay(TriptychTheme.line)
                        }
                    }
                }
            }

            Divider().overlay(TriptychTheme.line)

            VStack(alignment: .leading, spacing: 10) {
                Text("New link, named for who it's for")
                    .font(TriptychTheme.Typography.small)
                    .foregroundStyle(TriptychTheme.muted)

                HStack(spacing: 8) {
                    TextField("Mum, the Airbnb host…", text: $newLinkLabel)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 9)
                        .background(TriptychTheme.bg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(TriptychTheme.line, lineWidth: 1)
                        }
                        .accessibilityIdentifier("share.linkLabelField")

                    Button("Make link") {
                        let label = newLinkLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                        runAction {
                            _ = try await model.store.createShareLink(tripId: tripId, label: label, expire: expireAfterTrip)
                            newLinkLabel = ""
                            model.showToast("Created share link")
                        }
                    }
                    .buttonStyle(TriptychSecondaryButtonStyle())
                    .disabled(!isOnline || isWorking)
                    .accessibilityIdentifier("share.makeLinkButton")
                }

                Toggle("Stop working a week after the trip", isOn: $expireAfterTrip)
                    .font(TriptychTheme.Typography.small)
                    .foregroundStyle(TriptychTheme.ink)
                    .tint(TriptychTheme.accent)
                    .accessibilityIdentifier("share.expireToggle")
            }
        }
        .triptychCard()
    }

    private func runAction(_ work: @escaping () async throws -> Void) {
        isWorking = true
        errorMessage = nil
        Task {
            do {
                try await work()
            } catch {
                errorMessage = error.localizedDescription
            }
            isWorking = false
        }
    }
}
