import AppKit
import RelayCore

/// A recipient token in the To: line (v1 RecipientChip look). Click selects
/// it (filled), the × removes it.
@MainActor
final class ComposeRecipientChip: ComposeFilledView {
    static let height: CGFloat = 20
    let person: Person
    let label: NSTextField
    let remove: ComposeIconButton
    /// Natural width, measured once when the chip is made (never in layout).
    let naturalWidth: CGFloat
    var onSelect: (() -> Void)?
    var onRemove: (() -> Void)?
    var selected = false { didSet { if selected != oldValue { restyle() } } }
    private var hover = false { didSet { if hover != oldValue { restyle() } } }

    init(person: Person) {
        self.person = person
        label = ComposeStyle.label(person.label, size: 13)
        remove = ComposeIconButton(symbol: "xmark", size: 8, weight: .bold)
        let lw = min(ceil(label.fittingSize.width), 260)
        naturalWidth = 8 + lw + 3 + 12 + 6
        super.init(frame: NSRect(x: 0, y: 0, width: naturalWidth, height: Self.height))
        cornerRadius = Self.height / 2
        identifier = NSUserInterfaceItemIdentifier("compose.recipient")
        toolTip = person.name.isEmpty ? person.numberLabel : "\(person.name) · \(person.numberLabel)"
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(person.label)
        remove.target = self
        remove.action = #selector(removeClicked)
        remove.identifier = NSUserInterfaceItemIdentifier("compose.recipient.remove")
        remove.toolTip = "Remove \(person.label)"
        remove.setAccessibilityLabel("Remove \(person.label)")
        addSubview(label)
        addSubview(remove)
        restyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let lh: CGFloat = 16
        let removeX = bounds.width - 6 - 12
        label.frame = NSRect(x: 8, y: (bounds.height - lh) / 2, width: max(0, removeX - 3 - 8), height: lh)
        remove.frame = NSRect(x: removeX, y: (bounds.height - 12) / 2, width: 12, height: 12)
    }

    private func restyle() {
        let blue = ComposeStyle.blue
        fill = selected ? blue : blue.withAlphaComponent(hover ? 0.2 : 0.12)
        label.textColor = selected ? .white : blue
        remove.tint = selected ? .white : blue
        remove.alphaValue = selected || hover ? 1 : 0.55
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for t in trackingAreas { removeTrackingArea(t) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { hover = true }
    override func mouseExited(with event: NSEvent) { hover = false }
    override func mouseDown(with event: NSEvent) { onSelect?() }
    override func accessibilityPerformPress() -> Bool { onSelect?(); return true }

    @objc private func removeClicked() { onRemove?() }
}

/// The To: field's text field; reports when it takes focus.
@MainActor
final class ComposeRecipientTextField: NSTextField {
    var onFocus: (() -> Void)?

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocus?() }
        return ok
    }
}

/// "To:", the recipient chips and the text field, in a manual flow layout:
/// left to right, wrapping, the field filling the rest of its line (≥ 160 pt).
/// Takes key focus while a chip is selected so Delete can remove it.
@MainActor
final class ComposeRecipientsView: NSView {
    static let padH: CGFloat = 14
    static let padV: CGFloat = 9
    static let lineHeight: CGFloat = 22
    static let spacing: CGFloat = 4
    static let fieldMinWidth: CGFloat = 160

    let toLabel = ComposeStyle.label("To:", size: 13, color: .secondaryLabelColor)
    let field = ComposeRecipientTextField()
    private(set) var chips: [ComposeRecipientChip] = []
    private let toWidth: CGFloat
    var selectedIndex: Int? {
        didSet {
            for (i, c) in chips.enumerated() { c.selected = i == selectedIndex }
        }
    }

    var onSelectChip: ((Int) -> Void)?
    var onRemoveChip: ((Int) -> Void)?
    var onDeleteSelected: (() -> Void)?
    /// Esc or a typed character while a chip is selected: back to the field.
    var onLeaveChips: ((String?) -> Void)?

