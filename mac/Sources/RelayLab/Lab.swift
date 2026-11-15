import AppKit
import Darwin
import ImageIO

/// A window that may sit off every screen, so lab runs render real AppKit
/// views without appearing on the user's display or taking focus.
public final class OffscreenWindow: NSWindow {
    public static let origin = NSPoint(x: -30_000, y: -30_000)

    public convenience init(size: NSSize, title: String = "Relay Lab") {
        self.init(contentRect: NSRect(origin: Self.origin, size: size),
                  styleMask: [.titled, .resizable, .miniaturizable, .closable, .fullSizeContentView],
                  backing: .buffered, defer: false)
        self.title = title
        isReleasedWhenClosed = false
    }

    public override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    // Never key or main: even if the process were activated, keystrokes can't
    // land in an invisible window. Scenarios drive views directly instead.
    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }

    /// Shows the window off-screen without activating the app.
    public func showOffscreen() {
        setFrameOrigin(Self.origin)
        orderFrontRegardless()
    }

    /// Resizes keeping the off-screen origin.
    public func resize(to size: NSSize) {
        setFrame(NSRect(origin: Self.origin, size: size), display: true)
    }
}

/// Belt and braces: if the process is ever activated anyway, give focus back
/// at once and fail the scenario that was running.
@MainActor
public enum LabFocusGuard {
    public private(set) static var activations = 0
    private static var token: NSObjectProtocol?

    static func install() {
        guard token == nil else { return }
        token = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                                       object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                activations += 1
                NSApp.deactivate()
                FileHandle.standardError.write(Data("LAB: process was activated; deactivated it (focus returned)\n".utf8))
            }
        }
    }
}

public struct LabFailure: Error, CustomStringConvertible {
    public var description: String
    public init(_ description: String) { self.description = description }
}

/// One lab scenario. Runs on the main actor; awaits let the run loop turn.
@MainActor
public protocol LabScenario {
    var name: String { get }
    /// Seconds before the runner gives up on it.
    var timeout: Double { get }
    /// false: runs only when named with --scenario (e.g. scenarios meant to fail).
    var inAll: Bool { get }
    func run(_ lab: LabContext) async throws
}

public extension LabScenario {
    var timeout: Double { 120 }
    var inAll: Bool { true }
}

/// What a scenario can use: windows, waiting, checks, screenshots.
@MainActor
public final class LabContext {
    public let outDir: URL
    public let monitor: StallMonitor
    public private(set) var failures: [String] = []
    public private(set) var notes: [String] = []
    public private(set) var metrics: [LabMetric] = []
    private let scenario: String
    private var windows: [OffscreenWindow] = []

    init(outDir: URL, monitor: StallMonitor, scenario: String) {
        self.outDir = outDir
        self.monitor = monitor
        self.scenario = scenario
    }

    /// Labels stalls from here on as "<scenario>/<name>".
    public func step(_ name: String) {
        monitor.setLabel("\(scenario)/\(name)")
        note("step \(name)")
    }

    public func note(_ s: String) { notes.append(s) }

    /// A measured number for the report ("inbox build", 42.0, "ms").
    public func metric(_ name: String, _ value: Double, _ unit: String = "ms") {
        metrics.append(LabMetric(name: name, value: value, unit: unit))
    }

    /// Records a failure and keeps going.
    public func expect(_ condition: Bool, _ message: @autoclosure () -> String) {
        if !condition { failures.append(message()) }
    }

