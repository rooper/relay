import AppKit
import RelayCore

// Text is measured and drawn by the same engine (TextKit 1: NSTextStorage +
// NSLayoutManager + NSTextContainer, line fragment padding 0) from the same
// attributed string, so the height measured off the main thread is the
// height the cell renders. TextKit 1 objects are safe on any thread as long
// as each instance stays on one thread.

/// A detected link (UTF-16 range into the attributed string).
struct ThreadLink: Sendable, Hashable {
    var location: Int
    var length: Int
    var url: URL
}

enum ThreadTextRole: Sendable, Hashable {
    /// Message text (14 pt), white on outgoing bubbles. `subject` is a bold first paragraph.
    case body(fromMe: Bool)
    /// 1–3 emoji at 44 pt, no bubble.
    case jumbo
    /// Caption, secondary colour (sender names, quote text, download notes).
    case caption
    /// Centered caption (timestamp separators, info rows).
    case captionCentered
    /// Bold caption (quote sender).
    case captionBold
    /// Status line under the last outgoing message.
    case status
    /// Red caption (failed note, download failed).
    case failed
    /// 13 pt label (file names in attachment tiles), truncated in the middle.
    case fileTitle
    /// 13 pt link ("Load earlier messages").
    case link
    /// Caption link ("Try Again" / "Delete" / "Retry").
    case linkCaption
    case badgeEmoji
    case badgeCount
    /// White callout on the red error strip, centered.
    case errorStrip
    /// Secondary callout, centered (read-only notice).
    case notice
    /// Secondary caption, centered (image tile errors).
    case tileCaption
    /// Title 3 bold (drop overlay).
    case dropTitle
}

/// Everything that determines how a piece of text lays out.
struct ThreadTextSpec: Sendable, Hashable {
    var text: String
    var role: ThreadTextRole
    var subject: String = ""
    var links: [ThreadLink] = []
    /// 0: unlimited.
    var maxLines: Int = 0

    var lineBreakMode: NSLineBreakMode {
        switch role {
        case .fileTitle: return .byTruncatingMiddle
        default: return maxLines > 0 ? .byTruncatingTail : .byWordWrapping
        }
    }

    private var alignment: NSTextAlignment {
        switch role {
        case .captionCentered, .errorStrip, .notice, .tileCaption: return .center
        default: return .natural
        }
    }

    private func font() -> NSFont {
        switch role {
        case .body: return ThreadFonts.body()
        case .jumbo: return ThreadFonts.jumbo()
        case .caption, .captionCentered, .failed, .linkCaption, .tileCaption: return ThreadFonts.caption()
        case .captionBold: return ThreadFonts.captionBold()
        case .status: return ThreadFonts.caption2Medium()
        case .fileTitle, .link: return ThreadFonts.regular13()
        case .badgeEmoji: return ThreadFonts.badgeEmoji()
        case .badgeCount: return ThreadFonts.badgeCount()
        case .errorStrip, .notice: return ThreadFonts.callout()
        case .dropTitle: return ThreadFonts.title3Bold()
        }
    }

    private func color() -> NSColor {
        switch role {
        case .body(let fromMe): return fromMe ? .white : .labelColor
        case .jumbo, .fileTitle, .dropTitle: return .labelColor
        case .caption, .captionCentered, .captionBold, .status, .badgeCount, .notice, .tileCaption: return .secondaryLabelColor
        case .failed: return .systemRed
        case .link, .linkCaption: return .linkColor
        case .badgeEmoji: return .labelColor
        case .errorStrip: return .white
        }
    }

    /// The exact string the cell renders (and the measurer lays out).
    func attributed() -> NSAttributedString {
        let para = NSMutableParagraphStyle()
        para.alignment = alignment
        para.lineBreakMode = lineBreakMode
        para.baseWritingDirection = .natural
        let attrs: [NSAttributedString.Key: Any] = [.font: font(), .foregroundColor: color(), .paragraphStyle: para]
        let out = NSMutableAttributedString()
        if !subject.isEmpty {
            let subjectPara = NSMutableParagraphStyle()
            subjectPara.setParagraphStyle(para)
            subjectPara.paragraphSpacing = 2
            var sAttrs = attrs
            sAttrs[.font] = ThreadFonts.bodyBold()
            sAttrs[.paragraphStyle] = subjectPara
            out.append(NSAttributedString(string: text.isEmpty ? subject : subject + "\n", attributes: sAttrs))
        }
        let base = out.length
        out.append(NSAttributedString(string: text, attributes: attrs))
        let total = out.length
        for link in links {
            let loc = base + link.location
            guard link.length > 0, loc >= base, loc + link.length <= total else { continue }
            let r = NSRange(location: loc, length: link.length)
            out.addAttribute(.link, value: link.url, range: r)
            out.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: r)
        }
        return out
    }
}

