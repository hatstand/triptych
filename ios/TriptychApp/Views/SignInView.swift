import SwiftUI

/// Native Passkey sign-in screen, also used in 401 re-auth mode while preserving offline queued edits.
public struct SignInView: View {
    public let initialServerURL: String
    public let isReauthRequired: Bool
    public let pendingMutationCount: Int
    public let isSigningIn: Bool
    public let errorMessage: String?
    public let onSignIn: @Sendable (String) async -> Void

    @State private var serverURLText: String
    @State private var showServerEditor: Bool = false
    @Environment(\.openURL) private var openURL

    public init(
        initialServerURL: String = "https://triptych.purplehatstands.com",
        isReauthRequired: Bool = false,
        pendingMutationCount: Int = 0,
        isSigningIn: Bool = false,
        errorMessage: String? = nil,
        onSignIn: @escaping @Sendable (String) async -> Void
    ) {
        self.initialServerURL = initialServerURL
        self.isReauthRequired = isReauthRequired
        self.pendingMutationCount = pendingMutationCount
        self.isSigningIn = isSigningIn
        self.errorMessage = errorMessage
        self.onSignIn = onSignIn
        self._serverURLText = State(initialValue: initialServerURL)
    }

    private var normalizedServerURL: URL? {
        var raw = serverURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty { return nil }
        if !raw.contains("://") {
            raw = "https://\(raw)"
        }
        while raw.hasSuffix("/") {
            raw.removeLast()
        }
        guard let url = URL(string: raw), let scheme = url.scheme, (scheme == "https" || scheme == "http"), url.host != nil else {
            return nil
        }
        return url
    }

    private var signupURL: URL? {
        normalizedServerURL?.appendingPathComponent("signup")
    }

    public var body: some View {
        ZStack {
            TriptychTheme.bg.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 24) {
                    VStack(spacing: 12) {
                        BrandMarkView(size: 56)
                        Text("Triptych")
                            .font(.system(size: 28, weight: .bold))
                            .tracking(0.4)
                            .foregroundStyle(TriptychTheme.ink)
                        Text("All your travel plans, offline and organized.")
                            .font(TriptychTheme.Typography.body)
                            .foregroundStyle(TriptychTheme.muted)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.top, 44)

                    if isReauthRequired {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(TriptychTheme.warningFg)
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Session expired")
                                    .font(TriptychTheme.Typography.bodyBold)
                                    .foregroundStyle(TriptychTheme.ink)
                                if pendingMutationCount > 0 {
                                    Text("Sign in again to sync your \(pendingMutationCount) pending offline \(pendingMutationCount == 1 ? "change" : "changes"). Nothing has been discarded.")
                                        .font(TriptychTheme.Typography.small)
                                        .foregroundStyle(TriptychTheme.muted)
                                } else {
                                    Text("Your session expired. Sign in with your passkey to resume syncing.")
                                        .font(TriptychTheme.Typography.small)
                                        .foregroundStyle(TriptychTheme.muted)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .triptychCard(accentBorder: TriptychTheme.attention)
                        .padding(.horizontal, 20)
                        .accessibilityIdentifier("signin.reauthBanner")
                    }

                    VStack(alignment: .leading, spacing: 14) {
                        Text(isReauthRequired ? "Sign in again" : "Sign in")
                            .font(TriptychTheme.Typography.pageTitle)
                            .foregroundStyle(TriptychTheme.ink)

                        Text("Use the passkey saved for Triptych on this device, iCloud Keychain, or a security key.")
                            .font(TriptychTheme.Typography.body)
                            .foregroundStyle(TriptychTheme.muted)

                        Button {
                            guard let valid = normalizedServerURL else { return }
                            Task { await onSignIn(valid.absoluteString) }
                        } label: {
                            HStack(spacing: 8) {
                                if isSigningIn {
                                    ProgressView()
                                        .tint(.white)
                                } else {
                                    Image(systemName: "person.badge.key.fill")
                                }
                                Text(isSigningIn ? "Signing in…" : "Sign in with Passkey")
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(TriptychPrimaryButtonStyle())
                        .disabled(isSigningIn || normalizedServerURL == nil)
                        .accessibilityIdentifier("signin.passkeyButton")

                        if let errorMessage, !errorMessage.isEmpty {
                            Text(errorMessage)
                                .font(TriptychTheme.Typography.small)
                                .foregroundStyle(TriptychTheme.dangerText)
                                .accessibilityIdentifier("signin.errorMessage")
                        }

                        Divider()
                            .overlay(TriptychTheme.line)
                            .padding(.vertical, 2)

                        VStack(alignment: .leading, spacing: 8) {
                            if isReauthRequired {
                                HStack {
                                    Label("Server", systemImage: "server.rack")
                                        .font(TriptychTheme.Typography.small)
                                        .foregroundStyle(TriptychTheme.muted)
                                    Spacer()
                                    Text(normalizedServerURL?.host ?? serverURLText)
                                        .font(TriptychTheme.Typography.mono)
                                        .foregroundStyle(TriptychTheme.ink)
                                        .lineLimit(1)
                                }
                            } else {
                                Button {
                                    withAnimation(.snappy(duration: 0.2)) {
                                        showServerEditor.toggle()
                                    }
                                } label: {
                                    HStack {
                                        Label("Server", systemImage: "server.rack")
                                            .font(TriptychTheme.Typography.small)
                                            .foregroundStyle(TriptychTheme.muted)
                                        Spacer()
                                        Text(normalizedServerURL?.host ?? serverURLText)
                                            .font(TriptychTheme.Typography.mono)
                                            .foregroundStyle(TriptychTheme.ink)
                                            .lineLimit(1)
                                        Image(systemName: showServerEditor ? "chevron.up" : "chevron.down")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(TriptychTheme.muted)
                                    }
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("signin.serverToggle")

                                if showServerEditor {
                                    TextField("https://triptych.purplehatstands.com", text: $serverURLText)
                                        .font(TriptychTheme.Typography.mono)
                                        .textInputAutocapitalization(.never)
                                        .autocorrectionDisabled()
                                        .keyboardType(.URL)
                                        .submitLabel(.done)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 9)
                                        .background(TriptychTheme.bg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                        .overlay {
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                .strokeBorder(normalizedServerURL == nil ? TriptychTheme.danger : TriptychTheme.line, lineWidth: 1)
                                        }
                                        .accessibilityIdentifier("signin.serverURLField")

                                    if normalizedServerURL == nil {
                                        Text("Enter a valid https:// server URL.")
                                            .font(TriptychTheme.Typography.small)
                                            .foregroundStyle(TriptychTheme.dangerText)
                                    }
                                }
                            }
                        }

                        if !isReauthRequired, let signupURL {
                            HStack(spacing: 4) {
                                Text("No account yet?")
                                    .font(TriptychTheme.Typography.small)
                                    .foregroundStyle(TriptychTheme.muted)
                                Button("Create an account") {
                                    openURL(signupURL)
                                }
                                .font(TriptychTheme.Typography.small.weight(.semibold))
                                .foregroundStyle(TriptychTheme.link)
                                .accessibilityIdentifier("signin.createAccountLink")
                            }
                            .padding(.top, 2)
                        }
                    }
                    .triptychCard()
                    .padding(.horizontal, 20)
                }
                .frame(maxWidth: 440)
                .frame(maxWidth: .infinity)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("signin.screen")
    }
}
