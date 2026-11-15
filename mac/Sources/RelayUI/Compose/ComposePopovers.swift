import AppKit
import RelayCore

// MARK: - Presenter

/// The shared popovers (RelayPresenting): the reaction picker, who reacted,
/// and conversation details. Each is an NSPopover (`.transient`) around a
/// public content controller that tests can host without a popover.
@MainActor
public final class ComposePopoverPresenter: NSObject, RelayPresenting, NSPopoverDelegate {
    private let actions: RelayActions
    private let media: MediaProviding
    /// The popover on screen, if any (one at a time).
    public private(set) var popover: NSPopover?
    private weak var infoController: ComposeConversationInfoViewController?

    public init(actions: RelayActions, media: MediaProviding) {
        self.actions = actions
        self.media = media
        super.init()
    }

    public func showReactionPicker(current: String?, relativeTo rect: NSRect, of view: NSView,
                                   preferredEdge: NSRectEdge, onPick: @escaping @MainActor (String) -> Void) {
        let vc = makeReactionPicker(current: current) { [weak self] emoji in
            self?.close()
            onPick(emoji)
        }
        present(vc, relativeTo: rect, of: view, preferredEdge: preferredEdge)
    }

    public func showReactionDetails(_ reactions: [Reaction], in conversation: Conversation,
                                    relativeTo rect: NSRect, of view: NSView) {
        present(makeReactionDetails(reactions, in: conversation), relativeTo: rect, of: view, preferredEdge: .maxY)
    }

    public func showConversationInfo(_ conversation: Conversation, relativeTo rect: NSRect, of view: NSView) {
        let vc = makeConversationInfo(conversation)
        infoController = vc
        present(vc, relativeTo: rect, of: view, preferredEdge: .minY)
    }

    /// Refreshes an open details popover after the conversation changed (pin, mute, people).
    public func update(conversation: Conversation) {
        guard let info = infoController, info.conversation.id == conversation.id else { return }
        info.update(conversation: conversation)
        popover?.contentSize = info.preferredContentSize
    }

    public func close() {
        popover?.close()
        popover = nil
    }

    // Content controllers (no popover): the lab and tests host these directly.

    public func makeReactionPicker(current: String?, onPick: @escaping @MainActor (String) -> Void) -> ComposeTapbackPickerViewController {
        ComposeTapbackPickerViewController(current: current, onPick: onPick)
    }

    public func makeReactionDetails(_ reactions: [Reaction], in conversation: Conversation) -> ComposeReactionDetailsViewController {
        ComposeReactionDetailsViewController(reactions: reactions, conversation: conversation)
    }

    public func makeConversationInfo(_ conversation: Conversation) -> ComposeConversationInfoViewController {
        ComposeConversationInfoViewController(conversation: conversation, actions: actions, media: media)
    }

    /// The configured (not shown) popover for a content controller.
    func makePopover(_ content: NSViewController) -> NSPopover {
        let p = NSPopover()
        p.behavior = .transient
        p.animates = true
        p.contentViewController = content
        p.contentSize = content.preferredContentSize
        p.delegate = self
        return p
    }

    private func present(_ content: NSViewController, relativeTo rect: NSRect, of view: NSView, preferredEdge: NSRectEdge) {
        close()
        // NSPopover throws for a view outside a window; there's nothing to anchor to then.
        guard view.window != nil else { return }
        let p = makePopover(content)
        popover = p
        p.show(relativeTo: rect, of: view, preferredEdge: preferredEdge)
    }

    public func popoverDidClose(_ notification: Notification) {
        if (notification.object as? NSPopover) === popover { popover = nil }
    }
}

// MARK: - Tapback picker

/// 7 tapbacks + "＋" for any emoji (v1 TapbackPicker). Your current reaction
/// is highlighted; picking it again removes it (the app toggles).
@MainActor
public final class ComposeTapbackPickerViewController: NSViewController, NSTextFieldDelegate {
    public let current: String?
    private let onPick: @MainActor (String) -> Void
    /// Custom mode opens the system emoji viewer (v1). The lab turns this off.
    public var opensCharacterPalette = true
    public private(set) var isCustom = false
    /// The tapback buttons, in `Tapbacks.all` order, then "＋".
    public private(set) var buttons: [NSControl] = []
    /// Custom mode's text field ("Type or pick any emoji").
    public let customField = NSTextField()
    private let customCaption = ComposeStyle.label("The emoji viewer opened too. Pick one there or type it.",
                                                   size: 11, color: .secondaryLabelColor)
    private let root = ComposeLayoutView()
    private let divider = NSBox()
    private var picked = false
    private let startCustom: Bool