    override init(frame: NSRect) {
        toWidth = ceil(toLabel.fittingSize.width)
        super.init(frame: frame)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.placeholderString = "Name or phone number"
        field.identifier = NSUserInterfaceItemIdentifier("compose.to.field")
        field.setAccessibilityLabel("To")
        addSubview(toLabel)
        addSubview(field)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    func setRecipients(_ people: [Person]) {
        // Keep chips for people still there (their widths are already measured).
        var old: [String: ComposeRecipientChip] = [:]
        for c in chips { old[c.person.id] = c }
        var next: [ComposeRecipientChip] = []
        for p in people {
            let chip: ComposeRecipientChip
            let previous = old.removeValue(forKey: p.id)
            if let c = previous, c.person == p {
                chip = c
            } else {
                // Same person with changed details (e.g. the name resolved):
                // replace the chip, removing the old one from the view too.
                previous?.removeFromSuperview()
                chip = ComposeRecipientChip(person: p)
                addSubview(chip)
            }
            next.append(chip)
        }
        for c in old.values { c.removeFromSuperview() }
        chips = next
        for (i, c) in chips.enumerated() {
            c.onSelect = { [weak self] in self?.onSelectChip?(i) }
            c.onRemove = { [weak self] in self?.onRemoveChip?(i) }
        }
        if let s = selectedIndex, s >= chips.count { selectedIndex = nil }
        for (i, c) in chips.enumerated() { c.selected = i == selectedIndex }
        needsLayout = true
    }

    /// Frames for chips and the field at `width` (pure arithmetic on cached widths).
    private func arrange(width: CGFloat) -> (chips: [NSRect], field: NSRect, height: CGFloat) {
        let x0 = Self.padH + toWidth + 6
        let maxX = max(x0 + Self.fieldMinWidth, width - Self.padH)
        var x = x0
        var y = Self.padV
        var frames: [NSRect] = []
        for c in chips {
            let w = min(c.naturalWidth, maxX - x0)
            if x > x0 && x + w > maxX {
                x = x0
                y += Self.lineHeight + Self.spacing
            }
            frames.append(NSRect(x: x, y: y + (Self.lineHeight - ComposeRecipientChip.height) / 2,
                                 width: w, height: ComposeRecipientChip.height))
            x += w + Self.spacing
        }
        if x > x0 && x + Self.fieldMinWidth > maxX {
            x = x0
            y += Self.lineHeight + Self.spacing
        }
        let field = NSRect(x: x, y: y, width: maxX - x, height: Self.lineHeight)
        return (frames, field, y + Self.lineHeight + Self.padV)
    }

    func height(forWidth width: CGFloat) -> CGFloat { arrange(width: width).height }

    override func layout() {
        super.layout()
        let a = arrange(width: bounds.width)
        toLabel.frame = NSRect(x: Self.padH, y: Self.padV + 3, width: toWidth, height: 17)
        for (c, f) in zip(chips, a.chips) { c.frame = f }
        field.frame = a.field.insetBy(dx: 0, dy: 2)
    }

    // MARK: Chip selection keys

    override var acceptsFirstResponder: Bool { selectedIndex != nil }

    override func resignFirstResponder() -> Bool {
        selectedIndex = nil
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard let i = selectedIndex else { return super.keyDown(with: event) }
        switch event.keyCode {
        case 51, 117:   // Delete, Forward Delete
            onDeleteSelected?()
        case 53:        // Esc
            onLeaveChips?(nil)
        case 123:       // ←
            if i > 0 { selectedIndex = i - 1 }
        case 124:       // →
            if i + 1 < chips.count { selectedIndex = i + 1 } else { onLeaveChips?(nil) }
        case 48, 36, 76:
            onLeaveChips?(nil)
        default:
            let chars = event.characters ?? ""
            if !chars.isEmpty, chars.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) {
                onLeaveChips?(chars)
            } else {
                super.keyDown(with: event)
            }
        }
    }
}

/// One suggestion under the To: field: avatar, name and number.
@MainActor
final class ComposeSuggestionRow: ComposeFilledView {
    static let height: CGFloat = 38
    let avatar: ComposeAvatarView
    let name = ComposeStyle.label("", size: 13, weight: .medium)
    let number = ComposeStyle.label("", size: 11, color: .secondaryLabelColor)
    var index = 0
    var onPick: ((Int) -> Void)?
    var onHover: ((Int) -> Void)?
    private(set) var person: Person?
    var highlighted = false { didSet { if highlighted != oldValue { restyle() } } }

