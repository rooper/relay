import AppKit
import RelayCore

// Table cells. Each lays out by frame from a precomputed ThreadItemLayout;
// nothing here measures text or decides heights.

/// Common base: flipped, layer-backed, reused by identifier.
class ThreadCell: NSView {
    weak var host: ThreadCellHost?
    private(set) var item: ThreadItemLayout?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        // Labels, symbols and bubbles draw into the cell's one layer; only views that
        // need their own (text view, images, badge shadow, typing dots) ask for one.
        canDrawSubviewsIntoLayer = true
        autoresizingMask = [.width]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    func configure(_ item: ThreadItemLayout?, host: ThreadCellHost) {
        self.host = host
        self.item = item
        needsLayout = true
    }

    /// Labels and text views with their frames, for the clipping audit.
    var auditTexts: [(name: String, frame: CGRect, used: CGSize)] { [] }
}

/// Row view: draws nothing but the search-hit flash (yellow, behind the cell).
final class ThreadRowView: NSTableRowView {
    static let identifier = NSUserInterfaceItemIdentifier("ThreadRowView")
    private let flashLayer = CALayer()
    private(set) var flashing = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        flashLayer.cornerRadius = 10
        flashLayer.opacity = 0
        layer?.addSublayer(flashLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override func drawBackground(in dirtyRect: NSRect) {}
    override func drawSelection(in dirtyRect: NSRect) {}

    func setFlash(_ on: Bool, animated: Bool) {
        guard on != flashing || !animated else { return }
        flashing = on
        CATransaction.begin()
        if animated {
            CATransaction.setAnimationDuration(on ? 0.2 : 0.35)
        } else {
            CATransaction.setDisableActions(true)
        }
        flashLayer.opacity = on ? 1 : 0
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var color = NSColor.systemYellow.withAlphaComponent(0.25).cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance { color = NSColor.systemYellow.withAlphaComponent(0.25).cgColor }
        flashLayer.backgroundColor = color
        let inset = ThreadMetrics.hPad - 4
        flashLayer.frame = CGRect(x: inset, y: 0, width: max(0, bounds.width - 2 * inset), height: bounds.height)
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsLayout = true
    }
}

/// Empty space: bottom-aligns short threads, and pads the top and bottom.
final class ThreadSpacerCell: ThreadCell {
    static let identifier = NSUserInterfaceItemIdentifier("ThreadSpacerCell")
}

/// "Load earlier messages".
final class ThreadEarlierCell: ThreadCell {
    static let identifier = NSUserInterfaceItemIdentifier("ThreadEarlierCell")
    let link = ThreadLinkButton()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(link)
        link.onClick = { [weak self] in self?.host?.cellLoadEarlier() }
    }

    override func configure(_ item: ThreadItemLayout?, host: ThreadCellHost) {
        super.configure(item, host: host)
        if case .earlier(let t, _)? = item?.body { link.set(t) }
    }

    override func layout() {
        super.layout()
        guard case .earlier(let t, let top)? = item?.body else { return }
        link.frame = CGRect(x: floor((bounds.width - t.width) / 2), y: top, width: t.width, height: t.height)
    }

    override var auditTexts: [(name: String, frame: CGRect, used: CGSize)] {
        [("earlier", link.frame, link.label.renderedUsedSize)]
    }
}

/// Timestamp separator or info row.
final class ThreadCaptionCell: ThreadCell {
    static let identifier = NSUserInterfaceItemIdentifier("ThreadCaptionCell")
    private let label = ThreadTextLabel()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(label)
    }

    override func configure(_ item: ThreadItemLayout?, host: ThreadCellHost) {
        super.configure(item, host: host)
        if case .caption(let t, _)? = item?.body { label.set(t) }
    }

    override func layout() {
        super.layout()
        guard case .caption(let t, let top)? = item?.body else { return }
        label.frame = CGRect(x: floor((bounds.width - t.width) / 2), y: top, width: t.width, height: t.height)
    }

    override var auditTexts: [(name: String, frame: CGRect, used: CGSize)] {
        [("caption", label.frame, label.renderedUsedSize)]
    }
}

/// v1 TypingBubble: three dots pulsing in an incoming bubble. Core Animation
/// runs the pulse in the render server, so the app stays idle.
final class ThreadTypingCell: ThreadCell {
    static let identifier = NSUserInterfaceItemIdentifier("ThreadTypingCell")
    private let bubble = ThreadBubbleBackground()
    private var dots: [CALayer] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(bubble)
        bubble.wantsLayer = true
        canDrawSubviewsIntoLayer = false
        for _ in 0..<3 {
            let d = CALayer()
            d.cornerRadius = 3.5
            d.opacity = 0.35
            dots.append(d)
            bubble.layer?.addSublayer(d)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { startPulse() }
    }

