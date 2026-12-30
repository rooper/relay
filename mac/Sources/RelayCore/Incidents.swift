import Foundation

/// Sends problems to the hub, which hands them to the fixer. Never shown to
/// the user, and never with text from messages, names or files: errors are
/// reported by `code`, because the fixer acts on what it reads here. Kept on disk until the hub has them, so a crash or an
/// unreachable hub loses nothing. The hub redacts them.
public final class Incidents: @unchecked Sendable {
    public struct Item: Codable, Equatable, Sendable {
        public var kind: String
        public var detail: String
        public var version: String
    }

    public static let shared = Incidents(file: SupportFiles.dir.appendingPathComponent("incidents.json"),
                                         enabled: !DevEnv.isDevBuild && DevEnv.dir == nil)
    public static let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "dev"

    static let keep = 50
    private let file: URL
    private let enabled: Bool
    private let queue = DispatchQueue(label: "relay.incidents", qos: .utility)
    private var items: [Item]
    private var send: (@Sendable (Item) async throws -> Void)?
    private var sending = false

    init(file: URL, enabled: Bool) {
        self.file = file
        self.enabled = enabled
        items = enabled ? (try? JSONDecoder().decode([Item].self, from: Data(contentsOf: file))) ?? [] : []
    }

    /// What an error is, without its description (which can quote file names or
    /// the server).
    public static func code(_ error: Error) -> String {
        switch error {
        case let e as APIError: return e.code
        case let e as Updater.Failure: return e.localizedDescription // fixed texts of ours
        case let e as DecodingError:
            func at(_ what: String, _ c: DecodingError.Context, _ last: CodingKey? = nil) -> String {
                let keys = (c.codingPath + (last.map { [$0] } ?? [])).map { k in
                    k.intValue.map(String.init) ?? String(k.stringValue.filter { $0.isASCII && ($0.isLetter || $0 == "_") }.prefix(40))
                }
                return "\(what) at \(keys.joined(separator: "."))"
            }
            switch e {
            case .keyNotFound(let k, let c): return at("missing key", c, k)
            case .typeMismatch(let t, let c): return at("not a \(t)", c)
            case .valueNotFound(let t, let c): return at("no \(t)", c)
            case .dataCorrupted(let c): return at("invalid data", c)
            @unknown default: return "DecodingError"
            }
        default:
            let e = error as NSError
            return "\(e.domain) code \(e.code)"
        }
    }

    /// `kind` is fixed text (it groups occurrences); specifics go in `detail`.
    public func report(_ kind: String, _ detail: String = "") {
        guard enabled else { return }
        let item = Item(kind: kind, detail: String(detail.prefix(6000)), version: Self.build)
        queue.async { [self] in
            guard !items.contains(item) else { return }
            items.append(item)
            if items.count > Self.keep { items.removeFirst(items.count - Self.keep) }
            save()
            flush()
        }
    }

    /// The hub to send to (nil: none yet).
    public func connect(_ api: APIClient?) {
        connect { [api] item in
            guard let api else { throw URLError(.notConnectedToInternet) }
            try await api.reportIncident(item)
        }
    }

    func connect(_ send: @escaping @Sendable (Item) async throws -> Void) {
        queue.async { [self] in
            self.send = send
            flush()
        }
    }

    /// Call when the hub is reachable again.
    public func retry() { queue.async { [self] in flush() } }

    private func save() {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(items).write(to: file, options: .atomic)
    }

    private func flush() {
        guard !sending, let send, let item = items.first else { return }
        sending = true
        Task {
            let ok = (try? await send(item)) != nil
            queue.async { [self] in
                sending = false
                guard ok else { return } // the next report or reconnect tries again
                items.removeAll { $0 == item }
                save()
                flush()
            }
        }
    }
}

