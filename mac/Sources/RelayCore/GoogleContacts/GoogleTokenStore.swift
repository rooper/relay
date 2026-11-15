import Foundation
import Security

/// Where the Google sign-in is kept. The app uses the Keychain; tests and
/// the lab use `GoogleMemoryTokenStore`. Calls block briefly: keep them off main.
public protocol GoogleTokenStoring: Sendable {
    /// nil when nobody is signed in.
    func load() throws -> GoogleTokens?
    func save(_ tokens: GoogleTokens) throws
    /// Succeeds when there was nothing to delete.
    func delete() throws
}

/// Dev vs production separation for the Keychain item and cache file.
public enum GoogleContactsEnv {
    /// Dev builds and RELAY_DEV_DIR runs keep their own Keychain item and
    /// cache (`DevEnv.isDevBuild`: a ".dev" bundle or a bare binary).
    public static var isDevBuild: Bool { DevEnv.isDevBuild || DevEnv.dir != nil }

    /// `<appIdentifier>.google-contacts`, or `<appIdentifier>.dev.google-contacts`
    /// for dev runs.
    public static var keychainService: String {
        keychainService(appIdentifier: DevEnv.appIdentifier, isDevBuild: isDevBuild)
    }

    static func keychainService(appIdentifier: String, isDevBuild: Bool) -> String {
        appIdentifier + (isDevBuild ? DevEnv.devSuffix : "") + ".google-contacts"
    }

    /// `$RELAY_DEV_DIR/google-contacts.json`, else Application Support/Relay
    /// (or "Relay Dev" for a dev bundle without RELAY_DEV_DIR).
    public static func defaultCacheURL() -> URL {
        if let dev = DevEnv.dir { return dev.appendingPathComponent("google-contacts.json") }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent(isDevBuild ? "Relay Dev" : "Relay", isDirectory: true)
            .appendingPathComponent("google-contacts.json")
    }
}

/// A generic-password Keychain item holding the tokens as JSON.
public final class GoogleKeychainTokenStore: GoogleTokenStoring {
    public let service: String
    public let account: String

    public init(service: String = GoogleContactsEnv.keychainService, account: String = "oauth") {
        self.service = service
        self.account = account
    }

    private var baseQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    public func load() throws -> GoogleTokens? {
        var q = baseQuery
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Self.error("Couldn't read the Google sign-in from the Keychain", status) }
        guard let data = out as? Data else {
            throw GoogleContactsError(kind: .keychain, message: "The Google sign-in in the Keychain is empty")
        }
        do {
            return try JSONDecoder().decode(GoogleTokens.self, from: data)
        } catch {
            throw GoogleContactsError(kind: .keychain, message: "The Google sign-in in the Keychain couldn't be read: \(error.localizedDescription)")
        }
    }

    public func save(_ tokens: GoogleTokens) throws {
        let data: Data
        do {
            data = try JSONEncoder().encode(tokens)
        } catch {
            throw GoogleContactsError(kind: .keychain, message: "Couldn't encode the Google sign-in: \(error.localizedDescription)")
        }
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(baseQuery as CFDictionary, update as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw Self.error("Couldn't save the Google sign-in to the Keychain", status) }
        var add = baseQuery
        add[kSecValueData as String] = data
        add[kSecAttrLabel as String] = "Relay Google Contacts"
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        guard addStatus == errSecSuccess else { throw Self.error("Couldn't save the Google sign-in to the Keychain", addStatus) }
    }

    public func delete() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw Self.error("Couldn't remove the Google sign-in from the Keychain", status)
        }
    }

    private static func error(_ what: String, _ status: OSStatus) -> GoogleContactsError {
        let text = (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
        return GoogleContactsError(kind: .keychain, message: "\(what): \(text) (\(status))")
    }
}

/// In-memory store for tests and the lab (never touches the Keychain).
public final class GoogleMemoryTokenStore: GoogleTokenStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: GoogleTokens?
    /// Makes the next calls fail (tests of visible Keychain errors).
    private var failure: GoogleContactsError?

    public init(_ tokens: GoogleTokens? = nil) { self.tokens = tokens }

    public var stored: GoogleTokens? {
        lock.lock(); defer { lock.unlock() }
        return tokens
    }

    public func fail(with error: GoogleContactsError?) {
        lock.lock(); failure = error; lock.unlock()
    }

    public func load() throws -> GoogleTokens? {
        lock.lock(); defer { lock.unlock() }
        if let failure { throw failure }
        return tokens
    }

    public func save(_ tokens: GoogleTokens) throws {
        lock.lock(); defer { lock.unlock() }
        if let failure { throw failure }
        self.tokens = tokens
    }

    public func delete() throws {
        lock.lock(); defer { lock.unlock() }
        if let failure { throw failure }
        tokens = nil
    }
}
