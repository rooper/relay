import AppKit
import RelayCore

// Table cells for the conversation list. Frame layout only (no Auto Layout,
// no SwiftUI); text fields get precomputed frames in `layout()`.

/// A round avatar from MediaProviding: the cached image when there is one,
/// otherwise the key's colour until the async render arrives. Reuse-safe:
/// a load only lands if the view still shows the key it was started for.
@MainActor
final class ListAvatarView: NSView {
    private(set) var key: AvatarKey?
    private var image: CGImage?
    private var placeholder: CGColor = ListPalette.fallbackAvatar.cgColor
    private var token: UInt64 = 0
    private var task: Task<Void, Never>?
    private var loadedDiameter: CGFloat = 0
    private var loadedScale: CGFloat = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var wantsUpdateLayer: Bool { true }
    override var isFlipped: Bool { true }

    var hasImage: Bool { image != nil }

    func show(_ key: AvatarKey, diameter: CGFloat, scale: CGFloat, media: MediaProviding) {
        if key == self.key, diameter == loadedDiameter, scale == loadedScale, image != nil || task != nil { return }
        self.key = key
        loadedDiameter = diameter
        loadedScale = scale
        token &+= 1
        task?.cancel()
        task = nil
        placeholder = ListPalette.avatarPlaceholder(key).cgColor
        if let cached = media.cachedAvatar(key, diameter: diameter, scale: scale) {
            image = cached
            needsDisplay = true
            return
        }
        image = nil
        needsDisplay = true
        let expected = token
        task = Task { [weak self, weak media] in
            guard let media else { return }
            let img = await media.avatar(key, diameter: diameter, scale: scale)
            guard let self, self.token == expected else { return }
            self.task = nil
            self.image = img
            self.needsDisplay = true
        }
    }

    func clear() {
        token &+= 1
        task?.cancel()
        task = nil
        key = nil
        image = nil
        needsDisplay = true
    }

    override func updateLayer() {
        guard let layer else { return }
        layer.cornerRadius = bounds.width / 2
        layer.masksToBounds = true
        layer.contentsGravity = .resizeAspectFill
        layer.contents = image
        layer.backgroundColor = image == nil ? placeholder : nil
    }
}

/// A filled circle (unread dot), optionally ringed.
@MainActor
final class ListDotView: NSView {
    var color: NSColor = .clear { didSet { if color != oldValue { needsDisplay = true } } }
    var ring: NSColor? { didSet { if ring != oldValue { needsDisplay = true } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override func draw(_ dirtyRect: NSRect) {
        if let ring {
            ring.setFill()
            NSBezierPath(ovalIn: bounds).fill()
            color.setFill()
            NSBezierPath(ovalIn: bounds.insetBy(dx: 2, dy: 2)).fill()
        } else {
            color.setFill()
            NSBezierPath(ovalIn: bounds).fill()
        }
    }
}

/// Row view: native source-list selection; the New Message stand-in is accent-filled.
@MainActor
final class ListRowView: NSTableRowView {
    var accentFill = false { didSet { if accentFill != oldValue { needsDisplay = true } } }
    /// Search results keep the subtle (unemphasized) highlight with normal text colours, like v1.
    var neverEmphasized = false

    override var isEmphasized: Bool {
        get { neverEmphasized ? false : super.isEmphasized }
        set { super.isEmphasized = neverEmphasized ? false : newValue }
    }

    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        guard accentFill else { return }
        let rect = ListRowView.highlightRect(in: bounds)
        NSColor.controlAccentColor.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8).fill()
    }

    /// Where source-list selection draws: inset from the row edges.
    static func highlightRect(in bounds: NSRect) -> NSRect {
        bounds.insetBy(dx: 10, dy: 1)
    }
}

/// Everything a conversation cell shows. Equal contents skip reconfiguring.
struct ListCellContent: Equatable {
    var row: ConversationRow
    var draft: String?
    var selected: Bool
}