    static let pad: CGFloat = 6
    static let cell: CGFloat = 36
    static let plusCell: CGFloat = 32
    static let spacing: CGFloat = 2

    public init(current: String?, startCustom: Bool = false, onPick: @escaping @MainActor (String) -> Void) {
        self.current = current
        self.onPick = onPick
        self.startCustom = startCustom
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    public override func loadView() {
        view = root
        for e in Tapbacks.all {
            let b = ComposeTapbackButton(emoji: e, isCurrent: e == current)
            b.target = self
            b.action = #selector(tapbackClicked(_:))
            b.toolTip = e == current ? "Remove your \(e)" : "React \(e)"
            b.setAccessibilityLabel(b.toolTip)
            buttons.append(b)
            root.addSubview(b)
        }
        divider.boxType = .separator
        root.addSubview(divider)
        let plus = ComposeTapbackButton(emoji: "＋", isCurrent: false)
        plus.isPlus = true
        plus.target = self
        plus.action = #selector(plusClicked)
        plus.toolTip = "Any emoji"
        plus.setAccessibilityLabel("Any emoji")
        plus.identifier = NSUserInterfaceItemIdentifier("compose.tapback.plus")
        buttons.append(plus)
        root.addSubview(plus)

        customField.placeholderString = "Type or pick any emoji"
        customField.bezelStyle = .roundedBezel
        customField.font = .systemFont(ofSize: 13)
        customField.delegate = self
        customField.target = self
        customField.action = #selector(customSubmitted)
        customField.identifier = NSUserInterfaceItemIdentifier("compose.tapback.custom")
        root.addSubview(customField)
        root.addSubview(customCaption)
        layoutQuick()
        if startCustom { showCustom() }
    }

    public override func viewDidAppear() {
        super.viewDidAppear()
        if isCustom { focusCustom() }
    }

    private func layoutQuick() {
        isCustom = false
        customField.isHidden = true
        customCaption.isHidden = true
        var x = Self.pad
        let h = Self.pad * 2 + Self.cell
        for (i, b) in buttons.enumerated() {
            b.isHidden = false
            if i == Tapbacks.all.count {
                divider.frame = NSRect(x: x + 4, y: (h - 26) / 2, width: 1, height: 26)
                x += 4 + 1 + 4 + Self.spacing
                b.frame = NSRect(x: x, y: (h - Self.plusCell) / 2, width: Self.plusCell, height: Self.plusCell)
                x += Self.plusCell
            } else {
                b.frame = NSRect(x: x, y: Self.pad, width: Self.cell, height: Self.cell)
                x += Self.cell + Self.spacing
            }
        }
        divider.isHidden = false
        let size = NSSize(width: x + Self.pad, height: h)
        root.frame.size = size
        preferredContentSize = size
    }

    /// Switches to the any-emoji field (v1 "＋").
    public func showCustom() {
        guard !isCustom else { return }
        isCustom = true
        for b in buttons { b.isHidden = true }
        divider.isHidden = true
        customField.isHidden = false
        customCaption.isHidden = false
        let capW = ceil(customCaption.fittingSize.width)
        let w = max(220, capW)
        customField.frame = NSRect(x: 10, y: 10, width: 220, height: 22)
        customCaption.frame = NSRect(x: 10, y: 10 + 22 + 6, width: capW, height: 14)
        let size = NSSize(width: 10 + w + 10, height: 10 + 22 + 6 + 14 + 10)
        root.frame.size = size
        preferredContentSize = size
        if view.window != nil { focusCustom() }
    }

    private func focusCustom() {
        view.window?.makeFirstResponder(customField)
        guard opensCharacterPalette else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, self.isCustom, self.view.window != nil else { return }
            NSApp.orderFrontCharacterPalette(nil)
        }
    }

    private func pick(_ e: String) {
        guard !picked else { return }
        picked = true
        onPick(e)
    }

    @objc private func tapbackClicked(_ sender: NSControl) {
        guard let b = sender as? ComposeTapbackButton else { return }
        pick(b.emoji)
    }

    @objc private func plusClicked() { showCustom() }

    @objc private func customSubmitted() {
        if let e = Self.firstEmoji(customField.stringValue) { pick(e) }
    }

    public func controlTextDidChange(_ obj: Notification) {
        if let e = Self.firstEmoji(customField.stringValue) { pick(e) }
    }

