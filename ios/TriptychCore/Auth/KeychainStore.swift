import Foundation
import Security

/// Extracts canonical server origin (`scheme://host[:port]`) for scoping Bearer tokens.
public enum ServerOrigin {
    public static func canonical(from url: URL) -> String {
        let scheme = (url.scheme ?? "https").lowercased()
        let host = (url.host ?? "").lowercased()
        if let port = url.port {
            let isDefault = (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
            if !isDefault {
                return "\(scheme)://\(host):\(port)"
            }
        }
        return "\(scheme)://\(host)"
    }

    public static func normalizedBaseURL(from rawString: String) -> URL? {
        var trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if !trimmed.contains("://") {
            trimmed = "https://\(trimmed)"
        }
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
    }
}

public protocol TokenStoring: Sendable {
    func token(forServerURL url: URL) -> String?
    func saveToken(_ token: String, forServerURL url: URL) throws
    func deleteToken(forServerURL url: URL) throws
    func deleteAllTokens() throws
}

public enum KeychainError: Error, LocalizedError, Sendable {
    case unexpectedStatus(OSStatus)
    case encodingFailed

    public var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status):
            return "Keychain operation failed with status \(status)."
        case .encodingFailed:
            return "Failed to encode token as UTF-8."
        }
    }
}

/// Origin-scoped Bearer token storage in the shared Keychain Access Group (`7B2GP77Y4A.com.davidsansome.triptych`).
/// Changing the server URL automatically switches origins so a token is never sent to a different host.
public final class KeychainStore: TokenStoring, Sendable {
    public static let shared = KeychainStore()

    private let service: String
    private let accessGroup: String?

    public init(
        service: String = "com.davidsansome.triptych.bearer-token",
        accessGroup: String? = TriptychConstants.keychainAccessGroup
    ) {
        self.service = service
        self.accessGroup = accessGroup
    }

    public func token(forServerURL url: URL) -> String? {
        let origin = ServerOrigin.canonical(from: url)
        if let value = read(account: origin, includeAccessGroup: accessGroup != nil) {
            return value
        }
        #if targetEnvironment(simulator)
        if accessGroup != nil {
            return read(account: origin, includeAccessGroup: false)
        }
        #endif
        return nil
    }

    public func saveToken(_ token: String, forServerURL url: URL) throws {
        guard let data = token.data(using: .utf8) else {
            throw KeychainError.encodingFailed
        }
        let origin = ServerOrigin.canonical(from: url)
        do {
            try upsert(account: origin, data: data, includeAccessGroup: accessGroup != nil)
        } catch KeychainError.unexpectedStatus(errSecMissingEntitlement) {
            #if targetEnvironment(simulator)
            try upsert(account: origin, data: data, includeAccessGroup: false)
            #else
            throw KeychainError.unexpectedStatus(errSecMissingEntitlement)
            #endif
        }
    }

    public func deleteToken(forServerURL url: URL) throws {
        let origin = ServerOrigin.canonical(from: url)
        do {
            try delete(account: origin, includeAccessGroup: accessGroup != nil)
        } catch KeychainError.unexpectedStatus(errSecMissingEntitlement) {
            #if targetEnvironment(simulator)
            try delete(account: origin, includeAccessGroup: false)
            #else
            throw KeychainError.unexpectedStatus(errSecMissingEntitlement)
            #endif
        }
    }

    public func deleteAllTokens() throws {
        do {
            try deleteAll(includeAccessGroup: accessGroup != nil)
        } catch KeychainError.unexpectedStatus(errSecMissingEntitlement) {
            #if targetEnvironment(simulator)
            try deleteAll(includeAccessGroup: false)
            #else
            throw KeychainError.unexpectedStatus(errSecMissingEntitlement)
            #endif
        }
    }

    private func baseQuery(account: String?, includeAccessGroup: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        if let account {
            query[kSecAttrAccount as String] = account
        }
        if includeAccessGroup, let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    private func read(account: String, includeAccessGroup: Bool) -> String? {
        var query = baseQuery(account: account, includeAccessGroup: includeAccessGroup)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private func upsert(account: String, data: Data, includeAccessGroup: Bool) throws {
        let query = baseQuery(account: account, includeAccessGroup: includeAccessGroup)
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus != errSecSuccess {
                throw KeychainError.unexpectedStatus(addStatus)
            }
        } else if status != errSecSuccess {
            throw KeychainError.unexpectedStatus(status)
        }
    }

    private func delete(account: String, includeAccessGroup: Bool) throws {
        let query = baseQuery(account: account, includeAccessGroup: includeAccessGroup)
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            throw KeychainError.unexpectedStatus(status)
        }
    }

    private func deleteAll(includeAccessGroup: Bool) throws {
        let query = baseQuery(account: nil, includeAccessGroup: includeAccessGroup)
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            throw KeychainError.unexpectedStatus(status)
        }
    }
}

/// Pure in-memory origin-scoped token store for unit tests and DEBUG UI test runs.
public final class InMemoryTokenStore: TokenStoring, Sendable {
    private let tokens = LockBox<[String: String]>([:])

    public init(initialTokens: [URL: String] = [:]) {
        var map: [String: String] = [:]
        for (url, token) in initialTokens {
            map[ServerOrigin.canonical(from: url)] = token
        }
        tokens.withLock { $0 = map }
    }

    public func token(forServerURL url: URL) -> String? {
        let origin = ServerOrigin.canonical(from: url)
        return tokens.withLock { $0[origin] }
    }

    public func saveToken(_ token: String, forServerURL url: URL) throws {
        let origin = ServerOrigin.canonical(from: url)
        tokens.withLock { $0[origin] = token }
    }

    public func deleteToken(forServerURL url: URL) throws {
        let origin = ServerOrigin.canonical(from: url)
        tokens.withLock { _ = $0.removeValue(forKey: origin) }
    }

    public func deleteAllTokens() throws {
        tokens.withLock { $0.removeAll() }
    }
}

/// Persists the user's active server URL in App Group `UserDefaults` so both the main app and Share Extension agree.
public final class ServerURLStore: Sendable {
    public static let shared = ServerURLStore()
    private static let key = "com.davidsansome.triptych.serverURL"

    private let suiteName: String?

    public init(suiteName: String? = TriptychConstants.appGroupID) {
        self.suiteName = suiteName
    }

    private var defaults: UserDefaults {
        if let suiteName, let suite = UserDefaults(suiteName: suiteName) {
            return suite
        }
        return .standard
    }

    public var currentURL: URL {
        if let raw = defaults.string(forKey: Self.key),
           let parsed = ServerOrigin.normalizedBaseURL(from: raw) {
            return parsed
        }
        return TriptychConstants.defaultServerURL
    }

    public func setServerURL(_ url: URL) {
        defaults.set(url.absoluteString, forKey: Self.key)
    }
}
