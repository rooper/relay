import AppKit
import RelayCore

// Small views inside thread cells. All lay out by frame; none use Auto Layout.

/// What cells ask the thread controller to do.
@MainActor
protocol ThreadCellHost: AnyObject {
    var cellMedia: MediaProviding { get }
    func cellMenu(for message: Message) -> NSMenu?
    func cellReact(_ message: Message, from view: NSView)
    func cellShowReactions(_ message: Message, from view: NSView)
    func cellOpen(_ message: Message, _ attachment: Attachment)
    func cellRetry(_ message: Message)
    func cellDelete(_ message: Message)
    func cellLoadEarlier()
}

@MainActor
enum ThreadSymbols {
    private static var cache: [String: NSImage] = [:]

    static func image(_ name: String, pointSize: CGFloat, weight: NSFont.Weight = .regular) -> NSImage? {
        let key = "\(name)|\(pointSize)|\(weight.rawValue)"
        if let c = cache[key] { return c }
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
        if let img { cache[key] = img }
        return img
    }
}

/// A symbol drawn in one colour (template image, tinted at draw time).
final class ThreadSymbolView: NSView {
    var image: NSImage? { didSet { needsDisplay = true } }
    var tint: NSColor = .secondaryLabelColor { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let image else { return }
        let s = image.size
        guard s.width > 0, s.height > 0 else { return }
        let scale = min(1, min(bounds.width / s.width, bounds.height / s.height))
        let size = CGSize(width: s.width * scale, height: s.height * scale)
        let r = CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                       width: size.width, height: size.height)
        let tinted = image.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [tint])) ?? image
        tinted.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

/// Clickable text in the link colour.
final class ThreadLinkButton: NSView {
    let label = ThreadTextLabel()
    var onClick: (@MainActor () -> Void)?
    private var pressed = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    func set(_ t: ThreadMeasuredText?) {
        label.set(t)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        label.frame = bounds
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func mouseDown(with event: NSEvent) { pressed = true }

    override func mouseUp(with event: NSEvent) {
        defer { pressed = false }
        guard pressed, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onClick?()
    }

    /// For tests and the lab (never synthesises events).
    func performClick() { onClick?() }
}

/// Round avatar (image from MediaProviding, placeholder colour until it arrives).
final class ThreadAvatarView: NSView {
    private(set) var key: AvatarKey?
    private var image: CGImage?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.contentsGravity = .resizeAspectFill
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var wantsUpdateLayer: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func set(key: AvatarKey?, image: CGImage?) {
        self.key = key
        self.image = image
        needsDisplay = true
    }

    func setImage(_ image: CGImage?) {
        self.image = image
        needsDisplay = true
    }

    override func updateLayer() {
        guard let layer else { return }
        layer.cornerRadius = bounds.width / 2
        layer.contents = image
        let base = key.flatMap { ThreadPalette.color(hex: $0.colorHex) } ?? ThreadPalette.fallbackAvatar
        layer.backgroundColor = image == nil ? base.cgColor : NSColor.clear.cgColor
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.width / 2
    }
}

/// v1 ReplyQuote: tinted rounded box, bar, sender and up to two lines.
final class ThreadQuoteView: NSView {
    private let name = ThreadTextLabel()
    private let text = ThreadTextLabel()
    private var data: ThreadQuoteLayout?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(name)
        addSubview(text)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    func set(_ q: ThreadQuoteLayout) {
        data = q
        name.set(q.name)
        text.set(q.text)
        name.isHidden = q.name == nil
        needsLayout = true
        needsDisplay = true
    }

    var labels: [ThreadTextLabel] { [name, text].filter { !$0.isHidden } }

    override func layout() {
        super.layout()
        guard let q = data else { return }
        if let n = q.name { name.frame = CGRect(origin: q.nameOrigin, size: n.size) }
        text.frame = CGRect(origin: q.textOrigin, size: q.text.size)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let q = data else { return }
        NSColor.labelColor.withAlphaComponent(0.05).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 12, yRadius: 12).fill()
        NSColor.secondaryLabelColor.withAlphaComponent(0.25).setFill()
        NSBezierPath(roundedRect: q.barRel, xRadius: 1.5, yRadius: 1.5).fill()
    }
}