    private func startPulse() {
        let period = 2 * Double.pi / 5   // v1: phase = t × 5
        let now = CACurrentMediaTime()
        for (i, d) in dots.enumerated() {
            guard d.animation(forKey: "pulse") == nil else { continue }
            let a = CAKeyframeAnimation(keyPath: "opacity")
            a.values = [0.35, 1.0, 0.35, 0.35]
            a.keyTimes = [0, 0.25, 0.5, 1]
            a.duration = period
            a.repeatCount = .infinity
            a.beginTime = now + Double(i) * 0.18
            a.isRemovedOnCompletion = false
            d.add(a, forKey: "pulse")
        }
    }

    var isPulsing: Bool { dots.allSatisfy { $0.animation(forKey: "pulse") != nil } }

    override func layout() {
        super.layout()
        let t = ThreadMetrics.tail
        bubble.frame = CGRect(x: ThreadMetrics.hPad, y: 6, width: 14 + 7 * 3 + 4 * 2 + 14 + t, height: 29)
        bubble.fromMe = false
        bubble.tail = true
        bubble.color = ThreadPalette.incoming
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var color: CGColor = NSColor.secondaryLabelColor.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance { color = NSColor.secondaryLabelColor.cgColor }
        for (i, d) in dots.enumerated() {
            d.frame = CGRect(x: t + 14 + CGFloat(i) * 11, y: 11, width: 7, height: 7)
            d.backgroundColor = color
        }
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsLayout = true
    }
}

/// A message: avatar, sender, quote, attachments, bubble, badge, notes, status.
/// Parts most messages don't have are created the first time a row needs them.
final class ThreadBubbleCell: ThreadCell {
    static let identifier = NSUserInterfaceItemIdentifier("ThreadBubbleCell")

    private let block = ThreadBubbleBackground()
    let text = ThreadSelectableText()
    let react = ThreadReactButton()
    private var avatar: ThreadAvatarView?
    private var sender: ThreadTextLabel?
    private var quote: ThreadQuoteView?
    private var tiles: [ThreadAttachmentTile] = []
    private(set) var badge: ThreadBadgeView?
    private var failed: ThreadFailedNoteView?
    private(set) var tryAgain: ThreadLinkButton?
    private(set) var deleteLink: ThreadLinkButton?
    private var note: ThreadTextLabel?
    private var status: ThreadTextLabel?
    private var token: UInt64 = 0
    private var tasks: [Task<Void, Never>] = []
    private var hovering = false
    private var tracking: NSTrackingArea?
    /// ⌘T keeps the button up while the picker is open.
    var forceReactButton = false { didSet { updateReactVisibility() } }

    var bubbleLayout: ThreadBubbleLayout? {
        if case .bubble(let b)? = item?.body { return b }
        return nil
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // Own layers: the bubble fades to 70% while sending, the button on hover.
        block.wantsLayer = true
        react.wantsLayer = true
        addSubview(block)
        addSubview(react)
        block.addSubview(text)
        text.menuProvider = { [weak self] in self?.contextMenu() }
        react.onClick = { [weak self] in
            guard let self, let m = self.bubbleLayout?.message else { return }
            self.host?.cellReact(m, from: self.react)
        }
        react.alphaValue = 0
    }

    /// Returns the part, creating it (below the bubble, or above it) on first use.
    private func part<V: NSView>(_ existing: V?, above: Bool = false, make: () -> V) -> V {
        if let existing { return existing }
        let v = make()
        addSubview(v, positioned: above ? .above : .below, relativeTo: block)
        return v
    }

    private func makeBadge() -> ThreadBadgeView {
        let b = ThreadBadgeView()
        b.onClick = { [weak self, weak b] in
            guard let self, let b, let m = self.bubbleLayout?.message else { return }
            self.host?.cellShowReactions(m, from: b)
        }
        return b
    }

    private func makeLink(retry: Bool) -> ThreadLinkButton {
        let l = ThreadLinkButton()
        l.onClick = { [weak self] in
            guard let self, let m = self.bubbleLayout?.message else { return }
            if retry { self.host?.cellRetry(m) } else { self.host?.cellDelete(m) }
        }
        return l
    }

    private func makeFailed() -> ThreadFailedNoteView {
        let f = ThreadFailedNoteView()
        f.text.menuProvider = { [weak self] in self?.contextMenu() }
        return f
    }

