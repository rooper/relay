import AppKit
import Darwin
import RelayCore

/// Notices when the main thread stops responding (the beachball) and saves
/// what it was doing, so a freeze can be diagnosed afterwards instead of
/// guessed at. Writes ~/Library/Logs/Relay/hang-<time>.txt (a `sample` of
/// the app) and a line in hangs.log for blocks of `threshold` or more. At
/// most one kept sample per 10 minutes.
enum HangWatchdog {
    /// RELAY_HANG_THRESHOLD (seconds) lowers it for dev measurements; then
    /// every block over it is logged and nothing is sampled.
    static let measuring = ProcessInfo.processInfo.environment["RELAY_HANG_THRESHOLD"].flatMap(Double.init)
    static let threshold: TimeInterval = measuring ?? 3
    static var logDir: URL {
        if let dev = DevEnv.dir { return dev.appendingPathComponent("logs", isDirectory: true) }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Relay", isDirectory: true)
    }

    static func start() {
        let t = Thread { loop() }
        t.name = "relay.hang-watchdog"
        t.qualityOfService = .utility
        t.start()
    }

    /// Sampling starts this early, and lasts only 1 s, so that it's over before
    /// `threshold`: the stacks of a kept sample show what blocked the main
    /// thread, not the idle loop after it recovered.
    static let sampleAfter: TimeInterval = measuring.map { $0 / 2 } ?? 1.5

    private final class Reply: @unchecked Sendable {
        private let lock = NSLock()
        private var at: TimeInterval?
        let done = DispatchSemaphore(value: 0)
        func mark() { lock.lock(); at = Self.awake(); lock.unlock(); done.signal() }
        var time: TimeInterval? { lock.lock(); defer { lock.unlock() }; return at }
        /// Seconds the Mac has been awake: time asleep isn't a freeze.
        static func awake() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
    }

    private static func loop() {
        var lastKept = Date.distantPast
        var lastSpawn = Date.distantPast
        while true {
            Thread.sleep(forTimeInterval: measuring == nil ? 0.5 : 0.05)
            let reply = Reply()
            let asked = Date()
            let askedAwake = Reply.awake()
            DispatchQueue.main.async { reply.mark() }
            if reply.done.wait(timeout: .now() + sampleAfter) == .success { continue }
            // Blocked for sampleAfter seconds: start sampling now (it takes a
            // moment to attach), decide afterwards whether it was a real hang.
            try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
            let stamp = ISO8601DateFormatter().string(from: asked).replacingOccurrences(of: ":", with: "-")
            let out = logDir.appendingPathComponent("hang-\(stamp).txt")
            var sampler: Process?
            if measuring == nil, Date().timeIntervalSince(lastKept) > 600, Date().timeIntervalSince(lastSpawn) > 60 {
                lastSpawn = Date()
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
                p.arguments = [String(getpid()), "1", "-mayDie", "-file", out.path]
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                if (try? p.run()) != nil { sampler = p }
            }
            // Still frozen at 10 s: forget the open conversation, so quitting
            // and reopening doesn't land straight back in the same freeze.
            let untilTen = max(0, 10 - (Reply.awake() - askedAwake))
            if reply.done.wait(timeout: .now() + untilTen) == .timedOut {
                DevEnv.defaults.removeObject(forKey: "lastConversation")
                append("\(ISO8601DateFormatter().string(from: Date())) frozen 10 s: cleared the last open conversation\n", to: logDir.appendingPathComponent("hangs.log"))
                reply.done.wait() // until the main thread recovers (if it does)
            }
            let seconds = (reply.time ?? Reply.awake()) - askedAwake
            sampler?.waitUntilExit()
            guard seconds >= threshold else {
                if sampler != nil { try? FileManager.default.removeItem(at: out) }
                continue
            }
            var samplePath = ""
            if sampler != nil, FileManager.default.fileExists(atPath: out.path) {
                lastKept = Date()
                samplePath = out.lastPathComponent
                if let text = try? String(contentsOf: out, encoding: .utf8), let frames = HangSample.ownFrames(text) {
                    Incidents.shared.report("Main thread froze", frames)
                }
            }
            let f = ISO8601DateFormatter()
            f.formatOptions.insert(.withFractionalSeconds)
            let line = "\(f.string(from: asked)) main thread unresponsive for \(String(format: "%.1f", seconds)) s\(samplePath.isEmpty ? "" : " — \(samplePath)")\n"
            append(line, to: logDir.appendingPathComponent("hangs.log"))
        }
    }

    private static func append(_ s: String, to url: URL) {
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(Data(s.utf8))
            try? h.close()
        } else {
            try? s.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}
