import SwiftUI
import TriptychCore

/// Settings sheet: Account header, App Settings (Appearance + Diagnostics), Passkeys,
/// Sending addresses (with verification code + mailto: helper), Eval-set sharing toggle,
/// and Sign Out with non-empty queue warning.
public struct AccountView: View {
    @Bindable public var model: AppModel
    public let skipInitialRefresh: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var passkeyName: String = ""
    @State private var newSenderEmail: String = ""
    @State private var latestVerification: SenderVerificationResponse?
    @State private var isLoading: Bool = false
    @State private var isMutating: Bool = false
    @State private var errorMessage: String?
    @State private var showUnsyncedSignOutAlert: Bool = false
    @State private var showSignOutConfirm: Bool = false

    public init(model: AppModel, skipInitialRefresh: Bool = false) {
        self.model = model
        self.skipInitialRefresh = skipInitialRefresh
    }

    private var signedInEmail: String {
        if let info = model.store.accountInfo {
            return info.email
        }
        if case .signedIn(let user) = model.store.authState {
            return user.email
        }
        return ""
    }

    private var isOnline: Bool {
        model.store.syncStatus.isOnline
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    accountHeaderCard

                    if let errorMessage {
                        Text(errorMessage)
                            .font(TriptychTheme.Typography.small)
                            .foregroundStyle(TriptychTheme.dangerText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .triptychCard(accentBorder: TriptychTheme.danger)
                    }

                    appSettingsCard
                    passkeysCard
                    sendersCard

                    if model.store.accountInfo?.evalSharingAvailable == true || model.store.evalSharingAvailable {
                        evalSharingCard
                    }

                    signOutCard
                }
                .padding(16)
            }
            .background(TriptychTheme.bg)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("account.doneButton")
                }
            }
            .task {
                await refreshAccount()
            }
            .confirmationDialog(
                "You have unsynced offline changes",
                isPresented: $showUnsyncedSignOutAlert,
                titleVisibility: .visible
            ) {
                if isOnline {
                    Button("Sync now") {
                        Task {
                            await model.performSignOut(discardUnsynced: false)
                            if !model.store.hasUnsyncedChanges {
                                dismiss()
                            } else {
                                errorMessage = "Some changes could not be synced yet. Review them in Sync Status or sign out and discard."
                            }
                        }
                    }
                }
                Button("Sign out & discard unsynced changes", role: .destructive) {
                    Task {
                        await model.performSignOut(discardUnsynced: true)
                        dismiss()
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                let pending = model.store.syncStatus.totalPendingCount
                let failed = model.store.syncStatus.totalFailedCount
                Text("There are \(pending) pending and \(failed) failed offline changes. Signing out without syncing will discard them.")
            }
            .confirmationDialog("Sign out of Triptych?", isPresented: $showSignOutConfirm, titleVisibility: .visible) {
                Button("Sign out", role: .destructive) {
                    Task {
                        await model.performSignOut(discardUnsynced: true)
                        dismiss()
                    }
                }
                Button("Cancel", role: .cancel) {}
            }
        }
    }

    // MARK: - Cards

    private var accountHeaderCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                BrandMarkView(size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(signedInEmail.isEmpty ? "Signed in" : signedInEmail)
                        .font(TriptychTheme.Typography.tripCardName)
                        .foregroundStyle(TriptychTheme.ink)
                    Text(model.store.serverURL.host ?? model.store.serverURL.absoluteString)
                        .font(TriptychTheme.Typography.mono)
                        .foregroundStyle(TriptychTheme.muted)
                }
                Spacer()
                if isLoading {
                    ProgressView()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .triptychCard()
    }

    private var passkeysCard: some View {
        let passkeys = model.store.accountInfo?.passkeys ?? []
        return VStack(alignment: .leading, spacing: 12) {
            Text("Passkeys")
                .font(TriptychTheme.Typography.sectionTitle)
                .foregroundStyle(TriptychTheme.ink)

            if !isOnline && passkeys.isEmpty {
                Text("Connect to the internet to view and manage your passkeys.")
                    .font(TriptychTheme.Typography.small)
                    .foregroundStyle(TriptychTheme.muted)
            } else {
                ForEach(passkeys) { pk in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(pk.name)
                                    .font(TriptychTheme.Typography.bodyBold)
                                    .foregroundStyle(TriptychTheme.ink)
                                if pk.backedUp {
                                    StatusBadge(
                                        text: "synced",
                                        background: TriptychTheme.badgeNeutralBg,
                                        foreground: TriptychTheme.badgeNeutralFg
                                    )
                                }
                            }
                            let tz = model.store.dateProvider.timeZone
                            let lastUsed = pk.lastUsedAt.map { "last used \(TriptychFormatters.shortDate($0, timeZone: tz))" } ?? "never used"
                            Text("Added \(TriptychFormatters.shortDate(pk.createdAt, timeZone: tz)) · \(lastUsed)")
                                .font(.system(size: 12))
                                .foregroundStyle(TriptychTheme.muted)
                        }
                        Spacer()
                        if passkeys.count > 1 {
                            Button("Remove") {
                                runMutation {
                                    try await model.store.deletePasskey(id: pk.id)
                                    model.showToast("Removed passkey")
                                }
                            }
                            .font(TriptychTheme.Typography.small.weight(.semibold))
                            .foregroundStyle(TriptychTheme.dangerText)
                            .disabled(!isOnline || isMutating)
                        }
                    }
                    if pk.id != passkeys.last?.id {
                        Divider().overlay(TriptychTheme.line)
                    }
                }
            }

            Text("Add a second passkey so losing one device doesn't lock you out.")
                .font(TriptychTheme.Typography.small)
                .foregroundStyle(TriptychTheme.muted)

            HStack(spacing: 8) {
                TextField("Name, e.g. iPhone", text: $passkeyName)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 9)
                    .background(TriptychTheme.bg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(TriptychTheme.line, lineWidth: 1)
                    }
                    .accessibilityIdentifier("account.passkeyNameField")

                Button("Add passkey") {
                    let name = passkeyName.trimmingCharacters(in: .whitespacesAndNewlines)
                    runMutation {
                        _ = try await model.store.registerPasskey(
                            name: name.isEmpty ? "iPhone" : name,
                            anchor: AppModel.keyWindow()
                        )
                        passkeyName = ""
                        model.showToast("Added passkey")
                    }
                }
                .buttonStyle(TriptychPrimaryButtonStyle())
                .disabled(!isOnline || isMutating)
                .accessibilityIdentifier("account.addPasskeyButton")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .triptychCard()
    }

    private var sendersCard: some View {
        let info = model.store.accountInfo
        let senders = info?.senders ?? []
        let pending = info?.pendingSenders ?? []
        let inbound = info?.inboundAddress ?? model.store.inboundAddress

        return VStack(alignment: .leading, spacing: 12) {
            Text("Sending addresses")
                .font(TriptychTheme.Typography.sectionTitle)
                .foregroundStyle(TriptychTheme.ink)

            if let inbound, !inbound.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Bookings forwarded from these addresses are filed in your account:")
                        .font(TriptychTheme.Typography.small)
                        .foregroundStyle(TriptychTheme.muted)
                    CopyableCodeView(value: inbound, accessibilityID: "account.inboundAddress")
                }
            }

            if !senders.isEmpty {
                ForEach(senders) { sender in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(sender.email)
                                .font(TriptychTheme.Typography.bodyBold)
                                .foregroundStyle(TriptychTheme.ink)
                            Text("Added \(TriptychFormatters.shortDate(sender.createdAt, timeZone: model.store.dateProvider.timeZone))\(sender.verifiedAt == nil ? " · awaiting first forwarded booking" : "")")
                                .font(.system(size: 12))
                                .foregroundStyle(TriptychTheme.muted)
                        }
                        Spacer()
                        if senders.count > 1 {
                            Button("Remove") {
                                runMutation {
                                    try await model.store.removeSender(email: sender.email)
                                    model.showToast("Removed sending address")
                                }
                            }
                            .font(TriptychTheme.Typography.small.weight(.semibold))
                            .foregroundStyle(TriptychTheme.dangerText)
                            .disabled(!isOnline || isMutating)
                        }
                    }
                }
            }

            if !pending.isEmpty {
                Divider().overlay(TriptychTheme.line)
                ForEach(pending) { p in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(p.email)
                                .font(TriptychTheme.Typography.bodyBold)
                                .foregroundStyle(TriptychTheme.ink)
                            StatusBadge(
                                text: "unverified",
                                background: TriptychTheme.warningBg,
                                foreground: TriptychTheme.warningFg
                            )
                            Spacer()
                            Button("Cancel") {
                                runMutation {
                                    try await model.store.removeSender(email: p.email)
                                }
                            }
                            .font(TriptychTheme.Typography.small.weight(.semibold))
                            .foregroundStyle(TriptychTheme.dangerText)
                            .disabled(!isOnline || isMutating)
                        }

                        if let v = latestVerification, v.email.lowercased() == p.email.lowercased() {
                            let target = v.inboundAddress ?? inbound ?? ""
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Send an email from \(p.email) to \(target) with this code in the subject:")
                                    .font(TriptychTheme.Typography.small)
                                    .foregroundStyle(TriptychTheme.ink)
                                CopyableCodeView(value: v.code)
                                if let mailtoURL = makeMailtoURL(to: target, subject: "Verify \(v.code)") {
                                    Button {
                                        openURL(mailtoURL)
                                    } label: {
                                        Label("Write verification email", systemImage: "envelope")
                                    }
                                    .buttonStyle(TriptychSecondaryButtonStyle())
                                }
                            }
                        } else {
                            Text("Waiting for verification email until \(TriptychFormatters.alertTimestamp(p.expiresAt, timeZone: model.store.dateProvider.timeZone))")
                                .font(.system(size: 12))
                                .foregroundStyle(TriptychTheme.muted)
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                TextField("another@example.com", text: $newSenderEmail)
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
                    .accessibilityIdentifier("account.addSenderField")

                Button("Add") {
                    let email = newSenderEmail.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !email.isEmpty else { return }
                    runMutation {
                        let resp = try await model.store.addSender(email: email)
                        latestVerification = resp
                        newSenderEmail = ""
                    }
                }
                .buttonStyle(TriptychSecondaryButtonStyle())
                .disabled(!isOnline || isMutating || newSenderEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("account.addSenderButton")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .triptychCard()
    }

    private var evalSharingCard: some View {
        let evalInfo = model.store.accountInfo?.evalSharing
        let isEnabled = evalInfo != nil

        return VStack(alignment: .leading, spacing: 10) {
            Text("Eval set")
                .font(TriptychTheme.Typography.sectionTitle)
                .foregroundStyle(TriptychTheme.ink)

            Text("Share forwarded bookings and corrections with the private evaluation set used to improve extraction accuracy.")
                .font(TriptychTheme.Typography.small)
                .foregroundStyle(TriptychTheme.muted)

            if let evalInfo {
                Text("Sharing since \(TriptychFormatters.shortDate(evalInfo.since, timeZone: model.store.dateProvider.timeZone)) · \(evalInfo.copied) of \(evalInfo.total) copied.")
                    .font(TriptychTheme.Typography.small)
                    .foregroundStyle(TriptychTheme.ink)
            }

            Toggle(isOn: Binding(
                get: { isEnabled },
                set: { newValue in
                    runMutation {
                        try await model.store.setEvalSharing(newValue)
                        model.showToast(newValue ? "Enabled eval sharing" : "Stopped eval sharing")
                    }
                }
            )) {
                Text("Share my bookings")
                    .font(TriptychTheme.Typography.bodyBold)
                    .foregroundStyle(TriptychTheme.ink)
            }
            .tint(TriptychTheme.accent)
            .disabled(!isOnline || isMutating)
            .accessibilityIdentifier("account.evalSharingToggle")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .triptychCard()
    }

    private var appSettingsCard: some View {
        NavigationLink {
            AppSettingsView(model: model)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(TriptychTheme.link)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text("App Settings")
                        .font(TriptychTheme.Typography.bodyBold)
                        .foregroundStyle(TriptychTheme.ink)
                    Text("Appearance: \(model.themePreference.displayName) · Diagnostics")
                        .font(TriptychTheme.Typography.small)
                        .foregroundStyle(TriptychTheme.muted)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TriptychTheme.muted)
            }
            .triptychCard()
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("settings.appSettingsButton")
    }

    private var signOutCard: some View {
        Button {
            Task {
                if await model.checkHasUnsyncedChangesForSignOut() {
                    showUnsyncedSignOutAlert = true
                } else {
                    showSignOutConfirm = true
                }
            }
        } label: {
            HStack {
                Spacer()
                Text("Sign out")
                Spacer()
            }
        }
        .buttonStyle(TriptychDangerButtonStyle())
        .accessibilityIdentifier("account.signOutButton")
    }

    // MARK: - Helpers

    private func refreshAccount() async {
        guard !skipInitialRefresh, isOnline else { return }
        isLoading = true
        defer { isLoading = false }
        _ = try? await model.store.loadAccountInfo()
    }

    private func runMutation(_ work: @escaping () async throws -> Void) {
        isMutating = true
        errorMessage = nil
        Task {
            do {
                try await work()
            } catch {
                errorMessage = error.localizedDescription
            }
            isMutating = false
        }
    }

    private func makeMailtoURL(to address: String, subject: String) -> URL? {
        var comps = URLComponents()
        comps.scheme = "mailto"
        comps.path = address
        comps.queryItems = [URLQueryItem(name: "subject", value: subject)]
        return comps.url
    }
}