/// Measured text: lay it out in a container `width` wide (exact) to get `exactHeight`.
struct ThreadMeasuredText: Sendable, Hashable {
    var spec: ThreadTextSpec
    /// Container width the text was measured at and must be rendered at.
    var width: CGFloat
    /// TextKit's used height at `width`.
    var exactHeight: CGFloat
    /// Frame height (whole points, never less than `exactHeight`).
    var height: CGFloat { ceil(exactHeight - 0.001) }
    var size: CGSize { CGSize(width: width, height: height) }
}

/// One TextKit 1 stack used for measuring. Not thread-safe: one per thread.
final class ThreadTextMeasurer {
    private let storage = NSTextStorage()
    private let layoutManager = NSLayoutManager()
    private let container = NSTextContainer(size: CGSize(width: 100, height: CGFloat.greatestFiniteMagnitude))
    private(set) var measurements = 0

    init() {
        ThreadTextMeasurer.configure(layoutManager, container)
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
    }

    /// The settings every TextKit stack in the thread uses (measuring and rendering).
    static func configure(_ lm: NSLayoutManager, _ tc: NSTextContainer) {
        lm.backgroundLayoutEnabled = false
        lm.allowsNonContiguousLayout = false
        lm.usesFontLeading = true
        tc.lineFragmentPadding = 0
        tc.widthTracksTextView = false
        tc.heightTracksTextView = false
    }

    /// Points the container at `spec` laid out `width` wide.
    static func load(_ spec: ThreadTextSpec, width: CGFloat, storage: NSTextStorage, container: NSTextContainer) {
        container.size = CGSize(width: max(1, width), height: CGFloat.greatestFiniteMagnitude)
        container.maximumNumberOfLines = spec.maxLines
        container.lineBreakMode = spec.lineBreakMode
        storage.setAttributedString(spec.attributed())
    }

    private func used(_ spec: ThreadTextSpec, width: CGFloat) -> CGRect {
        measurements += 1
        Self.load(spec, width: width, storage: storage, container: container)
        layoutManager.ensureLayout(for: container)
        return layoutManager.usedRect(for: container)
    }

    /// Lays `spec` out at most `maxWidth` wide; the result is as narrow as the text allows.
    func measure(_ spec: ThreadTextSpec, maxWidth: CGFloat) -> ThreadMeasuredText {
        let limit = max(1, floor(maxWidth))
        let first = used(spec, width: limit)
        let width = min(limit, max(1, ceil(first.width - 0.001)))
        if width >= limit {
            return ThreadMeasuredText(spec: spec, width: limit, exactHeight: first.height)
        }
        // Lay out again at the narrower width: this is the layout the cell renders.
        let second = used(spec, width: width)
        return ThreadMeasuredText(spec: spec, width: width, exactHeight: second.height)
    }
}

