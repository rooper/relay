import AppKit

/// Simulates a user dragging the window edge: `viewWillStartLiveResize` to
/// every view, a series of frame changes with the run loop turning between
/// them, then `viewDidEndLiveResize` to every view.
///
/// AppKit's own `inLiveResize` stays false (only the window server can start
/// a real live resize), so views should key their live-resize behaviour off
/// the will-start / did-end callbacks.
@MainActor
public enum LabLiveResize {
    /// Sends `viewWillStartLiveResize` to every view in the window (frame view included).
    public static func willStart(_ window: NSWindow) { visit(window) { $0.viewWillStartLiveResize() } }

    /// Sends `viewDidEndLiveResize` to every view in the window.
    public static func didEnd(_ window: NSWindow) { visit(window) { $0.viewDidEndLiveResize() } }

    /// `steps` sizes from `from` to `to` (ends exactly at `to`).
    public static func frames(from: NSSize, to: NSSize, steps: Int) -> [NSSize] {
        let n = max(1, steps)
        return (1...n).map { i in
            let t = CGFloat(i) / CGFloat(n)
            return NSSize(width: (from.width + (to.width - from.width) * t).rounded(),
                          height: (from.height + (to.height - from.height) * t).rounded())
        }
    }

    /// A back-and-forth drag: shrink to `min`, grow to `max`, return to the start.
    public static func drag(from start: NSSize, min: NSSize, max: NSSize, steps: Int) -> [NSSize] {
        let third = Swift.max(1, steps / 3)
        return frames(from: start, to: min, steps: third) + frames(from: min, to: max, steps: third)
            + frames(from: max, to: start, steps: Swift.max(1, steps - 2 * third))
    }

    /// Runs the whole live resize; `stepPause` seconds between frames (default one 60 Hz frame).
    public static func run(_ window: OffscreenWindow, sizes: [NSSize], stepPause: Double = 1.0 / 60) async {
        willStart(window)
        for size in sizes {
            window.resize(to: size)
            try? await Task.sleep(nanoseconds: UInt64(Swift.max(0, stepPause) * 1e9))
        }
        didEnd(window)
    }

    private static func visit(_ window: NSWindow, _ body: (NSView) -> Void) {
        guard let root = window.contentView?.superview ?? window.contentView else { return }
        var stack = [root]
        while let v = stack.popLast() {
            body(v)
            stack.append(contentsOf: v.subviews)
        }
    }
}

/// New crash reports written by lab or dev processes.
public enum LabCrashReports {
    public static let defaultPrefixes = ["RelayLabRunner", "Relay Dev"]

    public static var directories: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [home.appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true),
                home.appendingPathComponent("Library/Logs/DiagnosticReports/Retired", isDirectory: true)]
    }

    /// Reports (`.ips`, `.crash`, `.hang`) named after one of `prefixes` and
    /// modified at or after `since`, oldest first.
    public static func find(since: Date, prefixes: [String] = defaultPrefixes, in dirs: [URL]? = nil) -> [URL] {
        let fm = FileManager.default
        var found: [(URL, Date)] = []
        for dir in dirs ?? directories {
            let items = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey],
                                                     options: [.skipsHiddenFiles])) ?? []
            for url in items {
                let name = url.lastPathComponent
                guard prefixes.contains(where: { name.hasPrefix($0) }),
                      ["ips", "crash", "hang", "diag"].contains(url.pathExtension.lowercased()),
                      let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                      mod >= since.addingTimeInterval(-1) else { continue }
                found.append((url, mod))
            }
        }
        return found.sorted { $0.1 < $1.1 }.map(\.0)
    }
}

/// Light / dark appearance for snapshots.
@MainActor
public enum LabAppearance {
    public static func set(_ window: NSWindow, dark: Bool) {
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        if let root = window.contentView?.superview ?? window.contentView {
            root.needsLayout = true
            root.needsDisplay = true
        }
    }
}

/// A view that counts its layout and draw passes, to prove an offscreen
/// window really lays out and draws (and to spot layout loops).
@MainActor
public final class LabProbeView: NSView {
    public private(set) var layoutCount = 0
    public private(set) var drawCount = 0
    public var fill: NSColor = .systemTeal

    public override init(frame: NSRect) {
        super.init(frame: frame)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    public override func layout() {
        super.layout()
        layoutCount += 1
    }

    public override func draw(_ dirtyRect: NSRect) {
        drawCount += 1
        fill.setFill()
        bounds.insetBy(dx: 2, dy: 2).fill()
        NSColor.labelColor.setStroke()
        NSBezierPath(rect: bounds.insetBy(dx: 1, dy: 1)).stroke()
    }
}

/// Pixel checks on snapshots.
public enum LabImageCheck {
    /// True when every sampled pixel has the same colour (nothing drew).
    public static func isBlank(_ image: CGImage, tolerance: Int = 3) -> Bool {
        let w = min(image.width, 480)
        let h = max(1, Int((Double(image.height) * Double(w) / Double(max(1, image.width))).rounded()))
        guard w > 0, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                         space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data else { return true }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let px = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        let r0 = Int(px[0]), g0 = Int(px[1]), b0 = Int(px[2]), a0 = Int(px[3])
        for i in stride(from: 0, to: w * h * 4, by: 4) {
            if abs(Int(px[i]) - r0) > tolerance || abs(Int(px[i + 1]) - g0) > tolerance
                || abs(Int(px[i + 2]) - b0) > tolerance || abs(Int(px[i + 3]) - a0) > tolerance {
                return false
            }
        }
        return true
    }
}

/// Brackets a stretch of a scenario where one known AppKit internal message is
/// expected (see gate.sh step 8): everything else printed with "!!!" still fails.
public enum LabAppKitLog {
    public static let beginMarker = "LAB-APPKIT-ALLOW-BEGIN"
    public static let endMarker = "LAB-APPKIT-ALLOW-END"

    public static func allow(_ symbol: String) {
        FileHandle.standardError.write(Data("\(beginMarker) \(symbol)\n".utf8))
    }

    public static func endAllow() {
        FileHandle.standardError.write(Data("\(endMarker)\n".utf8))
    }
}