    /// Lets the run loop run for `seconds`.
    public func pump(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1e9))
    }

    /// Waits until the process is quiet: CPU under 5% over 0.5 s and no busy
    /// span over 16 ms in that window. Fails the scenario on timeout (a layout loop).
    public func waitForIdle(timeout: Double = 5, _ what: String = "") async {
        let start = ProcessInfo.processInfo.systemUptime
        while ProcessInfo.processInfo.systemUptime - start < timeout {
            let cpu = await CPUMeter.fraction(over: 0.5)
            if cpu < 0.05 && monitor.recentMaxMs(seconds: 0.5) < 16 { return }
        }
        failures.append("never went idle within \(timeout) s\(what.isEmpty ? "" : " (\(what))") — layout loop or runaway work")
    }

    public func makeWindow(size: NSSize = NSSize(width: 1100, height: 720), title: String = "Relay Lab") -> OffscreenWindow {
        let w = OffscreenWindow(size: size, title: title)
        windows.append(w)
        return w
    }

    /// Saves a PNG of the window (own windows need no Screen Recording
    /// permission) and returns the image. A snapshot where every pixel is the
    /// same colour means the window never drew: that's recorded as a failure.
    @discardableResult
    public func snapshot(_ window: NSWindow, _ name: String) -> CGImage? {
        let url = outDir.appendingPathComponent("\(scenario)-\(name).png")
        // The capture waits on the window server (25–120 ms); that's the lab's
        // cost, not the app's, so it doesn't count toward stall spans.
        guard let cg = monitor.excludingFromSpan({ Self.capture(window) }) else {
            failures.append("snapshot \(name): couldn't render the window")
            return nil
        }
        if monitor.excludingFromSpan({ LabImageCheck.isBlank(cg) }) {
            failures.append("snapshot \(name) is blank: the window didn't draw")
        }
        // PNG encoding is the slow part; it doesn't need the main thread.
        let image = LabSendableImage(image: cg)
        LabRunner.pendingWrites.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { LabRunner.pendingWrites.leave() }
            guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(dest, image.image, nil)
            CGImageDestinationFinalize(dest)
        }
        return cg
    }

    /// The window's pixels: the window server's copy when it has one,
    /// otherwise AppKit drawing the frame view into a bitmap.
    static func capture(_ window: NSWindow) -> CGImage? {
        typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        if let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") {
            let fn = unsafeBitCast(sym, to: CreateImage.self)
            if let cg = fn(.null, 1 << 3, UInt32(window.windowNumber), 1 << 0)?.takeRetainedValue(), !LabImageCheck.isBlank(cg) {
                return cg
            }
        }
        guard let view = window.contentView?.superview ?? window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep.cgImage
    }

    /// Snapshots the window in light then dark appearance ("<name>-light", "<name>-dark"),
    /// letting it lay out and draw in each, then restores its appearance.
    public func snapshotAppearances(_ window: NSWindow, _ name: String, settle: Double = 0.25) async {
        let saved = window.appearance
        for dark in [false, true] {
            LabAppearance.set(window, dark: dark)
            window.displayIfNeeded()
            await pump(settle)
            snapshot(window, "\(name)-\(dark ? "dark" : "light")")
        }
        window.appearance = saved
    }

    /// Simulated live resize through `sizes` (see LabLiveResize).
    public func liveResize(_ window: OffscreenWindow, through sizes: [NSSize], stepPause: Double = 1.0 / 60) async {
        await LabLiveResize.run(window, sizes: sizes, stepPause: stepPause)
    }

    func closeWindows() {
        for w in windows {
            // Detach the field editor first: AppKit's text input keeps the last
            // edited window alive otherwise, until some other field takes focus.
            w.endEditing(for: nil)
            w.makeFirstResponder(nil)
            w.orderOut(nil)
            w.close()
            // Something can keep a closed window alive past its scenario; drop
            // its view tree now so freeing it isn't billed to the next scenario.
            w.contentViewController = nil
            w.contentView = NSView()
        }
        windows.removeAll()
    }
}

/// Runs scenarios in a headless-looking AppKit process and writes a report.
///
///     RelayLabRunner --list
///     RelayLabRunner --out build/lab/x --scenario list-scroll,thread-open
///     RelayLabRunner --out build/lab/x --all
///
/// Exit code 0 only when every scenario passed: no failures, no stall over
/// 100 ms, CPU idle afterwards, no exception (exceptions crash the process).
@MainActor
public enum LabRunner {
    public struct Result: Codable {
        public var name: String
        public var passed: Bool
        public var failures: [String]
        public var notes: [String]
        public var stalls: StallMonitor.Summary
        public var cpuAfter: Double
        public var residentMB: Double
        public var seconds: Double
        public var metrics: [LabMetric] = []
    }

    /// Snapshot PNGs being written in the background (waited for before exit).
    nonisolated static let pendingWrites = DispatchGroup()

    public static func main(_ all: [any LabScenario]) -> Never {
        main(all, arguments: CommandLine.arguments)
    }