/// Draws a measured, non-selectable piece of text with its own TextKit stack.
/// Clicks pass through to the cell (menus, hover, double-click).
final class ThreadTextLabel: NSView {
    /// Built on first use: many labels in a reused cell never show text.
    private final class Stack {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 100, height: CGFloat.greatestFiniteMagnitude))
        init() {
            ThreadTextMeasurer.configure(layoutManager, container)
            layoutManager.addTextContainer(container)
            storage.addLayoutManager(layoutManager)
        }
    }

    private var stack: Stack?
    private(set) var text: ThreadMeasuredText?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    func set(_ t: ThreadMeasuredText?) {
        guard t != text else { return }
        text = t
        if let t {
            let st = stack ?? Stack()
            stack = st
            ThreadTextMeasurer.load(t.spec, width: t.width, storage: st.storage, container: st.container)
        } else {
            stack?.storage.setAttributedString(NSAttributedString())
        }
        needsDisplay = true
    }

    /// TextKit's used size as rendered (for the clipping audit).
    var renderedUsedSize: CGSize {
        guard text != nil, let st = stack else { return .zero }
        st.layoutManager.ensureLayout(for: st.container)
        return st.layoutManager.usedRect(for: st.container).size
    }

    override func draw(_ dirtyRect: NSRect) {
        guard text != nil, let st = stack else { return }
        let range = st.layoutManager.glyphRange(for: st.container)
        st.layoutManager.drawBackground(forGlyphRange: range, at: .zero)
        st.layoutManager.drawGlyphs(forGlyphRange: range, at: .zero)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Selectable message text: an NSTextView on an explicit TextKit 1 stack
/// configured exactly like the measurer. Right-click shows the bubble menu.
final class ThreadSelectableText: NSTextView {
    private let backingStorage: NSTextStorage
    private(set) var text: ThreadMeasuredText?
    var menuProvider: (@MainActor () -> NSMenu?)?

    init() {
        let storage = NSTextStorage()
        let lm = NSLayoutManager()
        let tc = NSTextContainer(size: CGSize(width: 100, height: CGFloat.greatestFiniteMagnitude))
        ThreadTextMeasurer.configure(lm, tc)
        lm.addTextContainer(tc)
        storage.addLayoutManager(lm)
        backingStorage = storage
        super.init(frame: NSRect(x: 0, y: 0, width: 100, height: 20), textContainer: tc)
        isEditable = false
        isSelectable = true
        drawsBackground = false
        textContainerInset = .zero
        isVerticallyResizable = false
        isHorizontallyResizable = false
        autoresizingMask = []
        allowsUndo = false
        isAutomaticLinkDetectionEnabled = false
        displaysLinkToolTips = true
        focusRingType = .none
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        backingStorage = container?.layoutManager?.textStorage ?? NSTextStorage()
        super.init(frame: frameRect, textContainer: container)
    }

    func set(_ t: ThreadMeasuredText?, linkColor: NSColor) {
        linkTextAttributes = [.foregroundColor: linkColor,
                              .underlineStyle: NSUnderlineStyle.single.rawValue,
                              .cursor: NSCursor.pointingHand]
        guard t != text else { return }
        text = t
        if let t, let tc = textContainer {
            ThreadTextMeasurer.load(t.spec, width: t.width, storage: backingStorage, container: tc)
        } else {
            backingStorage.setAttributedString(NSAttributedString())
        }
        setSelectedRange(NSRange(location: 0, length: 0))
        needsDisplay = true
    }

    /// TextKit's used size as rendered (for the clipping audit).
    var renderedUsedSize: CGSize {
        guard let lm = layoutManager, let tc = textContainer, text != nil else { return .zero }
        lm.ensureLayout(for: tc)
        return lm.usedRect(for: tc).size
    }

    /// Plain text only: copying from a white outgoing bubble shouldn't paste white text.
    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }

    override func menu(for event: NSEvent) -> NSMenu? { menuProvider?() ?? super.menu(for: event) }
}

/// Pays the once-per-process costs of the first thread on a background thread:
/// emoji bitmaps, TextKit drawing, the SF Symbols the cells use.
enum ThreadWarmup {
    static let symbols: [(String, CGFloat)] = [("face.smiling", 14), ("exclamationmark.circle.fill", 10), ("photo", 22),
                                               ("doc", 17), ("film", 17), ("waveform", 17), ("arrow.up.circle", 17),
                                               ("person.crop.square", 17), ("play.circle.fill", 44),
                                               ("exclamationmark.triangle", 14)]

    static func run() {
        let side = 96
        guard let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        let gc = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = gc
        defer { NSGraphicsContext.restoreGraphicsState() }
        let measurer = ThreadTextMeasurer()
        let emoji = (Tapbacks.all + ["🎉", "😀", "👨‍👩‍👧‍👦", "🙏", "🔥"]).joined()
        let samples: [ThreadTextSpec] = [
            ThreadTextSpec(text: "Warm up text " + emoji, role: .body(fromMe: false)),
            ThreadTextSpec(text: "Warm up text " + emoji, role: .body(fromMe: true), subject: "Subject"),
            ThreadTextSpec(text: emoji, role: .jumbo),
            ThreadTextSpec(text: emoji, role: .badgeEmoji),
            ThreadTextSpec(text: "12 Delivered Today 3:41 PM", role: .status),
            ThreadTextSpec(text: "Ann Sample " + emoji, role: .caption),
            ThreadTextSpec(text: "مرحبا 日本語 Ǆ", role: .captionCentered),
        ]
        for spec in samples {
            let m = measurer.measure(spec, maxWidth: 400)
            let storage = NSTextStorage()
            let lm = NSLayoutManager()
            let tc = NSTextContainer(size: CGSize(width: m.width, height: CGFloat.greatestFiniteMagnitude))
            ThreadTextMeasurer.configure(lm, tc)
            lm.addTextContainer(tc)
            storage.addLayoutManager(lm)
            ThreadTextMeasurer.load(spec, width: m.width, storage: storage, container: tc)
            let range = lm.glyphRange(for: tc)
            lm.drawGlyphs(forGlyphRange: range, at: .zero)
        }
        for (name, size) in symbols {
            let config = NSImage.SymbolConfiguration(pointSize: size, weight: .regular)
                .applying(NSImage.SymbolConfiguration(paletteColors: [.black]))
            guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) else { continue }
            img.draw(in: CGRect(x: 0, y: 0, width: min(CGFloat(side), img.size.width), height: min(CGFloat(side), img.size.height)))
        }
    }
}
