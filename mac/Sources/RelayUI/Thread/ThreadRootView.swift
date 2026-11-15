import AppKit
import RelayCore
import UniformTypeIdentifiers

/// The controller's view: error strip, message table, read-only notice, and the
/// drop target for files. Lays its children out by frame.
final class ThreadRootView: NSView {
    weak var controller: ThreadViewController?
    let dropOverlay = ThreadDropOverlay()
    private var dropping = false { didSet { dropOverlay.isHidden = !dropping } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        autoresizesSubviews = false
        registerForDraggedTypes([.fileURL])
        dropOverlay.isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        controller?.layoutRoot()
        dropOverlay.frame = bounds
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { needsLayout = true }
    }

    override func viewWillStartLiveResize() {
        super.viewWillStartLiveResize()
        controller?.liveResizeWillStart()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        controller?.liveResizeDidEnd()
    }

    // MARK: Drop files to attach (v1 onDrop + dropOverlay)

    private func fileURLs(_ info: NSDraggingInfo) -> [URL] {
        let objs = info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                       options: [.urlReadingFileURLsOnly: true]) ?? []
        return objs.compactMap { ($0 as? NSURL) as URL? }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard controller?.acceptsDrops == true, !fileURLs(sender).isEmpty else { return [] }
        dropping = true
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { dropping ? .copy : [] }

    override func draggingExited(_ sender: NSDraggingInfo?) { dropping = false }

    override func draggingEnded(_ sender: NSDraggingInfo) { dropping = false }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dropping = false
        let urls = fileURLs(sender)
        guard !urls.isEmpty, let controller else { return false }
        controller.dropFiles(urls)
        return true
    }
}

/// "Drop to attach": blue outline and a label (v1 dropOverlay). Never takes clicks.
final class ThreadDropOverlay: NSView {
    private let label = ThreadTextLabel()
    private var title: ThreadMeasuredText?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        if title == nil {
            title = ThreadTextMeasurer().measure(ThreadTextSpec(text: "Drop to attach", role: .dropTitle, maxLines: 1), maxWidth: 400)
            label.set(title)
        }
        if let t = title {
            label.frame = CGRect(x: floor((bounds.width - t.width) / 2), y: floor((bounds.height - t.height) / 2),
                                 width: t.width, height: t.height)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 5.5, dy: 5.5), xRadius: 12, yRadius: 12)
        outline.lineWidth = 3
        ThreadPalette.blue.setStroke()
        outline.stroke()
        guard let t = title else { return }
        let pill = CGRect(x: floor((bounds.width - t.width) / 2) - 10, y: floor((bounds.height - t.height) / 2) - 10,
                          width: t.width + 20, height: t.height + 20)
        NSColor.windowBackgroundColor.withAlphaComponent(0.92).setFill()
        NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()
    }
}

/// Full-width red strip with white text (v1 thread error).
final class ThreadErrorStrip: NSView {
    private let label = ThreadTextLabel()
    private(set) var message: String?
    private var measured: ThreadMeasuredText?
    private var measuredAt: CGFloat = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    /// Height for `width` (measures one short string on demand).
    func height(for message: String?, width: CGFloat) -> CGFloat {
        guard let message, !message.isEmpty else {
            self.message = nil
            measured = nil
            label.set(nil)
            return 0
        }
        let maxW = max(40, width - 12)
        if self.message != message || measuredAt != maxW {
            measured = ThreadTextMeasurer().measure(ThreadTextSpec(text: message, role: .errorStrip), maxWidth: maxW)
            self.message = message
            measuredAt = maxW
            label.set(measured)
        }
        return (measured?.height ?? 0) + 12
    }

    var labelUsed: (frame: CGRect, used: CGSize) { (label.frame, label.renderedUsedSize) }

    override func layout() {
        super.layout()
        guard let t = measured else { return }
        label.frame = CGRect(x: floor((bounds.width - t.width) / 2), y: 6, width: t.width, height: t.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.systemRed.setFill()
        bounds.fill()
    }
}

/// "You can't reply to this conversation." under a divider.
final class ThreadNoticeView: NSView {
    static let text = "You can't reply to this conversation."
    private let label = ThreadTextLabel()
    private var measured: ThreadMeasuredText?
    private var measuredAt: CGFloat = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    func height(for width: CGFloat) -> CGFloat {
        let maxW = max(40, width - 24)
        if measuredAt != maxW {
            measured = ThreadTextMeasurer().measure(ThreadTextSpec(text: Self.text, role: .notice), maxWidth: maxW)
            measuredAt = maxW
            label.set(measured)
        }
        return 1 + 12 + (measured?.height ?? 0) + 12
    }

    var labelUsed: (frame: CGRect, used: CGSize) { (label.frame, label.renderedUsedSize) }

    override func layout() {
        super.layout()
        guard let t = measured else { return }
        label.frame = CGRect(x: floor((bounds.width - t.width) / 2), y: 13, width: t.width, height: t.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.setFill()
        CGRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
    }
}