    func configure(_ item: ThreadItemLayout, host: ThreadCellHost) {
        let same = item == self.item && host === self.host
        super.configure(item, host: host)
        guard !same, let b = bubbleLayout else { return }
        token &+= 1
        for t in tasks { t.cancel() }
        tasks.removeAll()
        toolTip = b.tooltip
        forceReactButton = false

        if let key = b.avatarKey {
            let v = part(avatar) { ThreadAvatarView() }
            avatar = v
            v.isHidden = false
            let scale = window?.backingScaleFactor ?? 2
            let cached = host.cellMedia.cachedAvatar(key, diameter: ThreadMetrics.avatar, scale: scale)
            v.set(key: key, image: cached)
            if cached == nil { loadAvatar(key, scale: scale) }
        } else {
            avatar?.isHidden = true
        }

        if let s = b.senderName {
            let v = part(sender) { ThreadTextLabel() }
            sender = v
            v.isHidden = false
            v.set(s.text)
        } else {
            sender?.isHidden = true
        }

        if let q = b.quote {
            let v = part(quote) { ThreadQuoteView() }
            quote = v
            v.isHidden = false
            v.set(q)
        } else {
            quote?.isHidden = true
        }

        while tiles.count < b.attachments.count {
            let t = ThreadAttachmentTile()
            tiles.append(t)
            addSubview(t, positioned: .below, relativeTo: block)
        }
        for (i, tile) in tiles.enumerated() {
            guard i < b.attachments.count else {
                tile.isHidden = true
                continue
            }
            let a = b.attachments[i]
            tile.isHidden = false
            tile.set(a)
            tile.onOpen = { [weak self] in
                guard let self, let m = self.bubbleLayout?.message else { return }
                self.host?.cellOpen(m, a.attachment)
            }
            tile.onRetry = { [weak self, weak tile] in
                guard let self, let tile else { return }
                self.loadThumbnail(tile, b.message, a, force: true)
            }
            if case .visual = a.style { loadThumbnail(tile, b.message, a, force: false) }
        }

        block.isHidden = b.textBlock == nil
        block.fromMe = b.fromMe
        block.tail = b.flags.tail
        block.color = b.bubble == nil ? .clear : ThreadPalette.bubble(fromMe: b.fromMe, rcs: b.message.isRCS)
        block.alphaValue = b.dimmed ? 0.7 : 1
        text.set(b.text, linkColor: b.fromMe && !b.jumbo ? .white : ThreadPalette.blue)

        if let bd = b.badge {
            let v = part(badge, above: true) { makeBadge() }
            badge = v
            v.isHidden = false
            v.set(bd)
        } else {
            badge?.isHidden = true
        }

        if let f = b.failed {
            let v = part(failed) { makeFailed() }
            failed = v
            v.isHidden = false
            v.set(f)
        } else {
            failed?.isHidden = true
        }
        if let l = b.links {
            let a = part(tryAgain) { makeLink(retry: true) }
            let d = part(deleteLink) { makeLink(retry: false) }
            tryAgain = a
            deleteLink = d
            a.isHidden = false
            d.isHidden = false
            a.set(l.tryAgain)
            d.set(l.delete)
        } else {
            tryAgain?.isHidden = true
            deleteLink?.isHidden = true
        }
        if let n = b.note {
            let v = part(note) { ThreadTextLabel() }
            note = v
            v.isHidden = false
            v.set(n.text)
        } else {
            note?.isHidden = true
        }
        if let st = b.status {
            let v = part(status) { ThreadTextLabel() }
            status = v
            v.isHidden = false
            v.set(st.text)
        } else {
            status?.isHidden = true
        }
        react.isHidden = b.reactButton == nil
        updateReactVisibility()
        needsLayout = true
    }

    private func loadAvatar(_ key: AvatarKey, scale: CGFloat) {
        let t = token
        let media = host?.cellMedia
        tasks.append(Task { [weak self] in
            guard let media else { return }
            let img = await media.avatar(key, diameter: ThreadMetrics.avatar, scale: scale)
            guard let self, self.token == t, !Task.isCancelled else { return }
            self.avatar?.setImage(img)
        })
    }

    private func loadThumbnail(_ tile: ThreadAttachmentTile, _ m: Message, _ a: ThreadAttachmentLayout, force: Bool) {
        guard let media = host?.cellMedia else { return }
        let scale = window?.backingScaleFactor ?? 2
        let px = Int(ceil(max(a.frame.width, a.frame.height) * scale))
        if !force, let img = media.cachedThumbnail(m, a.attachment, maxPixel: px) {
            tile.setImage(img)
            return
        }
        tile.setLoading()
        let t = token
        tasks.append(Task { [weak self, weak tile] in
            let outcome: Result<CGImage?, Error>
            do { outcome = .success(try await media.thumbnail(m, a.attachment, maxPixel: px)) }
            catch { outcome = .failure(error) }
            guard let self, let tile, self.token == t, !Task.isCancelled else { return }
            switch outcome {
            case .success(let img?): tile.setImage(img)
            case .success(nil): tile.setNoPreview()
            case .failure(let e): tile.setFailed(e.localizedDescription)
            }
        })
    }

