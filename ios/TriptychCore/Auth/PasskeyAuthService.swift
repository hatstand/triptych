import AuthenticationServices
import Foundation

// MARK: - Unpadded Base64URL Helpers

public extension Data {
    /// Encodes bytes as RFC 4648 unpadded base64url (`+` → `-`, `/` → `_`, strip `=`).
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Decodes an unpadded (or padded) base64url string.
    init?(base64URLEncoded string: String) {
        var b64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = b64.count % 4
        if remainder > 0 {
            b64.append(String(repeating: "=", count: 4 - remainder))
        }
        self.init(base64Encoded: b64)
    }
}

// MARK: - Exact WebAuthn JSON Contract (docs/ios-app-plan.md §1.3)

public enum WebAuthnPayloadBuilder {
    /// Builds the exact login assertion JSON object expected by `POST /api/v1/auth/login/verify`.
    public static func loginAssertionPayload(
        credentialID: Data,
        rawClientDataJSON: Data,
        rawAuthenticatorData: Data,
        signature: Data,
        userID: Data?
    ) -> [String: Any] {
        let idStr = credentialID.base64URLEncodedString()
        let userHandleValue: Any = {
            if let userID, !userID.isEmpty {
                return userID.base64URLEncodedString()
            }
            return NSNull()
        }()
        return [
            "id": idStr,
            "rawId": idStr,
            "type": "public-key",
            "response": [
                "clientDataJSON": rawClientDataJSON.base64URLEncodedString(),
                "authenticatorData": rawAuthenticatorData.base64URLEncodedString(),
                "signature": signature.base64URLEncodedString(),
                "userHandle": userHandleValue,
            ],
        ]
    }

    /// Builds the exact registration attestation JSON object expected by `POST /api/v1/auth/register/verify`.
    public static func registrationAttestationPayload(
        credentialID: Data,
        rawClientDataJSON: Data,
        rawAttestationObject: Data,
        transports: [String] = ["internal"]
    ) -> [String: Any] {
        let idStr = credentialID.base64URLEncodedString()
        return [
            "id": idStr,
            "rawId": idStr,
            "type": "public-key",
            "response": [
                "clientDataJSON": rawClientDataJSON.base64URLEncodedString(),
                "attestationObject": rawAttestationObject.base64URLEncodedString(),
                "transports": transports,
            ],
        ]
    }
}

// MARK: - Auth Result & Errors

public struct LoginResult: Sendable, Hashable, Codable {
    public let token: String
    public let expiresAt: Date
    public let user: UserProfile

    public init(token: String, expiresAt: Date, user: UserProfile) {
        self.token = token
        self.expiresAt = expiresAt
        self.user = user
    }
}

public struct MeResponse: Sendable, Hashable, Codable {
    public let id: String
    public let email: String
    public let waitlisted: Bool
    public let inboundAddress: String?
    public let evalSharingAvailable: Bool

    public var userProfile: UserProfile {
        UserProfile(id: id, email: email, waitlisted: waitlisted)
    }
}

public enum AuthServiceError: Error, LocalizedError, Sendable {
    case cancelled
    case invalidResponse(String)
    case untrustedRelyingParty(rpId: String, serverHost: String)
    case insecureServerURL(String)
    case serverError(statusCode: Int, message: String)
    case missingPresentationAnchor
    case notAuthenticated

    public var errorDescription: String? {
        switch self {
        case .cancelled:
            return "Sign-in was cancelled."
        case .invalidResponse(let msg):
            return "Invalid authentication response: \(msg)"
        case .untrustedRelyingParty(let rpId, let serverHost):
            return "Server host '\(serverHost)' is not authorized for Passkey relying party '\(rpId)'."
        case .insecureServerURL(let url):
            return "Passkey sign-in requires HTTPS (got '\(url)')."
        case .serverError(_, let message):
            return message
        case .missingPresentationAnchor:
            return "No active window available for Passkey prompt."
        case .notAuthenticated:
            return "You need to sign in first."
        }
    }
}