    /// Same, with the arguments given explicitly (the app's lab mode maps
    /// RELAY_LAB / RELAY_LAB_OUT onto `--scenario` / `--all` / `--out`).
    /// `warmUp`: extra one-time setup run before the first scenario, outside
    /// the measurements (an app paying its launch cost once, like `warmUp()`).
    public static func main(_ all: [any LabScenario], arguments args: [String],
                            warmUp extra: (@MainActor () async -> Void)? = nil) -> Never {
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        if args.contains("--list") {
            for s in all { print(s.name) }
            exit(0)
        }
        // --crash-check <unix seconds>: lab/dev crash reports written since then (exit 1 if any).
        if let since = value("--crash-check") {
            guard let t = Double(since) else {
                FileHandle.standardError.write(Data("--crash-check needs a unix time in seconds\n".utf8))
                exit(2)
            }
            let reports = LabCrashReports.find(since: Date(timeIntervalSince1970: t))
            for r in reports { print("CRASH REPORT: \(r.path)") }
            print(reports.isEmpty ? "no crash reports since \(since)" : "\(reports.count) crash report(s)")
            exit(reports.isEmpty ? 0 : 1)
        }
        let names = value("--scenario")?.split(separator: ",").map(String.init)
        let chosen = args.contains("--all") ? all.filter(\.inAll) : all.filter { names?.contains($0.name) == true }
        if chosen.isEmpty {
            FileHandle.standardError.write(Data("no scenarios chosen (use --all, --scenario a,b or --list)\n".utf8))
            exit(2)
        }
        let out = URL(fileURLWithPath: value("--out") ?? "build/lab/\(Int(Date().timeIntervalSince1970))", isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

        // Any AppKit exception (e.g. a table data-source mismatch) crashes: the gate must see it.
        UserDefaults.standard.set(true, forKey: "NSApplicationCrashOnExceptions")
        let app = NSApplication.shared
        // .prohibited: no Dock icon and the process can't be activated, so it
        // can never take the user's keyboard focus (.accessory still could be).
        app.setActivationPolicy(.prohibited)
        LabFocusGuard.install()
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical, .idleSystemSleepDisabled], reason: "Relay lab run")
        _ = activity

