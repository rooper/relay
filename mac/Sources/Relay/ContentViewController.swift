import AppKit
import RelayCore
import RelayUI

/// A view that lays out its children with a closure (frames, no Auto Layout).
final class AppLayoutView: NSView {
    var onLayout: (() -> Void)?
    /// Painted behind the children (a dynamic colour follows the appearance).
    var fill: NSColor? { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }
    override func layout() {
        super.layout()
        onLayout?()
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let fill else { return }
        fill.setFill()
        dirtyRect.fill()
    }
}

/// The right side of the window: thread + composer, New Message, or the
/// placeholder ("Select a conversation", or the configuration error).
@MainActor
final class ContentViewController: NSViewController {
    enum Mode: Equatable {
        case placeholder
        case conversation(String)
        case newMessage
    }

    private(set) var mode: Mode?
    private(set) var conversationPane: ConversationPane?
    private(set) var newMessage: NewMessageViewController?
    private(set) var placeholder: PlaceholderViewController?
    private var child: NSViewController?
    private let root = AppLayoutView()
    weak var app: AppController?

    override func loadView() {
        root.frame = NSRect(x: 0, y: 0, width: 760, height: 720)
        root.onLayout = { [weak self] in self?.layoutChild() }
        view = root
    }

    /// Below the toolbar (the window has a full-size content view).
    private func layoutChild() {
        guard let v = child?.view else { return }
        let top = max(0, root.safeAreaInsets.top)
        let f = NSRect(x: 0, y: top, width: root.bounds.width, height: max(0, root.bounds.height - top))
        if v.frame != f { v.frame = f }
    }

    func showConversation(_ pane: ConversationPane) {
        replace(with: pane)
        conversationPane = pane
        mode = .conversation(pane.conversationId)
    }

    func showNewMessage(_ vc: NewMessageViewController) {
        replace(with: vc)
        newMessage = vc
        mode = .newMessage
        vc.focusRecipients()
    }

    func showPlaceholder(configError: String?) {
        if let p = placeholder, mode == .placeholder {
            p.configError = configError
            return
        }
        let p = PlaceholderViewController()
        p.configError = configError
        p.onNewMessage = { [weak self] in self?.app?.startNewMessage() }
        p.onOpenSettings = { [weak self] in self?.app?.openSettings() }
        replace(with: p)
        placeholder = p
        mode = .placeholder
    }

    private func replace(with vc: NSViewController) {
        if let old = child {
            old.view.removeFromSuperview()
            old.removeFromParent()
        }
        conversationPane = nil
        newMessage = nil
        placeholder = nil
        loadViewIfNeeded()
        addChild(vc)
        root.addSubview(vc.view)
        child = vc
        layoutChild()
    }

    func teardown() {
        if let old = child {
            old.view.removeFromSuperview()
            old.removeFromParent()
        }
        child = nil
        conversationPane = nil
        newMessage = nil
        placeholder = nil
        mode = nil
    }
}

/// One conversation: the thread on top, a divider, and the composer at the
/// bottom at its preferred height. The composer appears once the
/// conversation is known (from the inbox or the thread's first snapshot) and
/// isn't there for read-only conversations (the thread shows the notice).
@MainActor
final class ConversationPane: NSViewController {
    let conversationId: String
    let thread: ThreadViewController
    private(set) var composer: ComposerViewController?
    private let feed: ThreadFeeding
    private let actions: RelayActions
    private let drafts: DraftsProviding
    private let pasteDirectory: URL
    private let embedded: Bool
    private var feedSub: FeedSubscription?
    private let root = AppLayoutView()
    private let divider = NSBox()
    private var conversation: Conversation?

    /// The window title and subtitle (not for the copy embedded in New Message).
    var onTitleChange: (((title: String, subtitle: String)) -> Void)? {
        didSet {
            guard let cb = onTitleChange else { thread.onTitleChange = nil; return }
            thread.onTitleChange = { t in cb(t) }
        }
    }

    /// The thread's snapshot has (new) conversation data.
    var onConversation: ((Conversation) -> Void)?

