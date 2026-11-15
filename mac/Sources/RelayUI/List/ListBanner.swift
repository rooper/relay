import AppKit
import RelayCore

/// One status banner entry at the top of the sidebar (v1 StatusBanner.Item).
/// The app supplies its own (the hang note, the store error) with
/// `SidebarViewController.setAppBannerItems(_:)`; the rest come from SessionFeeding.
public struct ListBannerItem {
    public enum Kind: Sendable, Equatable { case error, warning, info }

    public var id: String
    public var kind: Kind
    public var title: String
    public var detail: String
    public var actionTitle: String?
    public var action: (@MainActor () -> Void)?
    public var progress: Double?

    public init(id: String, kind: Kind, title: String, detail: String = "", actionTitle: String? = nil,
                action: (@MainActor () -> Void)? = nil, progress: Double? = nil) {
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.actionTitle = actionTitle
        self.action = action
        self.progress = progress
    }
}

extension ListBannerItem: Equatable {
    /// Compares what's shown (closures can't be compared).
    public static func == (a: ListBannerItem, b: ListBannerItem) -> Bool {
        a.id == b.id && a.kind == b.kind && a.title == b.title && a.detail == b.detail
            && a.actionTitle == b.actionTitle && a.progress == b.progress && (a.action == nil) == (b.action == nil)
    }
}

/// Every reason the app isn't fully live (v1 StatusBanner.items). Errors keep their real text.
@MainActor
enum ListBannerContent {
    static func items(app: [ListBannerItem], inboxError: String?, session s: SessionSnapshot,
                      actions: RelayActions) -> [ListBannerItem] {
        var out = app
        if let err = inboxError, !err.isEmpty {
            out.append(ListBannerItem(id: "inbox", kind: .error, title: "Local database error", detail: err))
        }
        if let cfg = s.configError {
            out.append(ListBannerItem(id: "config", kind: .error, title: "Hub not configured", detail: cfg,
                                      actionTitle: "Open Settings", action: { [weak actions] in actions?.openSettings() }))
            return out
        }
        if case .unreachable(let why) = s.link {
            out.append(ListBannerItem(id: "link", kind: .error, title: "Can't reach hub — showing saved messages", detail: why))
        } else if s.link == .connecting && s.hub == nil {
            out.append(ListBannerItem(id: "link", kind: .info, title: "Connecting to hub…"))
        }
        if let err = s.syncError {
            out.append(ListBannerItem(id: "sync", kind: .error, title: "Sync problem", detail: err,
                                      actionTitle: "Resync", action: { [weak actions] in actions?.resync() }))
        }
        // Hub status is only current while the event stream is up.
        if s.link == .live, let st = s.hub {
            switch st.state {
            case "unpaired":
                out.append(ListBannerItem(id: "pair", kind: .warning, title: "Not paired", detail: st.error,
                                          actionTitle: "Pair phone", action: { [weak actions] in actions?.openPairing() }))
            case "pairing":
                out.append(ListBannerItem(id: "pair", kind: .info, title: "Pairing — confirm on your phone",
                                          actionTitle: "Show", action: { [weak actions] in actions?.openPairing() }))
            case "connecting":
                out.append(ListBannerItem(id: "gm", kind: .info, title: "Connecting to Google Messages…", detail: st.error))
            case "error":
                out.append(ListBannerItem(id: "gm", kind: .error, title: "Google Messages error",
                                          detail: st.error.isEmpty ? "The hub reported an error without details." : st.error,
                                          actionTitle: "Pair phone", action: { [weak actions] in actions?.openPairing() }))
            case "connected":
                break
            default:
                out.append(ListBannerItem(id: "gm", kind: .warning, title: "Hub state: \(st.state)", detail: st.error))
            }
            if st.state == "connected" || st.state == "connecting" {
                if !st.browserActive {
                    out.append(ListBannerItem(id: "browser", kind: .warning, title: "Google Messages was opened in another browser",
                                              detail: st.browserInactiveReason, actionTitle: "Use Relay here",
                                              action: { [weak actions] in actions?.reclaim() }))
                }
                if !st.phoneResponding {
                    out.append(ListBannerItem(id: "phone", kind: .warning, title: "Phone not responding",
                                              detail: "Messages will send when your phone is back online."))
                }
                if st.phoneBatteryLow {
                    out.append(ListBannerItem(id: "battery", kind: .info, title: "Phone battery low"))
                }
            }
            // Progress and pauses are in the footer; only failures get a banner.
            if !st.backfill.error.isEmpty {
                out.append(ListBannerItem(id: "backfill-error", kind: .warning, title: "Couldn't load message history",
                                          detail: st.backfill.error))
            }
        }
        return out
    }
}