    init(media: MediaProviding) {
        avatar = ComposeAvatarView(media: media, diameter: 28)
        super.init(frame: .zero)
        cornerRadius = 6
        identifier = NSUserInterfaceItemIdentifier("compose.suggestion")
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        addSubview(avatar)
        addSubview(name)
        addSubview(number)
        restyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    func configure(_ p: Person, index: Int, highlighted: Bool) {
        self.index = index
        self.highlighted = highlighted
        guard p != person else { return }
        person = p
        name.stringValue = p.name.isEmpty ? "Text \(p.numberLabel)" : p.name
        number.stringValue = p.name.isEmpty ? "" : p.numberLabel
        number.isHidden = p.name.isEmpty
        setAccessibilityLabel(name.stringValue)
        avatar.set(.participant(p.asParticipant))
        needsLayout = true
    }

    override func layout() {
        super.layout()
        avatar.frame = NSRect(x: 10, y: (bounds.height - 28) / 2, width: 28, height: 28)
        let x: CGFloat = 48
        let w = max(0, bounds.width - x - 10)
        if number.isHidden {
            name.frame = NSRect(x: x, y: (bounds.height - 17) / 2, width: w, height: 17)
        } else {
            name.frame = NSRect(x: x, y: 3, width: w, height: 17)
            number.frame = NSRect(x: x, y: 20, width: w, height: 14)
        }
    }

    private func restyle() {
        fill = highlighted ? .controlAccentColor : nil
        name.textColor = highlighted ? .white : .labelColor
        number.textColor = highlighted ? NSColor.white.withAlphaComponent(0.85) : .secondaryLabelColor
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for t in trackingAreas { removeTrackingArea(t) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { onHover?(index) }
    override func mouseMoved(with event: NSEvent) { if !highlighted { onHover?(index) } }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onPick?(index) }
    }
    override func accessibilityPerformPress() -> Bool { onPick?(index); return true }
}

/// The floating suggestion list (v1 look: material, rounded 10, shadow).
@MainActor
final class ComposeSuggestionList: NSView {
    static let width: CGFloat = 340
    private let media: MediaProviding
    private let effect = NSVisualEffectView()
    private let content = ComposeLayoutView()
    private let message = NSTextField(wrappingLabelWithString: "")
    private(set) var rows: [ComposeSuggestionRow] = []
    private var count = 0
    private var messageHeight: CGFloat = 0
    var onPick: ((Int) -> Void)?
    var onHover: ((Int) -> Void)?

    init(media: MediaProviding) {
        self.media = media
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier("compose.suggestions")
        wantsLayer = true
        shadow = {
            let s = NSShadow()
            s.shadowColor = NSColor.black.withAlphaComponent(0.18)
            s.shadowBlurRadius = 12
            s.shadowOffset = NSSize(width: 0, height: -4)
            return s
        }()
        effect.material = .popover
        effect.blendingMode = .withinWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 10
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 0.5
        message.font = .systemFont(ofSize: 12)
        message.textColor = .secondaryLabelColor
        message.isSelectable = false
        addSubview(effect)
        effect.addSubview(content)
        content.addSubview(message)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsLayout = true
    }

    var preferredHeight: CGFloat {
        count == 0 ? messageHeight + 24 + 10 : CGFloat(count) * ComposeSuggestionRow.height + 10
    }

    /// `emptyText` shows when `people` is empty.
    func set(people: [Person], highlighted: Int, emptyText: String) {
        count = people.count
        while rows.count < people.count {
            let r = ComposeSuggestionRow(media: media)
            r.onPick = { [weak self] i in self?.onPick?(i) }
            r.onHover = { [weak self] i in self?.onHover?(i) }
            content.addSubview(r)
            rows.append(r)
        }
        for (i, r) in rows.enumerated() {
            if i < people.count {
                r.isHidden = false
                r.configure(people[i], index: i, highlighted: i == highlighted)
            } else {
                r.isHidden = true
            }
        }
        message.isHidden = !people.isEmpty
        if people.isEmpty, message.stringValue != emptyText {
            message.stringValue = emptyText
            message.preferredMaxLayoutWidth = Self.width - 24
            messageHeight = ceil(message.fittingSize.height)
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        effect.frame = bounds
        content.frame = effect.bounds
        ComposeStyle.resolving(self) { effect.layer?.borderColor = NSColor.separatorColor.cgColor }
        var y: CGFloat = 5
        for r in rows where !r.isHidden {
            r.frame = NSRect(x: 5, y: y, width: bounds.width - 10, height: ComposeSuggestionRow.height)
            y += ComposeSuggestionRow.height
        }
        message.frame = NSRect(x: 12, y: 17, width: bounds.width - 24, height: messageHeight)
    }
}