    private func place(_ r: CGRect, fromMe: Bool) -> CGRect {
        fromMe ? CGRect(x: bounds.width - r.maxX, y: r.minY, width: r.width, height: r.height) : r
    }

    override func layout() {
        super.layout()
        guard let b = bubbleLayout else { return }
        let me = b.fromMe
        if let r = b.avatar { avatar?.frame = place(r, fromMe: me) }
        if let s = b.senderName {
            sender?.frame = place(s.frame, fromMe: me).insetBy(dx: s.textOrigin.x, dy: 0)
        }
        if let q = b.quote { quote?.frame = place(q.frame, fromMe: me) }
        for (i, a) in b.attachments.enumerated() where i < tiles.count {
            tiles[i].frame = place(a.frame, fromMe: me)
        }
        if let r = b.textBlock {
            block.frame = place(r, fromMe: me)
            text.frame = b.textRel
        }
        if let bd = b.badge { badge?.frame = place(bd.frame, fromMe: me) }
        if let f = b.failed { failed?.frame = place(f.frame, fromMe: me) }
        if let l = b.links {
            let r = place(l.frame, fromMe: me)
            tryAgain?.frame = l.tryAgainRel.offsetBy(dx: r.minX, dy: r.minY)
            deleteLink?.frame = l.deleteRel.offsetBy(dx: r.minX, dy: r.minY)
        }
        if let n = b.note { note?.frame = place(n.frame, fromMe: me) }
        if let s = b.status {
            status?.frame = place(s.frame, fromMe: me).insetBy(dx: s.textOrigin.x, dy: 0)
        }
        if let r = b.reactButton { react.frame = place(r, fromMe: me) }
    }

    // MARK: Hover react button

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        updateReactVisibility()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        forceReactButton = false
        updateReactVisibility()
    }

    private func updateReactVisibility() {
        react.alphaValue = (hovering || forceReactButton) && bubbleLayout?.canReact == true ? 1 : 0
    }

    var reactButtonVisible: Bool { react.alphaValue > 0.5 && !react.isHidden }

    // MARK: Menu

    private func contextMenu() -> NSMenu? {
        guard let m = bubbleLayout?.message else { return nil }
        return host?.cellMenu(for: m)
    }

    override func menu(for event: NSEvent) -> NSMenu? { contextMenu() }

    // MARK: Audit

    private func shown<V: NSView>(_ v: V?) -> V? {
        guard let v, !v.isHidden else { return nil }
        return v
    }

    override var auditTexts: [(name: String, frame: CGRect, used: CGSize)] {
        var out: [(String, CGRect, CGSize)] = []
        guard let b = bubbleLayout else { return out }
        if b.text != nil, !block.isHidden { out.append(("text", text.frame, text.renderedUsedSize)) }
        if let v = shown(sender) { out.append(("sender", v.frame, v.renderedUsedSize)) }
        if let v = shown(quote) { for l in v.labels { out.append(("quote", l.frame, l.renderedUsedSize)) } }
        if let v = shown(badge) { for l in v.textLabels { out.append(("badge", l.frame, l.renderedUsedSize)) } }
        if let v = shown(failed) { out.append(("failed", v.text.frame, v.text.renderedUsedSize)) }
        if let v = shown(note) { out.append(("note", v.frame, v.renderedUsedSize)) }
        if let v = shown(status) { out.append(("status", v.frame, v.renderedUsedSize)) }
        for t in tiles where !t.isHidden { for l in t.textLabels { out.append(("tile", l.frame, l.renderedUsedSize)) } }
        return out
    }

    /// Frames of the visible blocks in cell coordinates (overlap/bounds audit).
    var auditBlocks: [(name: String, frame: CGRect)] {
        var out: [(String, CGRect)] = []
        if let v = shown(sender) { out.append(("sender", v.frame)) }
        if let v = shown(quote) { out.append(("quote", v.frame)) }
        for t in tiles where !t.isHidden { out.append(("attachment", t.frame)) }
        if !block.isHidden { out.append(("bubble", block.frame)) }
        if let v = shown(failed) { out.append(("failed", v.frame)) }
        if let a = shown(tryAgain), let d = shown(deleteLink) { out.append(("links", a.frame.union(d.frame))) }
        if let v = shown(note) { out.append(("note", v.frame)) }
        if let v = shown(status) { out.append(("status", v.frame)) }
        return out
    }

    var textBlockFrame: CGRect { block.frame }
}