/// A sidebar conversation row (v1 ConversationRow): unread dot, 40 pt avatar,
/// name (bold when unread), muted/pinned symbols, time, two-line snippet or draft.
@MainActor
final class ListConversationCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("ListConversationCell")
    static let rowHeight: CGFloat = 62
    static let avatarSize: CGFloat = 40

    private let dot = ListDotView(frame: .zero)
    private let avatar = ListAvatarView(frame: .zero)
    private let title = ListConversationCell.label(lines: 1)
    private let time = ListConversationCell.label(lines: 1)
    private let snippet = ListConversationCell.label(lines: 2)
    private let mutedIcon = NSImageView()
    private let pinIcon = NSImageView()
    private(set) var content: ListCellContent?
    private var timeWidth: CGFloat = 0

    private static let mutedImage = ListFonts.symbol("bell.slash.fill", size: 9)
    private static let pinImage = ListFonts.symbol("pin.fill", size: 9)

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.identifier
        for v in [dot, avatar, title, time, snippet, mutedIcon, pinIcon] as [NSView] { addSubview(v) }
        time.alignment = .right
        mutedIcon.image = Self.mutedImage
        mutedIcon.toolTip = "Alerts hidden"
        pinIcon.image = Self.pinImage
        for icon in [mutedIcon, pinIcon] {
            icon.imageScaling = .scaleNone
            icon.contentTintColor = .secondaryLabelColor
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    static func label(lines: Int) -> NSTextField {
        let f = lines == 1 ? NSTextField(labelWithString: "") : NSTextField(wrappingLabelWithString: "")
        f.maximumNumberOfLines = lines
        f.lineBreakMode = lines == 1 ? .byTruncatingTail : .byWordWrapping
        f.cell?.truncatesLastVisibleLine = true
        f.cell?.wraps = lines > 1
        f.isSelectable = false
        f.allowsDefaultTighteningForTruncation = false
        f.drawsBackground = false
        f.isBordered = false
        return f
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { if backgroundStyle != oldValue { applyColors() } }
    }

    private var emphasized: Bool { backgroundStyle == .emphasized }

    /// What the second line shows (snippet or "Draft: …").
    var snippetText: String { snippet.stringValue }

    func configure(_ c: ListCellContent, media: MediaProviding, scale: CGFloat) {
        avatar.show(AvatarKey.conversation(c.row.conversation), diameter: Self.avatarSize, scale: scale, media: media)
        guard c != content else { return }
        let old = content
        content = c
        let conv = c.row.conversation
        if old?.row.title != c.row.title || old?.row.conversation.unread != conv.unread {
            title.stringValue = c.row.title
            title.font = conv.unread ? ListFonts.titleUnread : ListFonts.title
        }
        if old?.row.timeLabel != c.row.timeLabel {
            time.stringValue = c.row.timeLabel
            time.font = ListFonts.time
            timeWidth = ListFonts.labelWidth(c.row.timeLabel, ListFonts.time)
        }
        mutedIcon.isHidden = !conv.muted
        pinIcon.isHidden = !conv.pinned
        applyColors()
        needsLayout = true
    }

    private func applyColors() {
        guard let c = content else { return }
        let emph = emphasized
        dot.color = c.row.conversation.unread ? (emph ? .alternateSelectedControlTextColor : ListPalette.blue) : .clear
        title.textColor = emph ? .alternateSelectedControlTextColor : .labelColor
        time.textColor = emph ? .alternateSelectedControlTextColor : .secondaryLabelColor
        let tint: NSColor = emph ? .alternateSelectedControlTextColor : .secondaryLabelColor
        mutedIcon.contentTintColor = tint
        pinIcon.contentTintColor = tint
        if let draft = c.draft, !c.selected {
            let s = NSMutableAttributedString(string: "Draft: ", attributes: [
                .font: ListFonts.snippet, .foregroundColor: NSColor.systemRed,
            ])
            s.append(NSAttributedString(string: ListText.flattened(draft), attributes: [
                .font: ListFonts.snippet, .foregroundColor: emph ? NSColor.alternateSelectedControlTextColor : NSColor.secondaryLabelColor,
            ]))
            snippet.attributedStringValue = s
        } else {
            snippet.attributedStringValue = NSAttributedString(string: ListText.flattened(c.row.snippet), attributes: [
                .font: ListFonts.snippet,
                .foregroundColor: emph ? NSColor.alternateSelectedControlTextColor.withAlphaComponent(0.85) : NSColor.secondaryLabelColor,
            ])
        }
    }

    // Metrics: NSTextField draws a label's first line from the top of its frame.
    private static let titleLine = ListFonts.lineHeight(ListFonts.titleUnread)
    private static let snippetLine = ListFonts.lineHeight(ListFonts.snippet)
    private static let timeLine = ListFonts.lineHeight(ListFonts.time)

    override func layout() {
        super.layout()
        let b = bounds
        let h = b.height
        let dotSize: CGFloat = 9
        let avatarX: CGFloat = 16
        dot.frame = NSRect(x: 3, y: round((h - dotSize) / 2), width: dotSize, height: dotSize)
        avatar.frame = NSRect(x: avatarX, y: round((h - Self.avatarSize) / 2), width: Self.avatarSize, height: Self.avatarSize)
        let textX = avatarX + Self.avatarSize + 9
        let right = b.width - 4
        let width = max(0, right - textX)
        let block = Self.titleLine + 1 + Self.snippetLine * 2
        let top = round((h - block) / 2)
        // Title and time share a baseline.
        let titleFont = title.font ?? ListFonts.title
        let timeFont = ListFonts.time
        let timeY = top + (titleFont.ascender - timeFont.ascender)
        var trailing = right
        if timeWidth > 0 {
            time.frame = NSRect(x: right - timeWidth, y: timeY, width: timeWidth, height: Self.timeLine)
            trailing = right - timeWidth - 4
        } else {
            time.frame = .zero
        }
        // Symbols centred on the title's x-height band.
        let iconMid = top + titleFont.ascender - titleFont.xHeight / 2
        for icon in [pinIcon, mutedIcon] where !icon.isHidden {
            let w: CGFloat = 12
            icon.frame = NSRect(x: trailing - w, y: round(iconMid - 6), width: w, height: 12)
            trailing -= w + 2
        }
        title.frame = NSRect(x: textX, y: top, width: max(0, trailing - textX - 2), height: Self.titleLine)
        snippet.frame = NSRect(x: textX, y: top + Self.titleLine + 1, width: width, height: Self.snippetLine * 2 + 1)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        // Keep `content` so an identical reconfigure stays a no-op; the avatar
        // view re-checks its key on the next configure.
    }
}

