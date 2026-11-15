import AppKit
import RelayCore

/// iMessage-style pinned conversations: big avatars across the top of the
/// inbox (v1 PinnedGrid/PinnedTile). It's the first table row, the only one
/// whose height varies (with the number of pins).
@MainActor
final class ListPinnedGridCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("ListPinnedGridCell")
    static let columns = 3
    static let tileHeight: CGFloat = 74
    static let rowSpacing: CGFloat = 10
    static let columnSpacing: CGFloat = 6
    static let verticalPadding: CGFloat = 6

    static func height(count: Int) -> CGFloat {
        guard count > 0 else { return 0 }
        let rows = CGFloat((count + columns - 1) / columns)
        return rows * tileHeight + max(rows - 1, 0) * rowSpacing + verticalPadding * 2
    }

    private var tiles: [ListPinnedTileView] = []
    private(set) var rows: [ConversationRow] = []
    private(set) var selectedId: String?
    var onSelect: (@MainActor (String) -> Void)?
    var menuProvider: (@MainActor (Conversation) -> NSMenu?)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.identifier
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    var tileViews: [ListPinnedTileView] { tiles }

    func configure(rows: [ConversationRow], selectedId: String?, media: MediaProviding, scale: CGFloat) {
        let changed = rows != self.rows || selectedId != self.selectedId
        self.rows = rows
        self.selectedId = selectedId
        while tiles.count < rows.count {
            let t = ListPinnedTileView(frame: .zero)
            t.onClick = { [weak self] id in self?.onSelect?(id) }
            t.menuProvider = { [weak self] c in self?.menuProvider?(c) }
            tiles.append(t)
            addSubview(t)
        }
        while tiles.count > rows.count { tiles.removeLast().removeFromSuperview() }
        for (t, r) in zip(tiles, rows) {
            t.configure(r, selected: r.id == selectedId, media: media, scale: scale)
        }
        if changed { needsLayout = true }
    }

    override func layout() {
        super.layout()
        let cols = Self.columns
        let w = bounds.width
        let colW = max(0, (w - Self.columnSpacing * CGFloat(cols - 1)) / CGFloat(cols))
        for (i, t) in tiles.enumerated() {
            let col = i % cols
            let row = i / cols
            t.frame = NSRect(x: round(CGFloat(col) * (colW + Self.columnSpacing)),
                             y: Self.verticalPadding + CGFloat(row) * (Self.tileHeight + Self.rowSpacing),
                             width: floor(colW), height: Self.tileHeight)
        }
    }
}

/// One pinned conversation: 54 pt avatar with an accent ring when selected,
/// an unread dot, and the short name.
@MainActor
final class ListPinnedTileView: NSView {
    static let avatarSize: CGFloat = 54

    private let avatar = ListAvatarView(frame: .zero)
    private let ring = CAShapeLayer()
    private let dot = ListDotView(frame: .zero)
    private let name = NSTextField(labelWithString: "")
    private(set) var row: ConversationRow?
    private(set) var selected = false
    var onClick: (@MainActor (String) -> Void)?
    var menuProvider: (@MainActor (Conversation) -> NSMenu?)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        ring.fillColor = nil
        ring.lineWidth = 3
        layer?.addSublayer(ring)
        name.alignment = .center
        name.lineBreakMode = .byTruncatingTail
        name.maximumNumberOfLines = 1
        name.isSelectable = false
        for v in [avatar, dot, name] as [NSView] { addSubview(v) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    var displayedName: String { name.stringValue }

    func configure(_ r: ConversationRow, selected: Bool, media: MediaProviding, scale: CGFloat) {
        avatar.show(AvatarKey.conversation(r.conversation), diameter: Self.avatarSize, scale: scale, media: media)
        guard r != row || selected != self.selected else { return }
        row = r
        self.selected = selected
        let c = r.conversation
        name.stringValue = ListText.pinnedName(c, title: r.title)
        name.font = c.unread ? ListFonts.pinnedNameUnread : ListFonts.pinnedName
        name.textColor = selected ? .controlAccentColor : .labelColor
        dot.isHidden = !c.unread
        dot.color = ListPalette.blue
        dot.ring = .windowBackgroundColor
        toolTip = r.title
        setAccessibilityLabel(r.title)
        updateRingColor()
        needsLayout = true
    }

    private func updateRingColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            ring.strokeColor = selected ? NSColor.controlAccentColor.cgColor : NSColor.clear.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateRingColor()
    }

    override func layout() {
        super.layout()
        let s = Self.avatarSize
        let ax = round((bounds.width - s) / 2)
        avatar.frame = NSRect(x: ax, y: 3, width: s, height: s)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let ringRect = avatar.frame.insetBy(dx: -3.5, dy: -3.5)
        ring.frame = bounds
        ring.path = CGPath(ellipseIn: ringRect.insetBy(dx: 1.5, dy: 1.5), transform: nil)
        CATransaction.commit()
        dot.frame = NSRect(x: ax - 3, y: 1, width: 14, height: 14)
        let lh = ListFonts.lineHeight(ListFonts.pinnedNameUnread)
        name.frame = NSRect(x: 2, y: avatar.frame.maxY + 4, width: max(0, bounds.width - 4), height: lh)
    }

    override func mouseDown(with event: NSEvent) {
        if let id = row?.id { onClick?(id) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let c = row?.conversation else { return nil }
        return menuProvider?(c)
    }

    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityPerformPress() -> Bool {
        if let id = row?.id { onClick?(id) }
        return true
    }
}