    init(feed: ThreadFeeding, typing: TypingFeeding, media: MediaProviding, actions: RelayActions,
         presenter: RelayPresenting, drafts: DraftsProviding, conversation: Conversation?,
         pasteDirectory: URL, embedded: Bool) {
        conversationId = feed.conversationId
        self.feed = feed
        self.actions = actions
        self.drafts = drafts
        self.pasteDirectory = pasteDirectory
        self.embedded = embedded
        self.conversation = conversation
        thread = ThreadViewController(feed: feed, typing: typing, media: media, actions: actions, presenter: presenter)
        super.init(nibName: nil, bundle: nil)
        feedSub = feed.subscribe { [weak self] s in
            guard let self, let c = s.conversation else { return }
            self.update(conversation: c)
            self.onConversation?(c)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        root.frame = NSRect(x: 0, y: 0, width: 760, height: 720)
        root.wantsLayer = true
        root.onLayout = { [weak self] in self?.layoutParts() }
        divider.boxType = .separator
        addChild(thread)
        root.addSubview(thread.view)
        root.addSubview(divider)
        view = root
        if let c = conversation ?? feed.current?.conversation { update(conversation: c) }
    }

    /// New conversation data: name and protocol for the composer; adds or
    /// removes the composer when read-only changes.
    func update(conversation c: Conversation) {
        guard c.id == conversationId else { return }
        conversation = c
        guard isViewLoaded else { return }
        if c.readOnly {
            if let old = composer {
                old.view.removeFromSuperview()
                old.removeFromParent()
                composer = nil
                root.needsLayout = true
            }
            return
        }
        if let composer {
            composer.update(conversation: c)
            return
        }
        let vc = ComposerViewController(mode: .conversation(c), actions: actions, drafts: drafts)
        vc.pasteDirectory = pasteDirectory
        vc.focusesOnAppear = !embedded
        vc.onPreferredHeightChange = { [weak self] _ in self?.root.needsLayout = true }
        addChild(vc)
        root.addSubview(vc.view)
        composer = vc
        // Files dropped on the thread before the composer existed.
        if let staged = pendingStage {
            pendingStage = nil
            vc.stage(staged)
        }
        root.needsLayout = true
    }

    private var pendingStage: [URL]?

    /// Files for the composer (drops on the thread); kept until the composer exists.
    func stage(_ urls: [URL]) {
        if let composer { composer.stage(urls) } else { pendingStage = (pendingStage ?? []) + urls }
    }

    private func layoutParts() {
        let b = root.bounds
        guard b.width > 0 else { return }
        var threadH = b.height
        divider.isHidden = composer == nil
        if let composer {
            let ch = min(composer.preferredHeight, b.height * 0.6)
            composer.view.frame = NSRect(x: 0, y: b.height - ch, width: b.width, height: ch)
            divider.frame = NSRect(x: 0, y: b.height - ch - 1, width: b.width, height: 1)
            threadH = max(0, b.height - ch - 1)
        }
        let tf = NSRect(x: 0, y: 0, width: b.width, height: threadH)
        if thread.view.frame != tf { thread.view.frame = tf }
    }
}

/// "Select a conversation" with a New Message link, or the hub configuration
/// error with Open Settings (v1 ContentView.placeholder).
@MainActor
final class PlaceholderViewController: NSViewController {
    var configError: String? {
        didSet { if isViewLoaded, configError != oldValue { apply() } }
    }
    var onNewMessage: (() -> Void)?
    var onOpenSettings: (() -> Void)?

    private let root = AppLayoutView()
    private let icon = NSImageView()
    private let label = NSTextField(wrappingLabelWithString: "")
    private let button = NSButton(title: "", target: nil, action: nil)
    private var labelSize = NSSize.zero

    /// The text on screen (lab checks).
    var text: String { label.stringValue }
    var buttonTitle: String { button.title }

    override func loadView() {
        root.frame = NSRect(x: 0, y: 0, width: 760, height: 720)
        root.fill = .textBackgroundColor
        root.onLayout = { [weak self] in self?.layoutParts() }
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.contentTintColor = .secondaryLabelColor
        label.alignment = .center
        label.isSelectable = true
        label.font = .systemFont(ofSize: 13)
        button.target = self
        button.action = #selector(clicked)
        for v in [icon, label, button] as [NSView] { root.addSubview(v) }
        view = root
        apply()
    }

    private func apply() {
        if let err = configError {
            icon.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 40, weight: .regular))
            label.stringValue = err
            label.textColor = .labelColor
            button.title = "Open Settings"
            button.bezelStyle = .push
            button.isBordered = true
            button.contentTintColor = nil
            button.toolTip = nil
        } else {
            icon.image = NSImage(systemSymbolName: "bubble.left.and.bubble.right", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 44, weight: .regular))
            label.stringValue = "Select a conversation"
            label.textColor = .secondaryLabelColor
            button.title = "New Message"
            button.isBordered = false
            button.contentTintColor = .linkColor
            button.toolTip = "⌘N"
        }
        label.preferredMaxLayoutWidth = 360
        let fit = label.sizeThatFits(NSSize(width: 360, height: 400))
        labelSize = NSSize(width: 360, height: ceil(fit.height))
        button.sizeToFit()
        root.needsLayout = true
    }

    private func layoutParts() {
        let b = root.bounds
        let iconH: CGFloat = 52
        let bs = button.frame.size
        let total = iconH + 12 + labelSize.height + 12 + bs.height
        var y = (b.height - total) / 2
        icon.frame = NSRect(x: (b.width - iconH) / 2, y: y, width: iconH, height: iconH)
        y += iconH + 12
        let lw = min(labelSize.width, max(0, b.width - 40))
        label.frame = NSRect(x: (b.width - lw) / 2, y: y, width: lw, height: labelSize.height)
        y += labelSize.height + 12
        button.frame = NSRect(x: (b.width - bs.width) / 2, y: y, width: bs.width, height: bs.height)
    }

    @objc private func clicked() {
        if configError != nil { onOpenSettings?() } else { onNewMessage?() }
    }
}