/// v1 ReactionBadge: capsule of emoji and counts; blue when one is yours.
final class ThreadBadgeView: NSView {
    private var labels: [ThreadTextLabel] = []
    private var data: ThreadBadgeLayout?
    var onClick: (@MainActor () -> Void)?
    private var pressed = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.12
        layer?.shadowRadius = 1
        layer?.shadowOffset = CGSize(width: 0, height: -0.5)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    var textLabels: [ThreadTextLabel] { Array(labels.prefix(data?.items.count ?? 0)) }

    func set(_ b: ThreadBadgeLayout) {
        data = b
        toolTip = b.tooltip
        while labels.count < b.items.count {
            let l = ThreadTextLabel()
            labels.append(l)
            addSubview(l)
        }
        for (i, l) in labels.enumerated() {
            if i < b.items.count {
                l.isHidden = false
                l.set(b.items[i].text)
            } else {
                l.isHidden = true
                l.set(nil)
            }
        }
        needsLayout = true
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        guard let b = data else { return }
        for (i, item) in b.items.enumerated() where i < labels.count {
            labels[i].frame = CGRect(origin: item.origin, size: item.text.size)
        }
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: bounds.height / 2, cornerHeight: bounds.height / 2,
                                   transform: nil)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let b = data else { return }
        let r = bounds.insetBy(dx: 0.25, dy: 0.25)
        let path = NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2)
        (b.mine ? ThreadPalette.blue.withAlphaComponent(0.9) : NSColor.controlBackgroundColor).setFill()
        path.fill()
        NSColor.separatorColor.setStroke()
        path.lineWidth = 0.5
        path.stroke()
    }

    override func mouseDown(with event: NSEvent) { pressed = true }

    override func mouseUp(with event: NSEvent) {
        defer { pressed = false }
        guard pressed, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onClick?()
    }
}

/// v1 ReactButton: smiley in a circle beside the bubble, visible on hover.
final class ThreadReactButton: NSView {
    private let symbol = ThreadSymbolView()
    var onClick: (@MainActor () -> Void)?
    private var pressed = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        symbol.image = ThreadSymbols.image("face.smiling", pointSize: 14)
        symbol.tint = .secondaryLabelColor
        addSubview(symbol)
        toolTip = "React (⌘T reacts to the last message)"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override func layout() {
        super.layout()
        symbol.frame = bounds
    }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 0.25, dy: 0.25)
        let path = NSBezierPath(ovalIn: r)
        NSColor.controlBackgroundColor.setFill()
        path.fill()
        NSColor.separatorColor.setStroke()
        path.lineWidth = 0.5
        path.stroke()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        alphaValue > 0.01 && !isHidden ? super.hitTest(point) : nil
    }

    override func mouseDown(with event: NSEvent) { pressed = true }

    override func mouseUp(with event: NSEvent) {
        defer { pressed = false }
        guard pressed, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onClick?()
    }
}

/// v1 failed note: red icon and selectable "Not delivered: …".
final class ThreadFailedNoteView: NSView {
    private let icon = ThreadSymbolView()
    let text = ThreadSelectableText()
    private var data: ThreadFailedLayout?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        icon.image = ThreadSymbols.image("exclamationmark.circle.fill", pointSize: 10)
        icon.tint = .systemRed
        addSubview(icon)
        addSubview(text)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    func set(_ f: ThreadFailedLayout) {
        data = f
        text.set(f.text, linkColor: .linkColor)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard let f = data else { return }
        icon.frame = f.iconRel
        text.frame = CGRect(origin: f.textOrigin, size: f.text.size)
    }
}

/// A photo/video tile or a file chip (v1 AttachmentView). Double-click opens it.
final class ThreadAttachmentTile: NSView {
    enum State: Equatable { case loading, image, noPreview, failed(String) }