    /// The first emoji in a string, or nil if there isn't one (v1).
    public nonisolated static func firstEmoji(_ s: String) -> String? {
        for ch in s {
            let scalars = ch.unicodeScalars
            if scalars.contains(where: { $0.properties.isEmojiPresentation })
                || (scalars.count > 1 && scalars.first?.properties.isEmoji == true) {
                return String(ch)
            }
        }
        return nil
    }
}

/// A round tapback button: the emoji centred, a tinted circle for your
/// current reaction, a soft circle on hover. A plain NSControl (custom draw).
@MainActor
final class ComposeTapbackButton: NSControl {
    let emoji: String
    let isCurrent: Bool
    var isPlus = false { didSet { needsDisplay = true } }
    private var hover = false { didSet { if hover != oldValue { needsDisplay = true } } }
    private var pressed = false { didSet { if pressed != oldValue { needsDisplay = true } } }

    init(emoji: String, isCurrent: Bool) {
        self.emoji = emoji
        self.isCurrent = isCurrent
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier("compose.tapback")
        setAccessibilityElement(true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override func draw(_ dirtyRect: NSRect) {
        let circle = NSBezierPath(ovalIn: bounds.insetBy(dx: 0.5, dy: 0.5))
        if isPlus {
            (hover || pressed ? ComposeStyle.chipFillStrong : ComposeStyle.chipFill).setFill()
            circle.fill()
        } else if isCurrent {
            ComposeStyle.blue.withAlphaComponent(pressed ? 0.4 : 0.28).setFill()
            circle.fill()
        } else if hover || pressed {
            (pressed ? ComposeStyle.chipFillStrong : ComposeStyle.chipFill).setFill()
            circle.fill()
        }
        let font = isPlus ? NSFont.systemFont(ofSize: 16, weight: .semibold) : NSFont.systemFont(ofSize: 24)
        let s = NSAttributedString(string: emoji, attributes: [.font: font, .foregroundColor: NSColor.labelColor])
        let size = s.size()
        s.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for t in trackingAreas { removeTrackingArea(t) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) { hover = true }
    override func mouseExited(with event: NSEvent) { hover = false }
    override func mouseDown(with event: NSEvent) { pressed = true }

    override func mouseDragged(with event: NSEvent) {
        pressed = bounds.contains(convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        if inside { performClick(nil) }
    }

    override func performClick(_ sender: Any?) {
        guard let action else { return }
        NSApp.sendAction(action, to: target, from: self)
    }

    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityPerformPress() -> Bool {
        performClick(nil)
        return true
    }
}

// MARK: - Reaction details

/// Who reacted with what (v1 ReactionNames).
public enum ComposeReactionNames {
    public static func names(_ r: Reaction, in c: Conversation) -> String {
        let me = c.participants.first(where: \.isMe)?.id
        var names: [String] = r.participantIds.filter { $0 != me }.map { id in
            c.participant(id: id)?.displayName ?? "Someone"
        }
        if r.fromMe { names.insert("You", at: 0) }
        if names.isEmpty { names = ["\(r.participantIds.count)"] }
        return names.joined(separator: ", ")
    }

    /// Tooltip text: "❤️ Ann, Ben   😂 You".
    public static func summary(_ reactions: [Reaction], in c: Conversation) -> String {
        reactions.map { "\($0.emoji) \(names($0, in: c))" }.joined(separator: "   ")
    }
}

/// The reaction details popover content: one row per emoji with the names.
@MainActor
public final class ComposeReactionDetailsViewController: NSViewController {
    public let reactions: [Reaction]
    public let conversation: Conversation
    static let maxTextWidth: CGFloat = 280
    static let maxHeight: CGFloat = 420
    /// The rows' text ("names"), in order (tests).
    public private(set) var rowTexts: [String] = []

    public init(reactions: [Reaction], conversation: Conversation) {
        self.reactions = reactions
        self.conversation = conversation
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    public override func loadView() {
        let doc = ComposeLayoutView()
        var y: CGFloat = 12
        var maxW: CGFloat = 180 - 24
        for r in reactions {
            let emoji = ComposeStyle.label(r.emoji, size: 20)
            let names = NSTextField(wrappingLabelWithString: ComposeReactionNames.names(r, in: conversation))
            names.font = .systemFont(ofSize: 13)
            names.isSelectable = false
            names.preferredMaxLayoutWidth = Self.maxTextWidth
            rowTexts.append(names.stringValue)
            let es = emoji.fittingSize
            let ns = names.fittingSize
            let ew = ceil(max(26, es.width))
            let nw = min(Self.maxTextWidth, ceil(ns.width))
            let nh = ceil(ns.height)
            let rowH = max(ceil(es.height), nh)
            // Baselines: the emoji's is ~4 pt lower than the 13 pt text's first line.
            emoji.frame = NSRect(x: 12, y: y, width: ew, height: ceil(es.height))
            names.frame = NSRect(x: 12 + ew + 8, y: y + 3, width: nw, height: nh)
            doc.addSubview(emoji)
            doc.addSubview(names)
            maxW = max(maxW, ew + 8 + nw)
            y += rowH + 8
        }
        let contentH = y - 8 + 12
        let size = NSSize(width: ceil(maxW + 24), height: ceil(max(contentH, 40)))
        doc.frame = NSRect(origin: .zero, size: size)
        if size.height > Self.maxHeight {
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: size.width, height: Self.maxHeight))
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.documentView = doc
            view = scroll
            preferredContentSize = scroll.frame.size
        } else {
            view = doc
            preferredContentSize = size
        }
    }
}

// MARK: - Conversation info

/// Conversation details (v1 ConversationInfo): avatar, name, protocol, the
/// people with copyable numbers, Pin / Hide Alerts and a "More" menu. The
/// people list is a fixed-row table, so a 50-person group builds only the
/// rows on screen.
@MainActor
public final class ComposeConversationInfoViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    public private(set) var conversation: Conversation
    private let actions: RelayActions
    private let media: MediaProviding
    private let root = ComposeLayoutView()
    static let width: CGFloat = 320
    static let pad: CGFloat = 16
    static let rowHeight: CGFloat = 32
    static let rowSpacing: CGFloat = 8
    static let maxListHeight: CGFloat = 320
    static let cellId = NSUserInterfaceItemIdentifier("compose.info.person")

    /// Pin/Unpin, Hide/Show Alerts, More (tests).
    public private(set) var pinButton = NSButton()
    public private(set) var muteButton = NSButton()
    public private(set) var moreButton = NSButton()
    /// The other participants, in table order.
    public private(set) var people: [Participant] = []
    /// The people table (nil for a conversation with nobody else).
    public private(set) var peopleTable: NSTableView?

    public init(conversation: Conversation, actions: RelayActions, media: MediaProviding) {
        self.conversation = conversation
        self.actions = actions
        self.media = media
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    public override func loadView() {
        view = root
        build()
    }

    public func update(conversation c: Conversation) {
        conversation = c
        if isViewLoaded { build() }
    }

    /// Fresh "More" items (v1 ConversationMenuItems via ConversationMenu).
    public func moreMenu() -> NSMenu { ConversationMenu.menu(for: conversation, actions: actions) }

    /// The copy buttons of the rows on screen (tests).
    public var visibleCopyButtons: [NSControl] {
        guard let t = peopleTable else { return [] }
        let rows = t.rows(in: t.visibleRect)
        return (rows.lowerBound..<NSMaxRange(rows)).compactMap { r in
            (t.view(atColumn: 0, row: r, makeIfNecessary: false) as? ComposeInfoPersonCell)?.copyButton
        }.filter { !$0.isHidden }
    }

    /// The number a row's copy button copies ("" when the person has none).
    static func rawNumber(_ p: Participant) -> String { p.number.isEmpty ? p.formattedNumber : p.number }

    private func build() {
        for v in root.subviews { v.removeFromSuperview() }
        peopleTable = nil
        let c = conversation
        let inner = Self.width - Self.pad * 2
        var y = Self.pad

        // Header: avatar, name (2 lines), protocol.
        let avatar = ComposeAvatarView(media: media, diameter: 40)
        avatar.frame = NSRect(x: Self.pad, y: y, width: 40, height: 40)
        avatar.set(.conversation(c))
        root.addSubview(avatar)
        let tx = Self.pad + 50
        let tw = Self.width - Self.pad - tx
        let title = NSTextField(wrappingLabelWithString: c.displayName)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.maximumNumberOfLines = 2
        title.lineBreakMode = .byWordWrapping
        title.cell?.truncatesLastVisibleLine = true
        title.preferredMaxLayoutWidth = tw
        title.isSelectable = false
        let titleH = min(ceil(title.fittingSize.height), 34)
        let sub = ComposeStyle.label(c.isRCS ? "RCS chat" : "SMS/MMS", size: 11, color: .secondaryLabelColor)
        let headerH = max(40, titleH + 2 + 14)
        let ty = y + (headerH - (titleH + 2 + 14)) / 2
        title.frame = NSRect(x: tx, y: ty, width: tw, height: titleH)
        sub.frame = NSRect(x: tx, y: ty + titleH + 2, width: tw, height: 14)
        root.addSubview(title)
        root.addSubview(sub)
        y += headerH + 12

        people = c.otherParticipants
        if c.isGroup || people.count > 1 {
            let count = ComposeStyle.label("\(people.count + 1) people", size: 11, weight: .bold, color: .secondaryLabelColor)
            count.frame = NSRect(x: Self.pad, y: y, width: inner, height: 14)
            root.addSubview(count)
            y += 14 + 12
        }

        // People: a fixed-row table that scrolls past 320 pt.
        if !people.isEmpty {
            // NSTableView rows are rowHeight + intercellSpacing tall.
            let listH = CGFloat(people.count) * (Self.rowHeight + Self.rowSpacing)
            let scrollH = min(listH, Self.maxListHeight)
            let scroll = NSScrollView(frame: NSRect(x: Self.pad, y: y, width: inner, height: scrollH))
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = listH > scrollH
            scroll.autohidesScrollers = true
            scroll.scrollerStyle = .overlay
            scroll.identifier = NSUserInterfaceItemIdentifier("compose.info.people")
            let table = NSTableView(frame: NSRect(x: 0, y: 0, width: inner, height: listH))
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("person"))
            col.width = inner
            col.resizingMask = .autoresizingMask
            table.addTableColumn(col)
            table.headerView = nil
            table.style = .plain
            table.backgroundColor = .clear
            table.usesAutomaticRowHeights = false
            table.rowHeight = Self.rowHeight
            table.intercellSpacing = NSSize(width: 0, height: Self.rowSpacing)
            table.selectionHighlightStyle = .none
            table.allowsEmptySelection = true
            table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
            table.focusRingType = .none
            table.dataSource = self
            table.delegate = self
            scroll.documentView = table
            root.addSubview(scroll)
            peopleTable = table
            table.reloadData()
            y += scrollH + 8
        }

        let divider = NSBox(frame: NSRect(x: Self.pad, y: y, width: inner, height: 1))
        divider.boxType = .separator
        root.addSubview(divider)
        y += 1 + 12

        // Pin, Hide Alerts, More (small).
        pinButton = button(c.pinned ? "Unpin" : "Pin", symbol: c.pinned ? "pin.slash" : "pin", action: #selector(pinClicked))
        muteButton = button(c.muted ? "Show Alerts" : "Hide Alerts", symbol: c.muted ? "bell" : "bell.slash", action: #selector(muteClicked))
        moreButton = button("More", symbol: "ellipsis.circle", action: #selector(moreClicked))
        pinButton.identifier = NSUserInterfaceItemIdentifier("compose.info.pin")
        muteButton.identifier = NSUserInterfaceItemIdentifier("compose.info.mute")
        moreButton.identifier = NSUserInterfaceItemIdentifier("compose.info.more")
        var bx = Self.pad
        var bh: CGFloat = 0
        for b in [pinButton, muteButton, moreButton] {
            let s = b.fittingSize
            b.frame = NSRect(x: bx, y: y, width: ceil(s.width), height: ceil(s.height))
            bx += ceil(s.width) + 8
            bh = max(bh, ceil(s.height))
            root.addSubview(b)
        }
        y += bh + Self.pad

        let size = NSSize(width: Self.width, height: ceil(y))
        root.frame = NSRect(origin: .zero, size: size)
        preferredContentSize = size
    }

    private func button(_ title: String, symbol: String, action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .push
        b.controlSize = .small
        b.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        b.image = ComposeStyle.symbol(symbol, size: 11)
        b.imagePosition = .imageLeading
        b.imageHugsTitle = true
        return b
    }

    // MARK: Table

    public func numberOfRows(in tableView: NSTableView) -> Int { people.count }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard people.indices.contains(row) else { return nil }
        let cell = (tableView.makeView(withIdentifier: Self.cellId, owner: nil) as? ComposeInfoPersonCell)
            ?? ComposeInfoPersonCell(media: media, target: self, copyAction: #selector(copyClicked(_:)),
                                     addAction: #selector(addContactClicked(_:)))
        cell.identifier = Self.cellId
        cell.configure(people[row], row: row)
        return cell
    }

    public func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    @objc private func pinClicked() { actions.togglePin(conversation) }
    @objc private func muteClicked() { actions.toggleMute(conversation) }

    @objc private func moreClicked() {
        let menu = moreMenu()
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: moreButton.bounds.height + 4), in: moreButton)
    }

    /// The "Add to Contacts…" buttons of the rows on screen (unnamed people with a number; tests).
    public var visibleAddContactButtons: [NSControl] {
        guard let t = peopleTable else { return [] }
        let rows = t.rows(in: t.visibleRect)
        return (rows.lowerBound..<NSMaxRange(rows)).compactMap { r in
            (t.view(atColumn: 0, row: r, makeIfNecessary: false) as? ComposeInfoPersonCell)?.addButton
        }.filter { !$0.isHidden }
    }

    @objc private func addContactClicked(_ sender: NSControl) {
        guard people.indices.contains(sender.tag) else { return }
        let p = people[sender.tag]
        let shown = p.formattedNumber.isEmpty ? p.number : p.formattedNumber
        guard !shown.isEmpty, p.name.isEmpty else { return }
        actions.addToContacts(number: shown, suggestedName: "")
    }

    @objc private func copyClicked(_ sender: NSControl) {
        guard people.indices.contains(sender.tag) else { return }
        let raw = Self.rawNumber(people[sender.tag])
        guard !raw.isEmpty else { return }
        actions.copyText(raw)
    }
}

/// One person in the details popover: avatar, name, number, copy button
/// (frame layout, reused by the table).
@MainActor
final class ComposeInfoPersonCell: NSTableCellView {
    let avatar: ComposeAvatarView
    let name = ComposeStyle.label("", size: 13)
    let number = ComposeStyle.label("", size: 11, color: .secondaryLabelColor)
    let copyButton: ComposeIconButton
    /// "Add to Contacts…" for someone without a name.
    let addButton: ComposeIconButton

    init(media: MediaProviding, target: AnyObject, copyAction: Selector, addAction: Selector) {
        avatar = ComposeAvatarView(media: media, diameter: 26)
        copyButton = ComposeIconButton(symbol: "doc.on.doc", size: 12, target: target, action: copyAction)
        addButton = ComposeIconButton(symbol: "person.crop.circle.badge.plus", size: 13, target: target, action: addAction)
        super.init(frame: .zero)
        copyButton.identifier = NSUserInterfaceItemIdentifier("compose.info.copy")
        addButton.identifier = NSUserInterfaceItemIdentifier("compose.info.addContact")
        addButton.toolTip = "Add to Contacts…"
        addButton.setAccessibilityLabel("Add to Contacts…")
        number.isSelectable = true
        for v in [avatar, name, number, addButton, copyButton] as [NSView] { addSubview(v) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    func configure(_ p: Participant, row: Int) {
        avatar.set(.participant(p))
        let raw = ComposeConversationInfoViewController.rawNumber(p)
        let shown = p.formattedNumber.isEmpty ? p.number : p.formattedNumber
        name.stringValue = p.name.isEmpty ? p.displayName : p.name
        number.stringValue = shown
        number.isHidden = p.name.isEmpty || shown.isEmpty
        copyButton.isHidden = raw.isEmpty
        copyButton.tag = row
        addButton.isHidden = raw.isEmpty || !p.name.isEmpty
        addButton.tag = row
        copyButton.toolTip = "Copy \(raw)"
        copyButton.setAccessibilityLabel("Copy \(raw)")
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let h = bounds.height, w = bounds.width
        avatar.frame = NSRect(x: 0, y: (h - 26) / 2, width: 26, height: 26)
        let buttons = (copyButton.isHidden ? 0 : 30) + (addButton.isHidden ? 0 : 28)
        let textW = max(0, w - 34 - CGFloat(buttons))
        if number.isHidden {
            name.frame = NSRect(x: 34, y: (h - 17) / 2, width: textW, height: 17)
        } else {
            name.frame = NSRect(x: 34, y: 0, width: textW, height: 17)
            number.frame = NSRect(x: 34, y: 17, width: textW, height: 14)
        }
        copyButton.frame = NSRect(x: w - 24, y: (h - 22) / 2, width: 22, height: 22)
        addButton.frame = NSRect(x: w - (copyButton.isHidden ? 24 : 52), y: (h - 22) / 2, width: 22, height: 22)
    }
}