/// Validates that a server-supplied WebAuthn `rpId` is legitimately bound to `serverURL`
/// so a malicious custom server cannot phish assertions for another relying party (e.g., `purplehatstands.com`).
public enum WebAuthnRPValidator {
    public static func validate(rpId: String, serverURL: URL) throws {
        let scheme = (serverURL.scheme ?? "").lowercased()
        guard let rawHost = serverURL.host, !rawHost.isEmpty else {
            throw AuthServiceError.invalidResponse("Server URL is missing a host.")
        }
        let host = rawHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))

        let isLocalhost = (host == "localhost" || host == "127.0.0.1")
        #if DEBUG
        let schemeAllowed = (scheme == "https") || (scheme == "http" && isLocalhost)
        #else
        let schemeAllowed = (scheme == "https")
        #endif
        guard schemeAllowed else {
            throw AuthServiceError.insecureServerURL(serverURL.absoluteString)
        }

        let trimmedRP = rpId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmedRP.isEmpty,
              !trimmedRP.hasPrefix("."),
              !trimmedRP.hasSuffix("."),
              !trimmedRP.contains("/"),
              !trimmedRP.contains(":"),
              !trimmedRP.contains("..") else {
            throw AuthServiceError.untrustedRelyingParty(rpId: rpId, serverHost: host)
        }

        guard host == trimmedRP || host.hasSuffix("." + trimmedRP) else {
            throw AuthServiceError.untrustedRelyingParty(rpId: trimmedRP, serverHost: host)
        }
    }
}

// MARK: - AuthProviding Protocol

public protocol AuthProviding: Sendable {
    func signInWithPasskey(serverURL: URL, anchor: ASPresentationAnchor?) async throws -> LoginResult
    func registerPasskey(serverURL: URL, bearerToken: String, name: String, anchor: ASPresentationAnchor?) async throws -> PasskeyInfo
    func fetchMe(serverURL: URL, bearerToken: String) async throws -> MeResponse
    func logout(serverURL: URL, bearerToken: String) async throws
}

// MARK: - Native Passkey Auth Service