/// Reads a `sample` of the app, for the freeze incident.
public enum HangSample {
    /// Relay's own frames that were on the main thread for at least half the
    /// sample, or nil: then the freeze was the system's (swapping, load).
    /// Only what the run loop called counts. The frames above it start the app
    /// and are there even when it's idle, and installed builds don't say which
    /// file they're from ("closure #1 in" is main.swift's).
    ///
    /// Then, as "system: " lines, what our innermost frame was waiting for:
    /// the first and last three calls below it. Our frames alone can't say why
    /// a `layout()` took seconds. The hub doesn't group by these lines.
    public static func ownFrames(_ sample: String) -> String? {
        var total = 0
        var out: [String] = []
        var below: [String] = []
        var inMain = false
        var inRunLoop = false
        for line in sample.split(separator: "\n") {
            if line.contains("Thread_") {
                if inMain { break }
                inMain = line.contains("com.apple.main-thread")
                if inMain { total = count(line) }
            } else if inMain, line.contains("-[NSApplication run]") {
                inRunLoop = true
            } else if inRunLoop, !line.contains("thunk for "), !line.contains("???"),
                      !line.contains("deduplicated_symbol"), count(line) * 2 >= total {
                // At half the sample or more, each line is called by the one before.
                if line.contains("(in Relay)") {
                    guard let start = line.firstIndex(where: \.isLetter) else { continue }
                    let frame = line[start...].replacingOccurrences(of: #"\s+\(in Relay\).*?\]"#, with: "", options: .regularExpression)
                    if out.last != frame { out.append(frame) }
                    below = []
                } else {
                    let call = line.drop { !$0.isNumber }.drop { $0.isNumber || $0 == " " }
                    below.append("system: " + call.replacingOccurrences(of: #"\)\s+[+,].*"#, with: ")", options: .regularExpression))
                }
            }
        }
        if out.isEmpty { return nil }
        if below.count > 6 { below.removeSubrange(3..<below.count - 3) }
        return (out.prefix(20) + below).joined(separator: "\n")
    }

    private static func count(_ line: Substring) -> Int {
        Int(line.drop { !$0.isNumber }.prefix { $0.isNumber }) ?? 0
    }
}

/// Turns macOS crash reports of earlier runs into incidents.
public enum CrashReports {
    public static func reportNew(defaults: UserDefaults = .standard) {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports")
        let since = defaults.object(forKey: "crashReportsSeen") as? Date ?? Date().addingTimeInterval(-3 * 86400)
        var newest = since
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for f in files where f.lastPathComponent.hasPrefix("Relay-") && f.pathExtension == "ips" {
            guard let at = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate, at > since else { continue }
            newest = max(newest, at)
            if let text = try? String(contentsOf: f, encoding: .utf8), let (kind, detail) = summarize(text) {
                Incidents.shared.report(kind, detail)
            }
        }
        defaults.set(newest, forKey: "crashReportsSeen")
    }

    /// An .ips file is a JSON header line, then a JSON body.
    static func summarize(_ ips: String) -> (kind: String, detail: String)? {
        guard let nl = ips.firstIndex(of: "\n"),
              let body = (try? JSONSerialization.jsonObject(with: Data(ips[ips.index(after: nl)...].utf8))) as? [String: Any] else { return nil }
        let exc = body["exception"] as? [String: Any]
        let images = body["usedImages"] as? [[String: Any]] ?? []
        let threads = body["threads"] as? [[String: Any]] ?? []
        let crashed = threads.first { $0["triggered"] as? Bool == true }
        let frames = (crashed?["frames"] as? [[String: Any]] ?? []).prefix(30).map { f -> String in
            let i = f["imageIndex"] as? Int ?? -1
            let image = images.indices.contains(i) ? images[i]["name"] as? String ?? "?" : "?"
            return "\(image)  \(f["symbol"] as? String ?? "?")\((f["sourceLine"] as? Int).map { " line \($0)" } ?? "")"
        }
        let app = images.first?["CFBundleVersion"] as? String ?? (body["bundleInfo"] as? [String: Any])?["CFBundleVersion"] as? String ?? "?"
        return ("App crashed: \(exc?["type"] as? String ?? "?") \(exc?["signal"] as? String ?? "")",
                frames.joined(separator: "\n") + "\nbuild \(app)")
    }
}
