import AppKit
import Quartz
import RelayCore
import RelayUI

/// The main window: an NSSplitViewController with the sidebar (270–440 pt,
/// 320 at first) and the content pane, and a unified toolbar (New Message and
/// the unread filter over the sidebar; the title, subtitle and details button
/// over the content). Closing it only hides it; the app keeps running.
@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
    static let defaultSize = NSSize(width: 1100, height: 720)
    static let minSize = NSSize(width: 780, height: 500)
    static let sidebarMin: CGFloat = 270
    static let sidebarMax: CGFloat = 440
    static let sidebarIdeal: CGFloat = 320

    let split = NSSplitViewController()
    let sidebar: SidebarViewController
    let content = ContentViewController()
    private weak var app: AppController?
    private let autosave: Bool
    private let sidebarItem: NSSplitViewItem

    private let newMessageItemId = NSToolbarItem.Identifier("relay.newMessage")
    private let unreadItemId = NSToolbarItem.Identifier("relay.unreadOnly")
    private let infoItemId = NSToolbarItem.Identifier("relay.info")
    private var unreadItem: NSToolbarItem?
    private let infoButton = NSButton()

    /// What the details popover points at.
    var infoAnchor: NSView? { infoButton.window == nil ? nil : infoButton }
    var isInfoEnabled: Bool { infoButton.isEnabled }
    var unreadFilterSymbol: String { unreadOnlySymbol }
    private var unreadOnlySymbol = ""

    init(window: NSWindow, app: AppController, autosave: Bool) {
        self.app = app
        self.autosave = autosave
        sidebar = SidebarViewController(inbox: app.inboxFeed, session: app.sessionFeed, search: app.search,
                                        drafts: app.drafts, media: app.pipeline, actions: app.actions)
        sidebar.drawsSidebarMaterial = false
        sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        super.init(window: window)
        content.app = app
        sidebar.onModeChange = { [weak app] archive, unread in app?.modeChanged(showingArchive: archive, unreadOnly: unread) }

        sidebarItem.minimumThickness = Self.sidebarMin
        sidebarItem.maximumThickness = Self.sidebarMax
        sidebarItem.canCollapse = true
        sidebarItem.holdingPriority = NSLayoutConstraint.Priority(260)
        let contentItem = NSSplitViewItem(viewController: content)
        contentItem.minimumThickness = Self.minSize.width - Self.sidebarMax
        split.addSplitViewItem(sidebarItem)
        split.addSplitViewItem(contentItem)
        if autosave { split.splitView.autosaveName = "RelayMainSplit" }

        window.title = "Relay"
        window.subtitle = ""
        window.titleVisibility = .visible
        window.styleMask.insert([.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView])
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.contentMinSize = Self.minSize
        window.delegate = self
    }

    /// Lets the run loop turn (each launch step is its own short main-thread work item).
    static func turn() async {
        try? await Task.sleep(nanoseconds: 2_000_000)
    }

    /// Fills the window in a few main-loop turns, so no single step holds
    /// the main thread long: size, sidebar, content, toolbar, divider.
    /// `lap` is called after each step (the lab times them).
    func install(_ lap: (String) -> Void = { _ in }) async {
        guard let window else { return }
        let hadSavedSplit = autosave && UserDefaults.standard.object(forKey: "NSSplitView Subview Frames RelayMainSplit") != nil
        if !restoreFrame(window) {
            window.setContentSize(Self.defaultSize)
            if autosave { window.center() }
        }
        lap("window frame")
        await Self.turn()
        sidebar.loadViewIfNeeded()
        lap("sidebar")
        await Self.turn()
        content.loadViewIfNeeded()
        // At the window's size, so setting it doesn't resize the window.
        split.view.frame = NSRect(origin: .zero, size: window.contentRect(forFrameRect: window.frame).size)
        window.contentViewController = split
        lap("split view")
        await Self.turn()
        let toolbar = NSToolbar(identifier: "RelayMainToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        lap("toolbar")
        await Self.turn()
        if !hadSavedSplit {
            split.splitView.layoutSubtreeIfNeeded()
            split.splitView.setPosition(Self.sidebarIdeal, ofDividerAt: 0)
        }
        updateToolbar()
        contentChanged()
        lap("layout")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Frame autosave (production only). True when a saved frame was applied.
    private func restoreFrame(_ window: NSWindow) -> Bool {
        guard autosave else { return false }
        let restored = window.setFrameUsingName("RelayMainWindow")
        window.setFrameAutosaveName("RelayMainWindow")
        return restored
    }

    func teardown() async {
        sidebar.onModeChange = nil
        window?.delegate = nil
        window?.orderOut(nil)
        content.teardown()
        await Self.turn()
        window?.toolbar = nil
        await Self.turn()
        window?.contentViewController = nil
    }

    // MARK: Title and toolbar state

    func setTitle(_ title: String, subtitle: String) {
        guard let window else { return }
        let t = title.isEmpty ? "Relay" : title
        if window.title != t { window.title = t }
        if window.subtitle != subtitle { window.subtitle = subtitle }
    }

    /// The content pane changed: title, subtitle and the details button follow it.
    func contentChanged() {
        switch content.mode {
        case .conversation:
            if let pane = content.conversationPane, let c = pane.thread.conversation {
                setTitle(c.displayName, subtitle: "")
            }
            infoButton.isEnabled = true
        case .newMessage:
            setTitle("New Message", subtitle: content.newMessage?.subtitle ?? "")
            content.newMessage?.onSubtitleChange = { [weak self] sub in self?.setTitle("New Message", subtitle: sub) }
            infoButton.isEnabled = false
        case .placeholder, nil:
            setTitle("Relay", subtitle: "")
            infoButton.isEnabled = false
        }
    }

    func updateToolbar() {
        let on = sidebar.unreadOnly
        let symbol = on ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle"
        guard symbol != unreadOnlySymbol else { return }
        unreadOnlySymbol = symbol
        unreadItem?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: on ? "Show all conversations" : "Show unread only")
        unreadItem?.toolTip = on ? "Show all conversations (⌥⌘U)" : "Show unread only (⌥⌘U)"
    }

    // MARK: NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .flexibleSpace, newMessageItemId, unreadItemId, .sidebarTrackingSeparator, .flexibleSpace, infoItemId]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch id {
        case newMessageItemId:
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = "New Message"
            item.toolTip = "New Message (⌘N)"
            item.image = NSImage(systemSymbolName: "square.and.pencil", accessibilityDescription: "New Message")
            item.isBordered = true
            item.target = self
            item.action = #selector(newMessageClicked)
            return item
        case unreadItemId:
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = "Unread Only"
            item.isBordered = true
            item.target = self
            item.action = #selector(unreadClicked)
            unreadItem = item
            unreadOnlySymbol = ""
            updateToolbar()
            return item
        case infoItemId:
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = "Details"
            item.toolTip = "Conversation details (⌘I)"
            infoButton.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: "Details")
            infoButton.isBordered = false
            infoButton.imagePosition = .imageOnly
            infoButton.target = self
            infoButton.action = #selector(infoClicked)
            infoButton.toolTip = "Conversation details (⌘I)"
            item.view = infoButton
            return item
        default:
            return nil
        }
    }

    @objc private func newMessageClicked() { app?.startNewMessage() }
    @objc private func unreadClicked() { sidebar.unreadOnly.toggle() }
    @objc private func infoClicked() { app?.showDetails() }

    // MARK: NSWindowDelegate

    /// Keep running with the window closed so notifications still arrive.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        app?.presenter.close()
        return true
    }

    func windowDidBecomeKey(_ notification: Notification) {
        app?.alerts.windowShown()
    }

    // MARK: Quick Look (the panel asks the responder chain for a controller)

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        app?.quickLook.url != nil
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        if let panel { app?.quickLook.begin(panel) }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        if let panel { app?.quickLook.end(panel) }
    }
}