public final class PasskeyAuthService: AuthProviding, Sendable {
    private let session: URLSession

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.default
            config.urlCache = nil
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: config)
        }
    }

    public func signInWithPasskey(serverURL: URL, anchor: ASPresentationAnchor?) async throws -> LoginResult {
        // 1. Fetch ceremony options from server
        let optionsURL = serverURL.appendingPathComponent("api/v1/auth/login/options")
        var req = URLRequest(url: optionsURL)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("{}".utf8)

        let (data, resp) = try await session.data(for: req)
        try validateHTTP(resp, data: data)

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ceremonyState = json["ceremony_state"] as? String,
              let options = json["options"] as? [String: Any],
              let rpId = options["rpId"] as? String,
              let challengeStr = options["challenge"] as? String,
              let challenge = Data(base64URLEncoded: challengeStr) else {
            throw AuthServiceError.invalidResponse("Missing rpId, challenge, or ceremony_state")
        }

        try WebAuthnRPValidator.validate(rpId: rpId, serverURL: serverURL)

        // 2. Run native ASAuthorization passkey assertion on MainActor
        let assertion = try await performAssertion(
            rpId: rpId,
            challenge: challenge,
            allowCredentials: options["allowCredentials"] as? [[String: Any]],
            anchor: anchor
        )

        // 3. Verify assertion with backend
        let credentialPayload = WebAuthnPayloadBuilder.loginAssertionPayload(
            credentialID: assertion.credentialID,
            rawClientDataJSON: assertion.rawClientDataJSON,
            rawAuthenticatorData: assertion.rawAuthenticatorData,
            signature: assertion.signature,
            userID: assertion.userID
        )
        let verifyBody: [String: Any] = [
            "ceremony_state": ceremonyState,
            "credential": credentialPayload,
        ]
        let verifyURL = serverURL.appendingPathComponent("api/v1/auth/login/verify")
        var verifyReq = URLRequest(url: verifyURL)
        verifyReq.httpMethod = "POST"
        verifyReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        verifyReq.httpBody = try JSONSerialization.data(withJSONObject: verifyBody)

        let (vData, vResp) = try await session.data(for: verifyReq)
        try validateHTTP(vResp, data: vData)
        return try TriptychJSON.makeDecoder().decode(LoginResult.self, from: vData)
    }

    public func registerPasskey(
        serverURL: URL,
        bearerToken: String,
        name: String,
        anchor: ASPresentationAnchor?
    ) async throws -> PasskeyInfo {
        let optionsURL = serverURL.appendingPathComponent("api/v1/auth/register/options")
        var req = URLRequest(url: optionsURL)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        req.httpBody = Data("{}".utf8)

        let (data, resp) = try await session.data(for: req)
        try validateHTTP(resp, data: data)

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ceremonyState = json["ceremony_state"] as? String,
              let options = json["options"] as? [String: Any],
              let rp = options["rp"] as? [String: Any],
              let rpId = rp["id"] as? String,
              let challengeStr = options["challenge"] as? String,
              let challenge = Data(base64URLEncoded: challengeStr),
              let userDict = options["user"] as? [String: Any],
              let userIdStr = userDict["id"] as? String,
              let userIdData = Data(base64URLEncoded: userIdStr),
              let userName = userDict["name"] as? String else {
            throw AuthServiceError.invalidResponse("Missing registration options fields")
        }

        try WebAuthnRPValidator.validate(rpId: rpId, serverURL: serverURL)

        let registration = try await performRegistration(
            rpId: rpId,
            challenge: challenge,
            userName: userName,
            userID: userIdData,
            anchor: anchor
        )

        guard let attestationObject = registration.rawAttestationObject else {
            throw AuthServiceError.invalidResponse("Missing attestationObject from authenticator")
        }

        let credentialPayload = WebAuthnPayloadBuilder.registrationAttestationPayload(
            credentialID: registration.credentialID,
            rawClientDataJSON: registration.rawClientDataJSON,
            rawAttestationObject: attestationObject
        )
        let verifyBody: [String: Any] = [
            "ceremony_state": ceremonyState,
            "credential": credentialPayload,
            "name": name,
        ]
        let verifyURL = serverURL.appendingPathComponent("api/v1/auth/register/verify")
        var verifyReq = URLRequest(url: verifyURL)
        verifyReq.httpMethod = "POST"
        verifyReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        verifyReq.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        verifyReq.httpBody = try JSONSerialization.data(withJSONObject: verifyBody)

        let (vData, vResp) = try await session.data(for: verifyReq)
        try validateHTTP(vResp, data: vData)
        return try TriptychJSON.makeDecoder().decode(PasskeyInfo.self, from: vData)
    }

    public func fetchMe(serverURL: URL, bearerToken: String) async throws -> MeResponse {
        let url = serverURL.appendingPathComponent("api/v1/auth/me")
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await session.data(for: req)
        try validateHTTP(resp, data: data)
        return try TriptychJSON.makeDecoder().decode(MeResponse.self, from: data)
    }

    public func logout(serverURL: URL, bearerToken: String) async throws {
        let url = serverURL.appendingPathComponent("api/v1/auth/logout")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode == 401 {
            return
        }
        try validateHTTP(resp, data: data)
    }

    // MARK: - ASAuthorization Execution

    @MainActor
    private func performAssertion(
        rpId: String,
        challenge: Data,
        allowCredentials: [[String: Any]]?,
        anchor: ASPresentationAnchor?
    ) async throws -> ASAuthorizationPlatformPublicKeyCredentialAssertion {
        let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: rpId)
        let request = provider.createCredentialAssertionRequest(challenge: challenge)
        request.userVerificationPreference = .required
        if let allowCredentials {
            request.allowedCredentials = allowCredentials.compactMap { entry in
                guard let idStr = entry["id"] as? String, let data = Data(base64URLEncoded: idStr) else {
                    return nil
                }
                return ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: data)
            }
        }
        let coordinator = PasskeyCoordinator(anchor: anchor)
        let auth = try await coordinator.perform(requests: [request])
        guard let assertion = auth.credential as? ASAuthorizationPlatformPublicKeyCredentialAssertion else {
            throw AuthServiceError.invalidResponse("Unexpected credential type")
        }
        return assertion
    }

    @MainActor
    private func performRegistration(
        rpId: String,
        challenge: Data,
        userName: String,
        userID: Data,
        anchor: ASPresentationAnchor?
    ) async throws -> ASAuthorizationPlatformPublicKeyCredentialRegistration {
        let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: rpId)
        let request = provider.createCredentialRegistrationRequest(
            challenge: challenge,
            name: userName,
            userID: userID
        )
        request.userVerificationPreference = .required
        let coordinator = PasskeyCoordinator(anchor: anchor)
        let auth = try await coordinator.perform(requests: [request])
        guard let reg = auth.credential as? ASAuthorizationPlatformPublicKeyCredentialRegistration else {
            throw AuthServiceError.invalidResponse("Unexpected credential type")
        }
        return reg
    }

    private func validateHTTP(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else {
            throw AuthServiceError.invalidResponse("Non-HTTP response")
        }
        guard (200...299).contains(http.statusCode) else {
            let message = Self.extractErrorMessage(from: data) ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw AuthServiceError.serverError(statusCode: http.statusCode, message: message)
        }
    }

    private static func extractErrorMessage(from data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (obj["detail"] as? String) ?? (obj["error"] as? String) ?? (obj["message"] as? String)
    }
}

