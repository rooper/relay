import AppKit
import RelayCore

/// "Replying to Ann:" + the quoted text + a cancel button (v1 wording and look).
@MainActor
final class ComposeReplyRow: NSView {
    static let height: CGFloat = 18
    let icon = NSImageView()
    let title = ComposeStyle.label("", size: 11, weight: .bold, color: .secondaryLabelColor)
    let body = ComposeStyle.label("", size: 11, color: .secondaryLabelColor)
    let cancel: ComposeIconButton
    private var titleWidth: CGFloat = 0

    init(target: AnyObject?, cancelAction: Selector) {
        cancel = ComposeIconButton(symbol: "xmark.circle.fill", size: 13, target: target, action: cancelAction)
        super.init(frame: .zero)
        icon.image = ComposeStyle.symbol("arrowshape.turn.up.left.fill", size: 10)
        icon.contentTintColor = .secondaryLabelColor
        cancel.identifier = NSUserInterfaceItemIdentifier("compose.reply.cancel")
        cancel.toolTip = "Cancel reply"
        cancel.setAccessibilityLabel("Cancel reply")
        identifier = NSUserInterfaceItemIdentifier("compose.reply")
        for v in [icon, title, body, cancel] as [NSView] { addSubview(v) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    /// v1: "Replying to yourself:" / "Replying to <sender>:" and the text or "Attachment".
    static func title(for m: Message, in c: Conversation?) -> String {
        let who: String
        if m.fromMe {
            who = "yourself"
        } else if !m.senderName.isEmpty {
            who = m.senderName
        } else {
            who = c?.participant(id: m.senderId)?.displayName ?? "message"
        }
        return "Replying to \(who):"
    }

    static func body(for m: Message) -> String {
        let t = m.text.replacingOccurrences(of: "\n", with: " ")
        return t.isEmpty ? "Attachment" : t
    }

    func set(_ m: Message, in c: Conversation?) {
        title.stringValue = Self.title(for: m, in: c)
        body.stringValue = Self.body(for: m)
        titleWidth = ceil(title.fittingSize.width)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let lh: CGFloat = 15
        icon.frame = NSRect(x: 0, y: (h - 14) / 2, width: 14, height: 14)
        let cancelX = bounds.width - 16
        cancel.frame = NSRect(x: cancelX, y: (h - 16) / 2, width: 16, height: 16)
        let tw = min(titleWidth, max(0, (cancelX - 22) * 0.6))
        title.frame = NSRect(x: 19, y: (h - lh) / 2, width: tw, height: lh)
        let bx = 19 + tw + 4
        body.frame = NSRect(x: bx, y: (h - lh) / 2, width: max(0, cancelX - 6 - bx), height: lh)
    }
}

/// A one-line visible error inside the composer (e.g. a paste that couldn't be saved).
@MainActor
final class ComposeNoticeRow: NSView {
    static let height: CGFloat = 16
    let label = ComposeStyle.label("", size: 11, color: .systemRed)

    override init(frame: NSRect) {
        super.init(frame: frame)
        label.isSelectable = true
        label.identifier = NSUserInterfaceItemIdentifier("compose.notice")
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        label.frame = NSRect(x: 0, y: 0, width: bounds.width, height: bounds.height)
    }
}

/// One staged file: thumbnail (images) or the type's icon, the name, and a remove button.
@MainActor
final class ComposeFileChip: ComposeFilledView {
    static let height: CGFloat = 26
    let url: URL
    let icon = NSImageView()
    let label: NSTextField
    let remove: ComposeIconButton
    let width: CGFloat
    var onRemove: ((URL) -> Void)?

    init(url: URL) {
        self.url = url
        label = ComposeStyle.label(url.lastPathComponent, size: 11)
        label.lineBreakMode = .byTruncatingMiddle
        let lw = min(ceil(label.fittingSize.width), 160)
        width = 4 + 20 + 5 + lw + 3 + 16 + 5
        remove = ComposeIconButton(symbol: "xmark.circle.fill", size: 12)
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: Self.height))
        fill = ComposeStyle.chipFill
        cornerRadius = Self.height / 2
        identifier = NSUserInterfaceItemIdentifier("compose.chip")
        toolTip = url.lastPathComponent
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(url.lastPathComponent)

        icon.frame = NSRect(x: 4, y: 3, width: 20, height: 20)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.image = ComposeFileImages.icon(for: url)
        icon.wantsLayer = true
        icon.layer?.cornerRadius = 4
        icon.layer?.masksToBounds = true
        let lh: CGFloat = 15
        label.frame = NSRect(x: 29, y: (Self.height - lh) / 2, width: lw, height: lh)
        remove.frame = NSRect(x: width - 5 - 16, y: (Self.height - 16) / 2, width: 16, height: 16)
        remove.target = self
        remove.action = #selector(removeClicked)
        remove.identifier = NSUserInterfaceItemIdentifier("compose.chip.remove")
        remove.toolTip = "Remove \(url.lastPathComponent)"
        remove.setAccessibilityLabel("Remove \(url.lastPathComponent)")
        for v in [icon, label, remove] as [NSView] { addSubview(v) }

        if ComposeFileImages.isImage(url) {
            Task { [weak self] in
                guard let thumb = await ComposeFileImages.thumbnail(for: url, maxPixel: 80), let self else { return }
                self.icon.image = NSImage(cgImage: thumb, size: NSSize(width: 20, height: 20))
                self.icon.imageScaling = .scaleAxesIndependently
                self.icon.frame = self.thumbFrame(for: thumb)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Square-cropped look: aspect-fill a 20×20 slot by scaling the frame.
    private func thumbFrame(for img: CGImage) -> NSRect {
        let w = CGFloat(max(1, img.width)), h = CGFloat(max(1, img.height))
        let s = 20 / min(w, h)
        let fw = min(20, w * s), fh = min(20, h * s)
        return NSRect(x: 4 + (20 - fw) / 2, y: 3 + (20 - fh) / 2, width: fw, height: fh)
    }

    @objc private func removeClicked() { onRemove?(url) }
}

/// The horizontal strip of staged-file chips above the text field.
@MainActor
final class ComposeStagedStrip: NSView {
    static let height: CGFloat = 30
    var onRemove: ((URL) -> Void)?
    private let scroll = NSScrollView()
    private let doc = ComposeLayoutView()
    private var chips: [URL: ComposeFileChip] = [:]
    private(set) var files: [URL] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = NSUserInterfaceItemIdentifier("compose.strip")
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = false
        scroll.autohidesScrollers = true
        scroll.verticalScrollElasticity = .none
        scroll.scrollerStyle = .overlay
        scroll.documentView = doc
        addSubview(scroll)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    var chipViews: [ComposeFileChip] { files.compactMap { chips[$0] } }

    func setFiles(_ urls: [URL]) {
        files = urls
        var next: [URL: ComposeFileChip] = [:]
        for u in urls {
            if let c = chips[u] {
                next[u] = c
            } else {
                let c = ComposeFileChip(url: u)
                c.onRemove = { [weak self] url in self?.onRemove?(url) }
                doc.addSubview(c)
                next[u] = c
            }
        }
        for (u, c) in chips where next[u] == nil { c.removeFromSuperview() }
        chips = next
        placeChips()
    }

    private func placeChips() {
        var x: CGFloat = 2
        for u in files {
            guard let c = chips[u] else { continue }
            c.frame = NSRect(x: x, y: (Self.height - ComposeFileChip.height) / 2, width: c.width, height: ComposeFileChip.height)
            x += c.width + 6
        }
        doc.frame = NSRect(x: 0, y: 0, width: max(x, scroll.contentSize.width), height: Self.height)
    }

    override func layout() {
        super.layout()
        if scroll.frame != bounds {
            scroll.frame = bounds
            placeChips()
        }
    }
}
