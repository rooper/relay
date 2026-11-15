import Foundation

/// Development runs set RELAY_DEV_DIR so the app uses its own database, cache
/// and config.json there, and never touches the real app's data or settings.
public enum DevEnv {
    public static let dir: URL? = {
        guard let p = ProcessInfo.processInfo.environment["RELAY_DEV_DIR"], !p.isEmpty else { return nil }
        let url = URL(fileURLWithPath: p, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    /// App preferences (last conversation, drafts). Dev runs keep their own
    /// so they never overwrite the real app's.
    public static let defaults: UserDefaults = dir == nil ? .standard : (UserDefaults(suiteName: "relay-dev") ?? .standard)

    /// Bundle id suffix of `scripts/build-app.sh --dev` builds ("Relay Dev").
    public static let devSuffix = ".dev"

    /// Base for Keychain services, lab pasteboards and defaults suites: the
    /// bundle id without `devSuffix`, so Relay.app and Relay Dev.app share it.
    /// Bare binaries (`swift run`, tests, the lab runner) use `fallbackIdentifier`.
    public static let appIdentifier: String =
        appIdentifier(bundleIdentifier: Bundle.main.bundleIdentifier, bundlePath: Bundle.main.bundlePath)

    static let fallbackIdentifier = "relay"

    static func appIdentifier(bundleIdentifier: String?, bundlePath: String) -> String {
        guard let id = bundleIdentifier, !id.isEmpty, isAppBundle(bundlePath) else { return fallbackIdentifier }
        return id.hasSuffix(devSuffix) ? String(id.dropLast(devSuffix.count)) : id
    }

    /// Names one non-loopback hub host that development runs may use.
    public static let allowHubVariable = "RELAY_DEV_ALLOW_HUB"

    /// A development build: the "Relay Dev" bundle (id ending in `.dev`), or
    /// a binary not running from an .app bundle (`swift run`, the lab runner).
    public static var isDevBuild: Bool {
        isDevBuild(bundleIdentifier: Bundle.main.bundleIdentifier, bundlePath: Bundle.main.bundlePath)
    }

    static func isDevBuild(bundleIdentifier: String?, bundlePath: String) -> Bool {
        if let id = bundleIdentifier, id.hasSuffix(devSuffix) { return true }
        return !isAppBundle(bundlePath)
    }

    private static func isAppBundle(_ path: String) -> Bool {
        URL(fileURLWithPath: path).pathExtension.lowercased() == "app"
    }

    /// Why this process must not start, or nil when it's safe. The app calls
    /// this at launch with its configured hub URL and refuses to run (showing
    /// the text) when it's non-nil:
    /// - a dev build without RELAY_DEV_DIR (it would use the real app's data);
    /// - a dev build or RELAY_DEV_DIR run configured for a hub that isn't on
    ///   loopback, unless RELAY_DEV_ALLOW_HUB names that host.
    public static func safetyProblem(hubURL: URL?) -> String? {
        safetyProblem(hubURL: hubURL, isDevBuild: isDevBuild, devDir: dir,
                      allowedHost: ProcessInfo.processInfo.environment[allowHubVariable])
    }

    static func safetyProblem(hubURL: URL?, isDevBuild: Bool, devDir: URL?, allowedHost: String? = nil) -> String? {
        if isDevBuild && devDir == nil {
            return "This is a development build of Relay. Set RELAY_DEV_DIR to a scratch folder so it can't touch the real app's messages, settings or hub."
        }
        guard isDevBuild || devDir != nil, let hubURL else { return nil }
        let host = hubURL.host.map(normalizedHost) ?? ""
        if isLoopback(host) { return nil }
        if let allowed = allowedHost.map(normalizedHost), !allowed.isEmpty, allowed == host { return nil }
        let config = devDir.map { "\($0.path)/config.json" } ?? "the hub config"
        let shown = host.isEmpty ? hubURL.absoluteString : host
        return "Development runs only use a loopback hub, not \(shown). Point \(config) at a local dev hub (relay-hub serve --no-google) or set \(allowHubVariable)=\(shown)."
    }

    /// Lowercased, without a trailing dot or IPv6 brackets.
    static func normalizedHost(_ raw: String) -> String {
        var host = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if host.hasSuffix(".") { host.removeLast() }
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        return host
    }

    /// localhost, 127.0.0.0/8, ::1 or an IPv4-mapped 127.0.0.0/8 address.
    static func isLoopback(_ host: String) -> Bool {
        let host = normalizedHost(host)
        if host == "localhost" { return true }
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 { return UInt32(bigEndian: v4.s_addr) >> 24 == 127 }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, host, &v6) == 1 else { return false }
        let b = withUnsafeBytes(of: &v6) { Array($0) }
        if b[0..<15].allSatisfy({ $0 == 0 }) && b[15] == 1 { return true }
        return b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xff && b[11] == 0xff && b[12] == 127
    }
}