@MainActor
private final class PasskeyCoordinator: NSObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    private let anchor: ASPresentationAnchor?
    private var continuation: CheckedContinuation<ASAuthorization, Error>?
    private var controller: ASAuthorizationController?

    init(anchor: ASPresentationAnchor?) {
        self.anchor = anchor
    }

    func perform(requests: [ASAuthorizationRequest]) async throws -> ASAuthorization {
        guard anchor != nil else {
            throw AuthServiceError.missingPresentationAnchor
        }
        return try await withCheckedThrowingContinuation { cont in
            self.continuation = cont
            let ctrl = ASAuthorizationController(authorizationRequests: requests)
            ctrl.delegate = self
            ctrl.presentationContextProvider = self
            self.controller = ctrl
            ctrl.performRequests()
        }
    }

    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        anchor!
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        continuation?.resume(returning: authorization)
        continuation = nil
        self.controller = nil
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
        if let authError = error as? ASAuthorizationError, authError.code == .canceled {
            continuation?.resume(throwing: AuthServiceError.cancelled)
        } else {
            continuation?.resume(throwing: error)
        }
        continuation = nil
        self.controller = nil
    }
}

/// Test/DEBUG auth provider that bypasses iCloud Keychain / Passkeys cleanly.
public final class MockAuthProvider: AuthProviding, Sendable {
    public let loginResult: LoginResult
    public let registeredPasskey: PasskeyInfo

    public init(
        user: UserProfile = UserProfile(id: "demo-user-1", email: "traveler@example.com", waitlisted: false),
        token: String = "demo-bearer-token"
    ) {
        self.loginResult = LoginResult(
            token: token,
            expiresAt: Date().addingTimeInterval(30 * 24 * 3600),
            user: user
        )
        self.registeredPasskey = PasskeyInfo(
            id: "mock-passkey-1",
            name: "iPhone",
            backedUp: true,
            createdAt: Date(),
            lastUsedAt: Date()
        )
    }

    public func signInWithPasskey(serverURL: URL, anchor: ASPresentationAnchor?) async throws -> LoginResult {
        loginResult
    }

    public func registerPasskey(serverURL: URL, bearerToken: String, name: String, anchor: ASPresentationAnchor?) async throws -> PasskeyInfo {
        PasskeyInfo(id: UUID().uuidString, name: name, backedUp: true, createdAt: Date(), lastUsedAt: nil)
    }

    public func fetchMe(serverURL: URL, bearerToken: String) async throws -> MeResponse {
        MeResponse(
            id: loginResult.user.id,
            email: loginResult.user.email,
            waitlisted: loginResult.user.waitlisted,
            inboundAddress: "plans@purplehatstands.com",
            evalSharingAvailable: false
        )
    }

    public func logout(serverURL: URL, bearerToken: String) async throws {}
}