/// The banner stack. Heights come from measuring only its own labels at the
/// given width (cached), so it can never trigger whole-window measurement.
@MainActor
final class ListBannerView: NSView {
    private(set) var items: [ListBannerItem] = []
    private var views: [ListBannerItemView] = []
    var onCopy: (@MainActor (String) -> Void)?

    static let spacing: CGFloat = 6
    static let bottomPadding: CGFloat = 6

    override var isFlipped: Bool { true }

    /// Returns true when what's shown changed (the sidebar re-lays out).
    @discardableResult
    func setItems(_ new: [ListBannerItem]) -> Bool {
        // Closures may change even when the text doesn't: keep them current.
        if new == items {
            items = new
            for (v, item) in zip(views, new) { v.item = item }
            return false
        }
        items = new
        for v in views { v.removeFromSuperview() }
        views = new.map { item in
            let v = ListBannerItemView(item: item)
            v.onCopy = { [weak self] s in self?.onCopy?(s) }
            addSubview(v)
            return v
        }
        needsLayout = true
        return true
    }

    func height(forWidth w: CGFloat) -> CGFloat {
        guard !views.isEmpty else { return 0 }
        var h: CGFloat = 0
        for v in views { h += v.height(forWidth: w) }
        return h + CGFloat(views.count - 1) * Self.spacing + Self.bottomPadding
    }

    override func layout() {
        super.layout()
        var y: CGFloat = 0
        let w = bounds.width
        for v in views {
            let h = v.height(forWidth: w)
            v.frame = NSRect(x: 0, y: y, width: w, height: h)
            y += h + Self.spacing
        }
    }

    var titles: [String] { items.map(\.title) }
    var itemViews: [ListBannerItemView] { views }
}

@MainActor
final class ListBannerItemView: NSView {
    var item: ListBannerItem
    var onCopy: (@MainActor (String) -> Void)?
    private let icon = NSImageView()
    private let title = ListConversationCell.label(lines: 3)
    private let detail = ListConversationCell.label(lines: 6)
    private var progress: NSProgressIndicator?
    private(set) var button: NSButton?
    private var cached: (width: CGFloat, height: CGFloat)?

    static let padding: CGFloat = 8
    static let iconSize: CGFloat = 14

