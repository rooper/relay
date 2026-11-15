import AppKit
import RelayCore

/// Sidebar footer: "Archived (N)" ↔ "Inbox" toggle, history progress (v1
/// HistoryProgress, text + tooltip) and the hub link dot (v1 LinkDot).
@MainActor
final class ListFooterView: NSView {
    static let height: CGFloat = 30

    let archiveButton = NSButton()
    private let separator = NSBox()
    private let historyIcon = NSImageView()
    private let historySpinner = NSProgressIndicator()
    private let historyLabel = NSTextField(labelWithString: "")
    private let linkDot = ListDotView(frame: .zero)
    private let linkLabel = NSTextField(labelWithString: "")
    var onToggleArchive: (@MainActor () -> Void)?

    private(set) var archiveTitle = ""
    private(set) var history: ListWording.History?
    private(set) var link: (ListWording.LinkColor, String) = (.yellow, "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        separator.boxType = .separator
        archiveButton.isBordered = false
        archiveButton.imagePosition = .imageLeading
        archiveButton.imageHugsTitle = true
        archiveButton.contentTintColor = .controlAccentColor
        archiveButton.target = self
        archiveButton.action = #selector(toggleArchive)
        historyIcon.image = ListFonts.symbol("pause.circle", size: 10)
        historyIcon.contentTintColor = .secondaryLabelColor
        historyIcon.imageScaling = .scaleNone
        historySpinner.style = .spinning
        historySpinner.controlSize = .mini
        historySpinner.isIndeterminate = true
        historySpinner.isDisplayedWhenStopped = false
        historyLabel.font = ListFonts.captionDigits
        historyLabel.textColor = .secondaryLabelColor
        historyLabel.isHidden = true
        historyIcon.isHidden = true
        linkLabel.font = ListFonts.caption
        linkLabel.textColor = .secondaryLabelColor
        for v in [separator, archiveButton, historyIcon, historySpinner, historyLabel, linkDot, linkLabel] as [NSView] {
            addSubview(v)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    @objc private func toggleArchive() { onToggleArchive?() }

    func update(showingArchive: Bool, archivedCount: Int, session: SessionSnapshot) {
        let title = ListWording.archiveToggle(showingArchive: showingArchive, archivedCount: archivedCount)
        if title != archiveTitle {
            archiveTitle = title
            archiveButton.attributedTitle = NSAttributedString(string: title, attributes: [
                .font: ListFonts.caption, .foregroundColor: NSColor.controlAccentColor,
            ])
            archiveButton.image = ListFonts.symbol(showingArchive ? "tray" : "archivebox", size: 10)
            archiveButton.setAccessibilityLabel(title)
            needsLayout = true
        }
        let h = ListWording.history(session)
        if h != history {
            history = h
            historyLabel.stringValue = h?.text ?? ""
            historyLabel.toolTip = h?.help
            historyIcon.toolTip = h?.help
            historyLabel.isHidden = h == nil
            historyIcon.isHidden = h?.paused != true
            if let h, !h.paused { historySpinner.startAnimation(nil) } else { historySpinner.stopAnimation(nil) }
            needsLayout = true
        }
        let l = ListWording.link(session)
        if l != link {
            link = l
            switch l.0 {
            case .green: linkDot.color = .systemGreen
            case .yellow: linkDot.color = .systemYellow
            case .red: linkDot.color = .systemRed
            }
            linkLabel.stringValue = l.1
            needsLayout = true
        }
    }

    var linkText: String { linkLabel.stringValue }
    var historyText: String? { history?.text }

    override func layout() {
        super.layout()
        let b = bounds
        separator.frame = NSRect(x: 0, y: 0, width: b.width, height: 1)
        let lh = ListFonts.lineHeight(ListFonts.caption)
        let midY = (b.height + 1) / 2
        let btn = archiveButton.intrinsicContentSize
        archiveButton.frame = NSRect(x: 10, y: round(midY - btn.height / 2), width: ceil(btn.width), height: ceil(btn.height))
        var x = b.width - 12
        let linkW = ListFonts.labelWidth(linkLabel.stringValue, ListFonts.caption)
        linkLabel.frame = NSRect(x: x - linkW, y: round(midY - lh / 2), width: linkW, height: lh)
        x -= linkW + 4
        linkDot.frame = NSRect(x: x - 7, y: round(midY - 3.5), width: 7, height: 7)
        x -= 7
        if history != nil {
            x -= 10
            let hw = ListFonts.labelWidth(historyLabel.stringValue, ListFonts.captionDigits)
            historyLabel.frame = NSRect(x: x - hw, y: round(midY - lh / 2), width: hw, height: lh)
            x -= hw + 4
            historyIcon.frame = NSRect(x: x - 12, y: round(midY - 6), width: 12, height: 12)
            historySpinner.frame = historyIcon.frame
        } else {
            historyLabel.frame = .zero
            historyIcon.frame = .zero
            historySpinner.frame = .zero
        }
    }
}
