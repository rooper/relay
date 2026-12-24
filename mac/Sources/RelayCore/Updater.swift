import CryptoKit
import Foundation
import Security

/// Keeps the app current: reads manifest.json from the latest GitHub release,
/// downloads a newer build, and swaps it in once `mayInstall` says so.
///
/// Only a build signed with the same certificate as the running one is ever
/// installed. The certificate is self-signed, so the check is Relay's own.
public final class Updater: @unchecked Sendable {
    public struct Manifest: Codable, Equatable, Sendable {
        public var build: String
        public var appUrl: URL
        public var appSha256: String
    }

    public struct Failure: LocalizedError {
        public var errorDescription: String?
        init(_ s: String) { errorDescription = s }
    }

    public static let interval: TimeInterval = 10 * 60
    /// Info.plist key with the manifest URL; only release builds have it.
    public static let urlKey = "RelayUpdateURL"

    private let manifestURL: URL
    private let build: String
    private let app: URL
    private let work: URL

    /// nil in builds that don't update themselves.
    public convenience init?(bundle: Bundle = .main) {
        guard !DevEnv.isDevBuild, DevEnv.dir == nil,
              let s = bundle.object(forInfoDictionaryKey: Self.urlKey) as? String, let url = URL(string: s) else { return nil }
        self.init(manifestURL: url, build: Incidents.build, app: bundle.bundleURL,
                  work: SupportFiles.dir.appendingPathComponent("Updates", isDirectory: true))
    }

    init(manifestURL: URL, build: String, app: URL, work: URL) {
        self.manifestURL = manifestURL
        self.build = build
        self.app = app
        self.work = work
    }

    /// Downloads and verifies a newer build. nil: already current.
    public func prepare() async throws -> URL? {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        cfg.timeoutIntervalForRequest = 30
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }

        let dec = JSONDecoder()
        dec.keyDecodingStrategy = .convertFromSnakeCase
        let m = try dec.decode(Manifest.self, from: try await Self.get(manifestURL, session))
        guard Self.isNewer(m.build, than: build) else { return nil }

        let staged = work.appendingPathComponent(m.build, isDirectory: true)
        let fm = FileManager.default
        try? fm.removeItem(at: staged)
        try fm.createDirectory(at: staged, withIntermediateDirectories: true)
        let data = try await Self.get(m.appUrl, session)
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == m.appSha256.lowercased() else {
            throw Failure("The update's checksum doesn't match its manifest")
        }
        let zip = staged.appendingPathComponent("Relay.zip")
        try data.write(to: zip)
        try Self.run("/usr/bin/ditto", "-x", "-k", zip.path, staged.path)
        try fm.removeItem(at: zip)
        let new = staged.appendingPathComponent("Relay.app", isDirectory: true)
        try Self.checkSameSigner(new, as: app)
        guard let got = Bundle(url: new)?.object(forInfoDictionaryKey: "CFBundleVersion") as? String, got == m.build else {
            throw Failure("The update isn't the build its manifest names")
        }
        return new
    }

    /// Swaps `new` in for the running app, keeping the old one until it worked.
    public func install(_ new: URL) throws {
        try Self.checkSameSigner(new, as: app) // again: it may have waited here for hours
        let fm = FileManager.default
        let old = work.appendingPathComponent("previous.app", isDirectory: true)
        try? fm.removeItem(at: old)
        try fm.moveItem(at: app, to: old)
        do {
            try fm.moveItem(at: new, to: app)
        } catch {
            try fm.moveItem(at: old, to: app)
            throw error
        }
        try? fm.removeItem(at: new.deletingLastPathComponent())
    }

    /// Opens the app (without activating it) once this process has quit.
    public func relaunchAfterQuit() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while kill -0 \"$0\" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open -g \"$1\"",
                       String(getpid()), app.path]
        try p.run()
    }

    /// Builds are UTC timestamps (yyyyMMddHHmm).
    static func isNewer(_ a: String, than b: String) -> Bool {
        guard let x = Int(a), let y = Int(b) else { return false }
        return x > y
    }

    static func get(_ url: URL, _ session: URLSession) async throws -> Data {
        let (data, resp) = try await session.data(from: url)
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
            throw Failure("\(url.lastPathComponent): HTTP \(http.statusCode)")
        }
        return data
    }

    static func checkSameSigner(_ new: URL, as current: URL) throws {
        func code(_ url: URL) throws -> SecStaticCode {
            var c: SecStaticCode?
            let st = SecStaticCodeCreateWithPath(url as CFURL, [], &c)
            guard st == errSecSuccess, let c else { throw Failure("Can't read the signature of \(url.lastPathComponent) (\(st))") }
            return c
        }
        var req: SecRequirement?
        let st = SecCodeCopyDesignatedRequirement(try code(current), [], &req)
        guard st == errSecSuccess, let req else { throw Failure("This copy of Relay has no usable signature (\(st))") }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        let ok = SecStaticCodeCheckValidity(try code(new), flags, req)
        guard ok == errSecSuccess else { throw Failure("The update isn't signed by the same certificate as this copy (\(ok))") }
    }

    static func run(_ tool: String, _ args: String...) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw Failure("\((tool as NSString).lastPathComponent) failed (\(p.terminationStatus))") }
    }
}