    init(item: ListBannerItem) {
        self.item = item
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 0.5
        let symbol: String
        switch item.kind {
        case .error: symbol = "exclamationmark.triangle.fill"
        case .warning: symbol = "exclamationmark.circle.fill"
        case .info: symbol = "info.circle.fill"
        }
        icon.image = ListFonts.symbol(symbol, size: 12)
        icon.contentTintColor = tint
        icon.imageScaling = .scaleNone
        title.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        title.textColor = .labelColor
        title.stringValue = item.title
        detail.font = NSFont.systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        detail.stringValue = item.detail
        detail.isHidden = item.detail.isEmpty
        for v in [icon, title, detail] as [NSView] { addSubview(v) }
        if let p = item.progress {
            let bar = NSProgressIndicator()
            bar.style = .bar
            bar.isIndeterminate = false
            bar.controlSize = .small
            bar.minValue = 0
            bar.maxValue = 1
            bar.doubleValue = p
            addSubview(bar)
            progress = bar
        }
        if let t = item.actionTitle, item.action != nil {
            let b = NSButton(title: t, target: self, action: #selector(runAction))
            b.controlSize = .small
            b.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
            b.bezelStyle = .push
            addSubview(b)
            button = b
        }
        toolTip = item.detail.isEmpty ? nil : item.detail
        let menu = NSMenu()
        menu.addItem(ActionMenuItem("Copy Message") { [weak self] in
            guard let self else { return }
            let i = self.item
            self.onCopy?(i.detail.isEmpty ? i.title : "\(i.title)\n\(i.detail)")
        })
        self.menu = menu
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    private var tint: NSColor {
        switch item.kind {
        case .error: return .systemRed
        case .warning: return .systemOrange
        case .info: return .systemBlue
        }
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = tint.withAlphaComponent(0.10).cgColor
            layer?.borderColor = tint.withAlphaComponent(0.25).cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    @objc private func runAction() { item.action?() }

    private static func textHeight(_ field: NSTextField, width: CGFloat, maxLines: Int) -> CGFloat {
        guard !field.stringValue.isEmpty, width > 0, let cell = field.cell else { return 0 }
        let size = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 10_000))
        let font = field.font ?? NSFont.systemFont(ofSize: 12)
        return ceil(min(size.height, ListFonts.lineHeight(font) * CGFloat(maxLines) + 2))
    }

    private struct Frames {
        var icon: NSRect
        var title: NSRect
        var detail: NSRect
        var progress: NSRect
        var button: NSRect
        var height: CGFloat
    }

    private func frames(forWidth w: CGFloat) -> Frames {
        let p = Self.padding
        let inner = max(0, w - p * 2)
        let titleX = p + Self.iconSize + 6
        let titleW = max(0, w - p - titleX)
        let titleH = max(ListFonts.lineHeight(title.font ?? NSFont.systemFont(ofSize: 12)),
                         Self.textHeight(title, width: titleW, maxLines: 3))
        var y = p
        let titleFont = title.font ?? NSFont.systemFont(ofSize: 12)
        // Icon on the title's first line (v1 aligns them on the first baseline).
        let iconRect = NSRect(x: p, y: y + round(titleFont.ascender - titleFont.capHeight / 2 - Self.iconSize / 2),
                              width: Self.iconSize, height: Self.iconSize)
        let titleRect = NSRect(x: titleX, y: y, width: titleW, height: titleH)
        y += titleH
        var detailRect = NSRect.zero
        if !item.detail.isEmpty {
            let h = Self.textHeight(detail, width: inner, maxLines: 6)
            y += 4
            detailRect = NSRect(x: p, y: y, width: inner, height: h)
            y += h
        }
        var progressRect = NSRect.zero
        if progress != nil {
            y += 4
            progressRect = NSRect(x: p, y: y, width: inner, height: 12)
            y += 12
        }
        var buttonRect = NSRect.zero
        if let b = button {
            let size = b.intrinsicContentSize
            y += 6
            buttonRect = NSRect(x: p - 1, y: y, width: ceil(size.width), height: ceil(size.height))
            y += ceil(size.height)
        }
        return Frames(icon: iconRect, title: titleRect, detail: detailRect, progress: progressRect,
                      button: buttonRect, height: ceil(y + p))
    }

    func height(forWidth w: CGFloat) -> CGFloat {
        if let c = cached, c.width == w { return c.height }
        let h = frames(forWidth: w).height
        cached = (w, h)
        return h
    }

    override func layout() {
        super.layout()
        let f = frames(forWidth: bounds.width)
        icon.frame = f.icon
        title.frame = f.title
        detail.frame = f.detail
        progress?.frame = f.progress
        button?.frame = f.button
    }

    var buttonTitle: String? { button?.title }
    var detailFrame: NSRect { detail.frame }
}