        let monitor = StallMonitor(sampleDir: out)
        monitor.start()
        Task { @MainActor in
            await warmUp()
            if let extra {
                await extra()
                monitor.reset(label: "warm-up")
            }
            var results: [Result] = []
            for s in chosen {
                results.append(await runOne(s, out: out, monitor: monitor))
            }
            write(results, to: out)
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in   // snapshot PNGs still encoding
                pendingWrites.notify(queue: .main) { cont.resume() }
            }
            let ok = results.allSatisfy(\.passed)
            print(ok ? "LAB PASS (\(results.count) scenarios) → \(out.path)" : "LAB FAIL → \(out.path)/report.md")
            exit(ok ? 0 : 1)
        }
        app.run()
        exit(4)
    }

    /// AppKit's first window, table and text layout load fonts and bundles
    /// (~200 ms, once per process: launch cost, not a freeze). Pay it before measuring.
    private static func warmUp() async {
        let w = OffscreenWindow(size: NSSize(width: 400, height: 300))
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let table = NSTableView()
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("c")))
        scroll.documentView = table
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        text.string = "Warm up 😀 مرحبا 日本語"
        let label = NSTextField(labelWithString: "Warm up")
        label.frame = NSRect(x: 0, y: 50, width: 200, height: 24)
        scroll.autoresizingMask = [.width, .height]
        w.contentView?.addSubview(scroll)
        w.contentView?.addSubview(text)
        w.contentView?.addSubview(label)
        w.showOffscreen()
        try? await Task.sleep(nanoseconds: 500_000_000)
        // The first live resize in a process pages in AppKit's live-resize
        // path (measured 130–200 ms once on a cold run, ~20 ms after).
        await LabLiveResize.run(w, sizes: LabLiveResize.drag(from: w.frame.size, min: NSSize(width: 300, height: 220),
                                                              max: NSSize(width: 600, height: 420), steps: 12))
        // The first window capture loads the screenshot machinery (~50 ms once).
        if let cg = LabContext.capture(w) { _ = LabImageCheck.isBlank(cg) }
        w.appearance = NSAppearance(named: .darkAqua)
        w.displayIfNeeded()
        w.appearance = nil
        try? await Task.sleep(nanoseconds: 100_000_000)
        w.orderOut(nil)
        w.close()
        try? await Task.sleep(nanoseconds: 200_000_000)
    }

    private static func runOne(_ s: any LabScenario, out: URL, monitor: StallMonitor) async -> Result {
        let ctx = LabContext(outDir: out, monitor: monitor, scenario: s.name)
        monitor.reset(label: s.name)
        let activationsBefore = LabFocusGuard.activations
        let windowsBefore = NSApp.windows.count
        // Windows earlier scenarios left behind still take part in every display
        // cycle; the count shows a leak before it shows up as slow scenarios.
        let titles = Dictionary(grouping: NSApp.windows.map { $0.title.isEmpty ? String(describing: type(of: $0)) : $0.title }, by: { $0 })
            .map { "\($0.key)×\($0.value.count)" }.sorted().joined(separator: ", ")
        ctx.note("windows at start: \(NSApp.windows.count) (\(NSApp.windows.filter(\.isVisible).count) visible): \(titles)")
        let t0 = ProcessInfo.processInfo.systemUptime
        // Hard timeout from a background thread: works even if main is wedged.
        let deadline = s.timeout + 15
        let name = s.name
        let killer = Thread {
            Thread.sleep(forTimeInterval: deadline)
            if Thread.current.isCancelled { return }
            let msg = "LAB FAIL: scenario \(name) still running after \(Int(deadline)) s (main thread wedged?) → \(out.path)\n"
            FileHandle.standardError.write(Data(msg.utf8))
            try? msg.write(to: out.appendingPathComponent("report.md"), atomically: true, encoding: .utf8)
            exit(3)
        }
        killer.start()
        do {
            try await s.run(ctx)
        } catch {
            ctx.expect(false, "threw: \(error)")
        }
        killer.cancel()   // checked when its sleep ends
        ctx.step("idle-check")
        await ctx.pump(0.5)
        let cpu = await CPUMeter.fraction(over: 2)
        ctx.expect(LabFocusGuard.activations == activationsBefore && !NSApp.isActive,
                   "lab process was activated during the scenario (could have taken the user's keyboard focus)")
        ctx.expect(cpu < 0.05, String(format: "CPU %.0f%% after the scenario went quiet (layout loop?)", cpu * 100))
        let summary = monitor.reset(label: "between")
        let over = summary.stalls.filter { $0.durationMs > 100 }
        for st in over {
            ctx.expect(false, String(format: "main thread blocked %.0f ms at %@%@", st.durationMs, st.label,
                                     st.sampleFile.map { " (sample: \($0))" } ?? ""))
        }
        ctx.closeWindows()
        // Closed windows can outlive the scenario (async work still holding
        // their controllers) and then free their view trees on main during the
        // NEXT scenario, billing it for this one's teardown. Let that happen
        // here, outside any measurement; whatever is still alive is noted.
        let settleDeadline = ProcessInfo.processInfo.systemUptime + 1
        while NSApp.windows.count > windowsBefore, ProcessInfo.processInfo.systemUptime < settleDeadline {
            await ctx.pump(0.1)
        }
        if NSApp.windows.count > windowsBefore {
            ctx.note("windows still alive 1 s after the scenario: \(NSApp.windows.count - windowsBefore)")
        }
        let rss = CPUMeter.residentMB()
        return Result(name: s.name, passed: ctx.failures.isEmpty, failures: ctx.failures, notes: ctx.notes,
                      stalls: summary, cpuAfter: cpu, residentMB: rss, seconds: ProcessInfo.processInfo.systemUptime - t0,
                      metrics: ctx.metrics)
    }

    private static func write(_ results: [Result], to out: URL) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(results) { try? data.write(to: out.appendingPathComponent("report.json")) }
        var md = "# Lab report\n\n| scenario | result | max stall | p99 span | >50 ms | CPU after | RSS | s |\n|---|---|---|---|---|---|---|---|\n"
        for r in results {
            md += String(format: "| %@ | %@ | %.0f ms | %.1f ms | %d | %.1f%% | %.0f MB | %.1f |\n",
                         r.name, r.passed ? "PASS" : "**FAIL**", r.stalls.maxMs, r.stalls.p99Ms, r.stalls.over50ms,
                         r.cpuAfter * 100, r.residentMB, r.seconds)
        }
        for r in results where !r.failures.isEmpty {
            md += "\n## \(r.name)\n" + r.failures.map { "- \($0)" }.joined(separator: "\n") + "\n"
        }
        let measured = results.filter { !$0.metrics.isEmpty }
        if !measured.isEmpty {
            md += "\n## Measurements\n\n| scenario | metric | value |\n|---|---|---|\n"
            for r in measured {
                for m in r.metrics {
                    md += "| \(r.name) | \(m.name) | \(m.formatted) |\n"
                }
            }
        }
        try? md.write(to: out.appendingPathComponent("report.md"), atomically: true, encoding: .utf8)
    }
}

/// One measured number in a lab report.
public struct LabMetric: Codable, Sendable {
    public var name: String
    public var value: Double
    public var unit: String

    public init(name: String, value: Double, unit: String) {
        self.name = name
        self.value = value
        self.unit = unit
    }

    public var formatted: String {
        let v = abs(value) >= 100 || value == value.rounded() ? String(format: "%.0f", value) : String(format: "%.2f", value)
        return unit.isEmpty ? v : "\(v) \(unit)"
    }
}

/// CGImage is immutable and thread-safe.
struct LabSendableImage: @unchecked Sendable {
    let image: CGImage
}
