import Foundation

/// The "Desktop app" OAuth client Relay signs in with (Google Auth Platform →
/// Clients). Google treats an installed app's secret as public; it only
/// identifies the client. See docs/GOOGLE_CONTACTS.md.
public struct GoogleOAuthConfig: Equatable, Sendable {
    public var clientId: String
    public var clientSecret: String

    /// Dev override: path to a client JSON file.
    public static let environmentVariable = "RELAY_GOOGLE_OAUTH"
    /// `Relay.app/Contents/Resources/google-oauth.json`.
    public static let resourceName = "google-oauth"
    public static let notConfiguredMessage = "Google Contacts isn't set up in this build (no OAuth client)."

    public init(clientId: String, clientSecret: String) {
        self.clientId = clientId
        self.clientSecret = clientSecret
    }

    /// `RELAY_GOOGLE_OAUTH` when set (dev), otherwise the bundled
    /// google-oauth.json. Never crashes: a missing or broken file is an error
    /// the UI shows as is.
    public static func load(bundle: Bundle = .main,
                            environment: [String: String] = ProcessInfo.processInfo.environment,
                            supportDir: URL? = DevEnv.isDevBuild ? nil : SupportFiles.dir) -> Result<GoogleOAuthConfig, GoogleContactsError> {
        if let raw = environment[environmentVariable]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let path = (raw as NSString).expandingTildeInPath
            return load(file: URL(fileURLWithPath: path), label: "\(environmentVariable)=\(raw)")
        }
        guard let url = SupportFiles.find(SupportFiles.googleOAuth, bundle: bundle, dir: supportDir) else {
            return .failure(GoogleContactsError(kind: .notConfigured, message: notConfiguredMessage))
        }
        return load(file: url, label: "google-oauth.json")
    }

    static func load(file: URL, label: String) -> Result<GoogleOAuthConfig, GoogleContactsError> {
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch {
            return .failure(notConfigured("\(label) couldn't be read: \(error.localizedDescription)"))
        }
        return parse(data, label: label)
    }

    /// Parses the JSON Google's console downloads:
    /// `{"installed":{"client_id":"…","client_secret":"…", …}}`.
    public static func parse(_ data: Data, label: String = "google-oauth.json") -> Result<GoogleOAuthConfig, GoogleContactsError> {
        struct Client: Decodable {
            var client_id: String?
            var client_secret: String?
        }
        struct File: Decodable {
            var installed: Client?
            var web: Client?
        }
        let file: File
        do {
            file = try JSONDecoder().decode(File.self, from: data)
        } catch {
            return .failure(notConfigured("\(label) isn't valid JSON: \(error.localizedDescription)"))
        }
        guard let client = file.installed else {
            if file.web != nil {
                return .failure(notConfigured("\(label) is a Web application client. Relay needs a Desktop app client."))
            }
            return .failure(notConfigured("\(label) isn't a Google OAuth client file (no \"installed\" section)."))
        }
        let id = client.client_id?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let secret = client.client_secret?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !id.isEmpty else { return .failure(notConfigured("\(label) has no client_id.")) }
        guard !secret.isEmpty else { return .failure(notConfigured("\(label) has no client_secret.")) }
        return .success(GoogleOAuthConfig(clientId: id, clientSecret: secret))
    }

    private static func notConfigured(_ detail: String) -> GoogleContactsError {
        GoogleContactsError(kind: .notConfigured, message: "Google Contacts isn't set up in this build: \(detail)")
    }
}