    private(set) var data: ThreadAttachmentLayout?
    private(set) var state: State = .loading
    private let imageLayer = CALayer()
    private let symbol = ThreadSymbolView()
    private let play = ThreadSymbolView()
    private let title = ThreadTextLabel()
    private let subtitle = ThreadTextLabel()
    private let caption = ThreadTextLabel()
    let retry = ThreadLinkButton()
    /// Bottom-trailing spinner on an outgoing photo still uploading (v1).
    private let sendingBadge = NSView()
    private let sendingSpinner = NSProgressIndicator()
    var onOpen: (@MainActor () -> Void)?
    var onRetry: (@MainActor () -> Void)?
    private var overlayTexts: (title: ThreadMeasuredText, subtitle: ThreadMeasuredText, caption: ThreadMeasuredText, retry: ThreadMeasuredText)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        imageLayer.contentsGravity = .resizeAspectFill
        imageLayer.masksToBounds = true
        layer?.addSublayer(imageLayer)
        for v in [symbol, play, title, subtitle, caption, retry] as [NSView] { addSubview(v) }
        play.image = ThreadSymbols.image("play.circle.fill", pointSize: 44)
        play.tint = NSColor.white.withAlphaComponent(0.9)
        retry.onClick = { [weak self] in self?.onRetry?() }
        sendingBadge.wantsLayer = true
        sendingBadge.layer?.cornerRadius = 14
        sendingBadge.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.35).cgColor
        sendingSpinner.style = .spinning
        sendingSpinner.controlSize = .small
        sendingSpinner.isDisplayedWhenStopped = false
        sendingSpinner.appearance = NSAppearance(named: .darkAqua)
        sendingSpinner.frame = NSRect(x: 6, y: 6, width: 16, height: 16)
        sendingBadge.addSubview(sendingSpinner)
        sendingBadge.isHidden = true
        sendingBadge.setAccessibilityLabel("Sending")
        addSubview(sendingBadge)
    }

    /// Whether the uploading spinner is showing (tests, lab).
    var showsSendingSpinner: Bool { !sendingBadge.isHidden }

    private func updateSendingBadge() {
        let visual: Bool
        if case .visual = data?.style { visual = true } else { visual = false }
        let on = visual && data?.sending == true && window != nil
        sendingBadge.isHidden = !on
        if on { sendingSpinner.startAnimation(nil) } else { sendingSpinner.stopAnimation(nil) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateSendingBadge()   // no spinner animating in a detached/reused cell
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    var textLabels: [ThreadTextLabel] { [title, subtitle, caption].filter { !$0.isHidden } }

    func set(_ a: ThreadAttachmentLayout) {
        data = a
        toolTip = a.tooltip.isEmpty ? nil : a.tooltip
        switch a.style {
        case .visual:
            layer?.cornerRadius = 16
            state = .loading
            imageLayer.contents = nil
        case .chip(let sym, let t, let s, _, _, _):
            layer?.cornerRadius = 14
            symbol.image = ThreadSymbols.image(sym, pointSize: 17)
            symbol.tint = .labelColor
            title.set(t)
            subtitle.set(s)
            imageLayer.contents = nil
            state = .noPreview
        }
        refresh()
    }

    func setImage(_ image: CGImage) {
        state = .image
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = image
        CATransaction.commit()
        refresh()
    }

    func setNoPreview() {
        state = .noPreview
        refresh()
    }

    func setFailed(_ message: String) {
        state = .failed(message)
        toolTip = message
        refresh()
    }

    func setLoading() {
        state = .loading
        imageLayer.contents = nil
        refresh()
    }

    /// Tile texts for the no-preview / error states, measured on demand (visible tiles only, tiny strings).
    private func measureOverlay(_ a: ThreadAttachmentLayout, message: String) {
        let m = ThreadTextMeasurer()
        let w = max(20, a.frame.width - 16)
        overlayTexts = (m.measure(ThreadTextSpec(text: a.fileTitle, role: .fileTitle, maxLines: 1), maxWidth: w),
                        m.measure(ThreadTextSpec(text: a.fileSubtitle, role: .caption, maxLines: 1), maxWidth: w),
                        m.measure(ThreadTextSpec(text: message, role: .tileCaption, maxLines: 2), maxWidth: w),
                        m.measure(ThreadTextSpec(text: "Retry", role: .linkCaption, maxLines: 1), maxWidth: w))
    }

    private func refresh() {
        guard let a = data else { return }
        let visual: Bool
        if case .visual = a.style { visual = true } else { visual = false }
        updateSendingBadge()
        play.isHidden = true
        retry.isHidden = true
        caption.isHidden = true
        if !visual {
            symbol.isHidden = false
            title.isHidden = false
            subtitle.isHidden = false
        } else {
            switch state {
            case .image:
                symbol.isHidden = true
                title.isHidden = true
                subtitle.isHidden = true
                if case .visual(let video) = a.style { play.isHidden = !video }
            case .loading:
                // v1: a video shows its play badge from the start.
                let video: Bool
                if case .visual(let v) = a.style { video = v } else { video = false }
                play.isHidden = !video
                symbol.isHidden = video
                symbol.image = ThreadSymbols.image("photo", pointSize: 22)
                symbol.tint = .tertiaryLabelColor
                title.isHidden = true
                subtitle.isHidden = true
            case .noPreview:
                measureOverlay(a, message: "")
                symbol.isHidden = false
                symbol.image = ThreadSymbols.image(a.attachment.kind == "video" ? "film" : "doc", pointSize: 17)
                symbol.tint = .labelColor
                title.isHidden = false
                subtitle.isHidden = false
                title.set(overlayTexts?.title)
                subtitle.set(overlayTexts?.subtitle)
            case .failed(let msg):
                measureOverlay(a, message: msg)
                symbol.isHidden = false
                symbol.image = ThreadSymbols.image("exclamationmark.triangle", pointSize: 14)
                symbol.tint = .systemOrange
                title.isHidden = true
                subtitle.isHidden = true
                caption.isHidden = false
                caption.set(overlayTexts?.caption)
                retry.isHidden = false
                retry.set(overlayTexts?.retry)
            }
        }
        needsLayout = true
        needsDisplay = true
    }

    override func updateLayer() {
        layer?.backgroundColor = ThreadPalette.incoming.cgColor
    }

    override func layout() {
        super.layout()
        guard let a = data else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.frame = bounds
        CATransaction.commit()
        sendingBadge.frame = NSRect(x: bounds.width - 28 - 6, y: bounds.height - 28 - 6, width: 28, height: 28)
        switch a.style {
        case .chip(_, let t, let s, let iconRel, let tOrigin, let sOrigin):
            symbol.frame = iconRel
            title.frame = CGRect(origin: tOrigin, size: t.size)
            subtitle.frame = CGRect(origin: sOrigin, size: s.size)
        case .visual:
            play.frame = bounds
            let b = bounds
            switch state {
            case .image:
                break
            case .loading:
                symbol.frame = b
            case .noPreview:
                guard let o = overlayTexts else { break }
                let stackH = 22 + 4 + o.title.height + 1 + o.subtitle.height
                var y = max(0, (b.height - stackH) / 2)
                if stackH > b.height {
                    // Too short for the icon: name and size only.
                    symbol.frame = .zero
                    y = max(0, (b.height - o.title.height - o.subtitle.height - 1) / 2)
                } else {
                    symbol.frame = CGRect(x: 0, y: y, width: b.width, height: 22)
                    y += 26
                }
                title.frame = CGRect(x: (b.width - o.title.width) / 2, y: y, width: o.title.width, height: o.title.height)
                subtitle.frame = CGRect(x: (b.width - o.subtitle.width) / 2, y: y + o.title.height + 1,
                                        width: o.subtitle.width, height: o.subtitle.height)
            case .failed:
                guard let o = overlayTexts else { break }
                let full = 18 + 4 + o.caption.height + 4 + o.retry.height
                if full <= b.height {
                    var y = (b.height - full) / 2
                    symbol.frame = CGRect(x: 0, y: y, width: b.width, height: 18)
                    y += 22
                    caption.frame = CGRect(x: (b.width - o.caption.width) / 2, y: y, width: o.caption.width, height: o.caption.height)
                    y += o.caption.height + 4
                    retry.frame = CGRect(x: (b.width - o.retry.width) / 2, y: y, width: o.retry.width, height: o.retry.height)
                } else {
                    // Very short tile: icon and Retry side by side; the error is in the tooltip.
                    caption.isHidden = true
                    symbol.frame = CGRect(x: b.width / 2 - o.retry.width / 2 - 22, y: (b.height - 18) / 2, width: 18, height: 18)
                    retry.frame = CGRect(x: b.width / 2 - o.retry.width / 2, y: (b.height - o.retry.height) / 2,
                                         width: o.retry.width, height: o.retry.height)
                }
            }
        }
    }

    /// v1: a single click opens the attachment in Quick Look.
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { return super.mouseDown(with: event) }   // context menu
        if event.clickCount == 1, data?.openable == true { onOpen?() }
    }
}