/// Stand-in row at the top of the list while New Message is open (v1 NewMessageRow).
@MainActor
final class ListNewMessageCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("ListNewMessageCell")

    private let circle = NSView()
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "New Message")
    let cancelButton = NSButton()
    var onCancel: (@MainActor () -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.identifier
        circle.wantsLayer = true
        circle.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.25).cgColor
        icon.image = ListFonts.symbol("square.and.pencil", size: 15, weight: .medium)
        icon.contentTintColor = .white
        icon.imageScaling = .scaleNone
        label.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        label.textColor = .white
        cancelButton.isBordered = false
        cancelButton.image = ListFonts.symbol("xmark.circle.fill", size: 13)
        cancelButton.imagePosition = .imageOnly
        cancelButton.contentTintColor = NSColor.white.withAlphaComponent(0.8)
        cancelButton.toolTip = "Cancel (Esc)"
        cancelButton.setAccessibilityLabel("Cancel New Message")
        cancelButton.target = self
        cancelButton.action = #selector(cancel)
        for v in [circle, icon, label, cancelButton] as [NSView] { addSubview(v) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    @objc private func cancel() { onCancel?() }

    override func layout() {
        super.layout()
        let h = bounds.height
        let size = ListConversationCell.avatarSize
        circle.frame = NSRect(x: 16, y: round((h - size) / 2), width: size, height: size)
        circle.layer?.cornerRadius = size / 2
        icon.frame = circle.frame
        let lh = ListFonts.lineHeight(label.font ?? ListFonts.title)
        cancelButton.frame = NSRect(x: bounds.width - 4 - 22, y: round((h - 22) / 2), width: 22, height: 22)
        label.frame = NSRect(x: circle.frame.maxX + 9, y: round((h - lh) / 2),
                             width: max(0, cancelButton.frame.minX - circle.frame.maxX - 13), height: lh)
    }
}
