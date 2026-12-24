import Foundation

/// Hub URL + token. UserDefaults (set in Settings) wins; then config.json in
/// Application Support/Relay; then one built into the app. No silent defaults.
public enum ConfigStore {
    public static let hubURLKey = "hubURL"
    public static let tokenKey = "token"
    public static let certKey = "certSHA256"

    public enum Source: String, Sendable { case settings, bundle }

    public struct Loaded: Sendable {
        public var config: RelayConfig
        public var source: Source
    }

    struct BundleConfig: Decodable {
        var hubUrl: String
        var token: String
        var certSha256: String?
    }

    public static func load(defaults: UserDefaults = .standard, bundle: Bundle = .main,
                            supportDir: URL? = SupportFiles.installedDir) -> Result<Loaded, ConfigError> {
        if let dev = DevEnv.dir {
            // Development run: only the dev dir's config.json, never the real settings.
            return loadFile(dev.appendingPathComponent("config.json"), label: "Dev config \(dev.path)/config.json")
        }
        let dURL = defaults.string(forKey: hubURLKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let dTok = defaults.string(forKey: tokenKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !dURL.isEmpty || !dTok.isEmpty {
            guard let url = validURL(dURL) else {
                return .failure(.invalid("Hub URL in Settings isn't a valid https URL: \"\(dURL)\""))
            }
            guard !dTok.isEmpty else { return .failure(.invalid("Token in Settings is empty")) }
            let dCert = defaults.string(forKey: certKey) ?? ""
            return .success(Loaded(config: RelayConfig(hubURL: url, token: dTok, certSHA256: dCert), source: .settings))
        }
        if let file = SupportFiles.find(SupportFiles.config, bundle: bundle, dir: supportDir) {
            return loadFile(file, label: "config.json")
        }
        return .failure(.missing)
    }

    /// A config.json exists (Settings can go back to it).
    public static var hasFile: Bool { SupportFiles.find(SupportFiles.config, bundle: .main, dir: SupportFiles.installedDir) != nil }

    static func loadFile(_ file: URL, label: String) -> Result<Loaded, ConfigError> {
        do {
            let data = try Data(contentsOf: file)
            let bc = try JSONCoding.decoder().decode(BundleConfig.self, from: data)
            guard let url = validURL(bc.hubUrl) else {
                return .failure(.invalid("\(label) has an invalid hub_url: \"\(bc.hubUrl)\""))
            }
            guard !bc.token.isEmpty else { return .failure(.invalid("\(label) has an empty token")) }
            return .success(Loaded(config: RelayConfig(hubURL: url, token: bc.token, certSHA256: bc.certSha256 ?? ""), source: .bundle))
        } catch {
            return .failure(.invalid("\(label) couldn't be read: \(error.localizedDescription)"))
        }
    }

    /// https, or http to this Mac: anything else would send the token in the clear.
    public static func validURL(_ s: String) -> URL? {
        guard let url = URL(string: s), let scheme = url.scheme?.lowercased(),
              let host = url.host, scheme == "https" || (scheme == "http" && DevEnv.isLoopback(host)) else { return nil }
        return url
    }

    public static func save(hubURL: String, token: String, certSHA256: String = "", defaults: UserDefaults = .standard) {
        guard DevEnv.dir == nil else { return } // dev runs never write the real settings
        defaults.set(hubURL.trimmingCharacters(in: .whitespacesAndNewlines), forKey: hubURLKey)
        defaults.set(token.trimmingCharacters(in: .whitespacesAndNewlines), forKey: tokenKey)
        defaults.set(PinnedTrustDelegate.normalize(certSHA256), forKey: certKey)
    }

    public static func clearOverrides(defaults: UserDefaults = .standard) {
        guard DevEnv.dir == nil else { return }
        defaults.removeObject(forKey: hubURLKey)
        defaults.removeObject(forKey: tokenKey)
        defaults.removeObject(forKey: certKey)
    }
}

public enum ConfigError: Error, Equatable, Sendable {
    case missing
    case invalid(String)

    public var message: String {
        switch self {
        case .missing: return "No hub configured. Enter the hub URL and token in Settings."
        case .invalid(let m): return m
        }
    }
}
