import AppKit
import Darwin

/// Measures how long the main run loop stays busy between waits (each busy
/// span is the time the user would see the app unresponsive). Spans longer
/// than `sampleAfter` get one `/usr/bin/sample` capture of the process while
/// still in progress, so the report says what the main thread was doing.
public final class StallMonitor: @unchecked Sendable {
    public struct Stall: Sendable, Codable {
        public var label: String
        public var atSeconds: Double
        public var durationMs: Double
        public var sampleFile: String?
    }

    public struct Summary: Sendable, Codable {
        public var label: String
        public var spans: Int
        public var over16ms: Int
        public var over50ms: Int
        public var over100ms: Int
        public var maxMs: Double
        public var p99Ms: Double
        public var stalls: [Stall]
    }

    private let lock = NSLock()
    private var observer: CFRunLoopObserver?
    private var busySince: Double?
    private var spansMs: [Double] = []
    private var stalls: [Stall] = []
    private var label = "start"
    private var sampledThisSpan = false
    /// Lab instrumentation time inside the current span (screenshots): not app work.
    private var excludedInSpan: Double = 0
    private var excludingSince: Double?
    private var samplesTaken = 0
    private let began = ProcessInfo.processInfo.systemUptime
    private let sampleAfter: Double
    private let maxSamples: Int
    private let sampleDir: URL?
    private var watchdog: Thread?

    /// Spans at least this long are recorded as stalls (ms).
    public static let stallThresholdMs = 50.0

    public init(sampleAfter: Double = 0.1, maxSamples: Int = 6, sampleDir: URL?) {
        self.sampleAfter = sampleAfter
        self.maxSamples = maxSamples
        self.sampleDir = sampleDir
    }

    private static func now() -> Double { ProcessInfo.processInfo.systemUptime }

    @MainActor
    public func start() {
        guard observer == nil else { return }
        lock.lock()
        busySince = Self.now()   // we're running on main right now
        lock.unlock()
        let activities = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
        let obs = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, activities, true, 0) { [weak self] _, activity in
            self?.handle(activity)
        }
        observer = obs
        CFRunLoopAddObserver(CFRunLoopGetMain(), obs, .commonModes)
        let t = Thread { [weak self] in self?.watch() }
        t.name = "StallMonitor.watchdog"
        t.qualityOfService = .userInteractive
        watchdog = t
        t.start()
    }

    /// Starts a new labelled window and returns the summary of the previous one.
    @discardableResult
    public func reset(label newLabel: String) -> Summary {
        lock.lock()
        defer { lock.unlock() }
        let s = summaryLocked()
        spansMs.removeAll(keepingCapacity: true)
        stalls.removeAll()
        label = newLabel
        return s
    }

    /// Changes the label without resetting (attributes stalls to a step).
    public func setLabel(_ newLabel: String) {
        lock.lock()
        label = newLabel
        lock.unlock()
    }

    public func summary() -> Summary {
        lock.lock()
        defer { lock.unlock() }
        return summaryLocked()
    }

    /// Longest busy span in the last `seconds` (ms), including one in progress.
    public func recentMaxMs(seconds: Double) -> Double {
        lock.lock()
        defer { lock.unlock() }
        let now = Self.now()
        var m = busySince.map { (now - $0) * 1000 } ?? 0
        for s in recentSpans.reversed() {
            if s.at < now - seconds { break }
            m = max(m, s.ms)
        }
        return m
    }

    private var recentSpans: [(at: Double, ms: Double)] = []

    private func summaryLocked() -> Summary {
        let sorted = spansMs.sorted()
        let p99 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.99))]
        return Summary(label: label, spans: sorted.count,
                       over16ms: sorted.filter { $0 > 16 }.count,
                       over50ms: sorted.filter { $0 > 50 }.count,
                       over100ms: sorted.filter { $0 > 100 }.count,
                       maxMs: sorted.last ?? 0, p99Ms: p99, stalls: stalls)
    }

    /// Runs `body` (lab instrumentation such as a window capture, which waits on
    /// the window server) without counting its time against the current span.
    public func excludingFromSpan<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); excludingSince = Self.now(); lock.unlock()
        defer {
            lock.lock()
            if let start = excludingSince { excludedInSpan += Self.now() - start }
            excludingSince = nil
            lock.unlock()
        }
        return try body()
    }

    /// Busy time of the span in progress, minus excluded lab time (seconds). Lock held.
    private func effectiveBusyLocked(now: Double) -> Double? {
        guard let since = busySince else { return nil }
        return now - since - excludedInSpan - (excludingSince.map { now - $0 } ?? 0)
    }

    private func handle(_ activity: CFRunLoopActivity) {
        let now = Self.now()
        lock.lock()
        defer { lock.unlock() }
        if activity.contains(.afterWaiting) {
            busySince = now
            excludedInSpan = 0
            sampledThisSpan = false
        } else if activity.contains(.beforeWaiting), let since = busySince, let busy = effectiveBusyLocked(now: now) {
            let ms = max(0, busy) * 1000
            excludedInSpan = 0
            spansMs.append(ms)
            recentSpans.append((now, ms))
            if recentSpans.count > 4096 { recentSpans.removeFirst(2048) }
            if ms >= Self.stallThresholdMs {
                if let i = stalls.indices.last, stalls[i].sampleFile != nil, stalls[i].durationMs < 0 {
                    stalls[i].durationMs = ms   // finish the entry the watchdog opened
                } else {
                    stalls.append(Stall(label: label, atSeconds: since - began, durationMs: ms, sampleFile: nil))
                }
            }
            busySince = nil
        }
    }

    private func watch() {
        while true {
            Thread.sleep(forTimeInterval: 0.01)
            lock.lock()
            guard let since = busySince, !sampledThisSpan, samplesTaken < maxSamples,
                  (effectiveBusyLocked(now: Self.now()) ?? 0) >= sampleAfter, let dir = sampleDir else {
                lock.unlock()
                continue
            }
            sampledThisSpan = true
            samplesTaken += 1
            let file = dir.appendingPathComponent("stall-\(samplesTaken)-\(label.replacingOccurrences(of: "/", with: "_")).txt")
            // durationMs < 0 marks it in progress; handle() fills in the real length.
            stalls.append(Stall(label: label, atSeconds: since - began, durationMs: -1, sampleFile: file.lastPathComponent))
            lock.unlock()
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
            p.arguments = [String(getpid()), "1", "-file", file.path]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
        }
    }
}

/// Process CPU use (user + system) over an interval.
public enum CPUMeter {
    public static func cpuSeconds() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec) + Double(u.ru_utime.tv_usec) / 1e6
            + Double(u.ru_stime.tv_sec) + Double(u.ru_stime.tv_usec) / 1e6
    }

    /// Fraction of one core used over `seconds` (1.0 = one core flat out).
    @MainActor
    public static func fraction(over seconds: Double) async -> Double {
        let c0 = cpuSeconds()
        let t0 = ProcessInfo.processInfo.systemUptime
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
        let dt = ProcessInfo.processInfo.systemUptime - t0
        return dt > 0 ? (cpuSeconds() - c0) / dt : 0
    }

    /// Resident memory in MB.
    public static func residentMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576 : -1
    }
}
