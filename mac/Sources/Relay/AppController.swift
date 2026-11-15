import AppKit
import RelayCore
import RelayUI

/// The app: configuration, the local store, the sync engine, the feeds,
/// drafts, the popover presenter, selection and the main window. It
/// implements `RelayActions` with v1 AppModel's rules (mark-read baseline and
/// retries, optimistic actions with undo, confirmations, visible errors).
///
/// Unlike v1 there's no app-wide ObservableObject: views get feed
/// subscriptions and an actions proxy; nothing here re-renders anything.
@MainActor
final class AppController: NSObject {
    let env: AppEnvironment
    let store: LocalStore?
    let storeError: String?

    // Hub configuration (rebuilt by `reloadConfig`).
    private(set) var configError: ConfigError?
    private(set) var configSource: ConfigStore.Source?
    private(set) var api: APIClient?
    private(set) var engine: SyncEngine?
    private(set) var mediaCache: MediaCache?
    private var configGeneration = 0

    // Feeds and shared services.
    let names = FeedNames()
    let inboxFeed: InboxFeed
    let threadFeeds: ThreadFeedProvider
    let sessionFeed = SessionFeed()
    let typingFeed = TypingFeed(source: nil)
    let search: SearchProvider
    let people: PeopleProvider
    let pipeline: CommonImagePipeline
    let drafts: AppDrafts
    let alerts: AppAlerts
    let notifier: Notifier
    let pairing = PairingModel()
    private(set) lazy var actions = AppActionsProxy(self)
    private(set) lazy var presenter = ComposePopoverPresenter(actions: actions, media: pipeline)
    var contacts: GoogleContactsService { env.contacts }

    // UI.
    private(set) var windowController: MainWindowController?
    private var settingsController: SettingsWindowController?
    private var pairingSheet: NSViewController?
    var googleSignInController: GoogleSignInController?
    let quickLook = QuickLookController()

    // Selection & navigation.
    private(set) var selectedConversationId: String?
    var composing = false
    /// Just marked unread while open: don't mark it read again until the user leaves it.
    var suppressAutoRead: String?
    private(set) var showingArchive = false
    private(set) var unreadOnly = false
    /// The selected conversation as of the latest inbox snapshot (or the open thread).
    private(set) var selectedConversation: Conversation?

    // Bookkeeping (v1 AppModel).
    var markedRead: [String: String] = [:]
    var markReadFailures: [String: Int] = [:]
    var markReadInFlight: [String: String] = [:]
    var lastTypingPing: [String: Date] = [:]
    private var lastSeenState: String?
    private var appliedContactsIndex: GoogleContactsIndex?
    private(set) var lastHang: HangNote?
    /// The Dock badge text (applied to the Dock tile outside lab runs).
    private(set) var badgeLabel: String?
    var launchedAt = Date()
    private var subscriptions: [FeedSubscription] = []

    /// Throws only if image memory can't be allocated at all.
    init(env: AppEnvironment) throws {
        self.env = env
        var opened: LocalStore?
        var openError: String?
        do {
            opened = try LocalStore(path: env.storePath)
        } catch {
            openError = "Couldn't open the local message database at \(env.storePath): \(error.localizedDescription)"
        }
        store = opened
        storeError = openError
        // Without the database nothing syncs (v1): the feeds read an empty
        // in-memory store that nothing writes to, and the error stays on screen.
        let feedStore = try opened ?? LocalStore(path: nil)
        inboxFeed = InboxFeed(store: feedStore, names: names)
        threadFeeds = ThreadFeedProvider(store: feedStore, names: names)
        search = SearchProvider(store: feedStore, inbox: inboxFeed, names: names)
        people = PeopleProvider(contacts: nil, inbox: inboxFeed)
        pipeline = try CommonImagePipeline(source: nil)
        drafts = AppDrafts(defaults: env.defaults)
        alerts = AppAlerts(lab: env.lab)
        notifier = Notifier(recordOnly: DevEnv.isDevBuild || env.lab != nil, lab: env.lab)
        super.init()
        notifier.controller = self
        pairing.app = self

        subscriptions.append(inboxFeed.subscribe { [weak self] snap in self?.inboxChanged(snap) })
        subscriptions.append(sessionFeed.subscribe { [weak self] snap in self?.sessionChanged(snap) })
        subscriptions.append(contacts.subscribe { [weak self] snap in self?.contactsChanged(snap) })
        contactsChanged(contacts.current)
        reloadConfig()
    }

    /// Stops syncing and drops the window (lab teardown; the app just quits).
    func shutdown() {
        drafts.flush()
        engine?.stop()
        engine = nil
        sessionFeed.setSource(nil)
        typingFeed.setSource(nil)
        for s in subscriptions { s.cancel() }
        subscriptions = []
        presenter.close()
        settingsController?.close()
        settingsController = nil
        notifier.controller = nil
        guard let wc = windowController else { return }
        windowController = nil
        // The views go a piece per main-loop turn (a 1,600-row table and a
        // thread are a lot to free at once).
        Task { await wc.teardown() }
    }

    // MARK: Window

    /// Builds the main window's contents in `window` and reopens the last conversation.
    /// Fills the window over a few main-loop turns (see MainWindowController.install).
    @discardableResult
    func attachWindow(_ window: NSWindow, autosave: Bool, lap: (String) -> Void = { _ in }) async -> MainWindowController {
        let wc = MainWindowController(window: window, app: self, autosave: autosave)
        windowController = wc
        alerts.window = window
        await wc.install(lap)
        updateAppBanner()
        await MainWindowController.turn()
        if let last = env.defaults.string(forKey: "lastConversation"), !last.isEmpty {
            setSelection(last, updateSidebar: true)
        } else {
            showContent()
        }
        lap("restore selection")
        return wc
    }

    /// Brings the main window back (Dock click, ⌘N with it closed, a notification click).
    func showMainWindow() {
        guard let wc = windowController, env.lab == nil else { return }
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
        alerts.windowShown()
    }

    // MARK: Configuration

    func reloadConfig() {
        engine?.stop()
        engine = nil
        api = nil
        mediaCache = nil
        configGeneration += 1
        let generation = configGeneration
        switch env.loadConfig() {
        case .failure(let err):
            configError = err
            configSource = nil
        case .success(let loaded):
            if let problem = DevEnv.safetyProblem(hubURL: loaded.config.hubURL) {
                configError = .invalid(problem)
                configSource = nil
                break
            }
            configError = nil
            configSource = loaded.source
            guard let store else { break }
            let api = APIClient(config: loaded.config)
            let cache = MediaCache(api: api)
            let engine = SyncEngine(api: api, store: store)
            engine.onInserted = { [weak self] msgs in self?.handleInserted(msgs) }
            engine.onReactions = { [weak self] events in self?.handleReactions(events) }
            self.api = api
            mediaCache = cache
            self.engine = engine
            let hub = loaded.config.hubURL.absoluteString
            Task { [weak self] in
                // A different hub: the local seq means nothing there. Start clean (off main).
                let prepared = await Task.detached(priority: .userInitiated) { () -> String? in
                    do {
                        if let previous = try store.meta("hub_url"), previous != hub { try store.resetAll() }
                        try store.setMeta("hub_url", hub)
                        return nil
                    } catch {
                        return "Local database error: \(error.localizedDescription)"
                    }
                }.value
                guard let self, generation == self.configGeneration else { return }
                if let prepared { self.alerts.error(prepared) }
                engine.start()
            }
        }
        sessionFeed.setConfigError(configError?.message)
        sessionFeed.setSource(engine)
        typingFeed.setSource(engine)
        people.setContactsSource(api)
        pipeline.setSource(mediaCache.map { CommonHubMediaSource(cache: $0) })
        lastSeenState = nil
        settingsController?.model.refresh()
        if windowController != nil, selectedConversationId == nil, !composing { showContent() }
    }

    // MARK: Feeds

    private func inboxChanged(_ snap: InboxSnapshot) {
        let label = snap.unreadCount > 0 ? String(snap.unreadCount) : nil
        if label != badgeLabel {
            badgeLabel = label
            if env.lab == nil { NSApp.dockTile.badgeLabel = label }
        }
        refreshSelectedConversation()
    }

    /// Re-reads the selected conversation from the inbox (titles, menus, composer, popover).
    private func refreshSelectedConversation() {
        guard let id = selectedConversationId else {
            selectedConversation = nil
            return
        }
        let c = conversation(id: id) ?? windowController?.content.conversationPane?.thread.conversation
        guard c != selectedConversation else { return }
        selectedConversation = c
        if let c {
            windowController?.content.conversationPane?.update(conversation: c)
            presenter.update(conversation: c)
        }
    }

    /// The open thread's snapshot knows a conversation the inbox doesn't have yet.
    func paneConversationChanged(_ c: Conversation) {
        guard c.id == selectedConversationId else { return }
        if selectedConversation == nil || conversation(id: c.id) == nil {
            selectedConversation = c
        }
        presenter.update(conversation: c)
    }

    private func sessionChanged(_ s: SessionSnapshot) {
        pairing.update(session: s, hasEngine: engine != nil)
        settingsController?.model.update(session: s)
        let st = s.hub?.state
        guard st != lastSeenState else { return }
        if st == "pairing" { presentPairing() }
        if st == "connected", let sel = selectedConversationId { markReadIfNeeded(conversationId: sel) }
        if lastSeenState == "pairing" && (st == "connecting" || st == "connected") { dismissPairing() }
        lastSeenState = st
    }

    private func contactsChanged(_ s: GoogleContactsSnapshot) {
        guard s.index !== appliedContactsIndex else { return }
        appliedContactsIndex = s.index
        names.set(s.index.nameByNumberKey)
        people.setExtraContacts(s.index.relayContacts)
    }

    // MARK: Lookups

    /// From the newest inbox snapshot (names already resolved), else the open thread.
    func conversation(id: String?) -> Conversation? {
        guard let id else { return nil }
        let s = inboxFeed.current
        if let r = s.inbox.first(where: { $0.id == id }) ?? s.archive.first(where: { $0.id == id }) { return r.conversation }
        if let c = windowController?.content.conversationPane?.thread.conversation, c.id == id { return c }
        return nil
    }

    /// The list the sidebar is showing (inbox or archive, maybe unread only).
    var visibleConversations: [Conversation] {
        let s = inboxFeed.current
        let base = (showingArchive ? s.archive : s.inbox).map(\.conversation)
        return unreadOnly ? base.filter(\.unread) : base
    }

    // MARK: Selection

    /// The one place selection changes. `updateSidebar`: the change didn't
    /// come from the sidebar, so move its selection too (without a callback).
    func setSelection(_ id: String?, updateSidebar: Bool) {
        let changed = id != selectedConversationId
        if changed {
            suppressAutoRead = nil
            selectedConversationId = id
        }
        if id != nil { composing = false }
        env.defaults.set(id, forKey: "lastConversation")
        if let wc = windowController {
            wc.sidebar.setComposing(composing)
            if updateSidebar { wc.sidebar.setSelection(id) }
        }
        if changed || windowController?.content.mode != contentMode { showContent() }
        refreshSelectedConversation()
    }

    private var contentMode: ContentViewController.Mode {
        if composing { return .newMessage }
        if let id = selectedConversationId { return .conversation(id) }
        return .placeholder
    }

    /// Puts the right thing in the content pane (thread + composer, New Message, or the placeholder).
    func showContent() {
        guard let wc = windowController else { return }
        switch contentMode {
        case .conversation(let id):
            if wc.content.mode != .conversation(id) {
                presenter.close()
                wc.content.showConversation(makePane(conversationId: id))
            }
        case .newMessage:
            if wc.content.mode != .newMessage {
                presenter.close()
                let actions = self.actions
                let vc = NewMessageViewController(people: people, actions: actions, media: pipeline) { [weak self] c in
                    guard let self, let c else { return nil }
                    return self.makePane(conversationId: c.id, conversation: c, embedded: true)
                }
                wc.content.showNewMessage(vc)
            }
        case .placeholder:
            presenter.close()
            wc.content.showPlaceholder(configError: configError?.message ?? storeError)
        }
        wc.contentChanged()
    }

    /// The thread and composer for one conversation.
    func makePane(conversationId id: String, conversation: Conversation? = nil, embedded: Bool = false) -> ConversationPane {
        let pane = ConversationPane(feed: threadFeeds.threadFeed(conversationId: id), typing: typingFeed, media: pipeline,
                                    actions: actions, presenter: presenter, drafts: drafts,
                                    conversation: conversation ?? self.conversation(id: id),
                                    pasteDirectory: Self.pasteDirectory, embedded: embedded)
        if !embedded {
            pane.onTitleChange = { [weak self] t in self?.windowController?.setTitle(t.title, subtitle: t.subtitle) }
            pane.onConversation = { [weak self] c in self?.paneConversationChanged(c) }
        }
        return pane
    }

    /// Where pasted images are written before they're staged.
    static var pasteDirectory: URL {
        if let dev = DevEnv.dir { return dev.appendingPathComponent("Pasted", isDirectory: true) }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("Relay", isDirectory: true).appendingPathComponent("Pasted", isDirectory: true)
    }

    /// The pane for `conversationId` on screen (selected, or embedded in New Message).
    func pane(for conversationId: String) -> ConversationPane? {
        guard let content = windowController?.content else { return nil }
        if let p = content.conversationPane, p.conversationId == conversationId { return p }
        if let p = content.newMessage?.embeddedController as? ConversationPane, p.conversationId == conversationId { return p }
        return nil
    }

    /// Sidebar footer / menu / toolbar changed the list mode.
    func modeChanged(showingArchive: Bool, unreadOnly: Bool) {
        self.showingArchive = showingArchive
        self.unreadOnly = unreadOnly
        windowController?.updateToolbar()
    }

    func setUnreadOnly(_ on: Bool) { windowController?.sidebar.unreadOnly = on }
    func setShowingArchive(_ on: Bool) { windowController?.sidebar.showingArchive = on }

    /// New Message replaces the conversation (v1 startNewMessage: the search
    /// clears, nothing stays selected).
    func composingStarted() {
        composing = true
        suppressAutoRead = nil
        selectedConversationId = nil
        env.defaults.set(nil as String?, forKey: "lastConversation")
        windowController?.sidebar.setComposing(true)
        windowController?.sidebar.setSelection(nil)
        showContent()
        refreshSelectedConversation()
    }

    func composingEnded() {
        composing = false
        windowController?.sidebar.setComposing(false)
        showContent()
    }

    /// ⌃Tab / ⌃⇧Tab.
    func selectAdjacent(_ offset: Int) { windowController?.sidebar.selectAdjacent(offset) }

    /// After archiving/deleting the open conversation: the next row, else the previous one (v1).
    func selectNeighbor(of id: String) {
        let list = visibleConversations
        guard let i = list.firstIndex(where: { $0.id == id }) else { return }
        if i + 1 < list.count { setSelection(list[i + 1].id, updateSidebar: true) }
        else if i > 0 { setSelection(list[i - 1].id, updateSidebar: true) }
        else { setSelection(nil, updateSidebar: true) }
    }

    /// ⌘F.
    func focusSearch() {
        showMainWindow()
        windowController?.sidebar.focusSearch()
    }

    /// ⌘T: the reaction picker on the newest message.
    func reactToLatest() {
        guard selectedConversationId != nil else { return }
        windowController?.content.conversationPane?.thread.reactToLatest()
    }

    /// ⌘I and the toolbar's info button.
    func showDetails() {
        guard let c = selectedConversation, let anchor = windowController?.infoAnchor, anchor.window != nil,
              env.lab == nil else { return }
        presenter.showConversationInfo(c, relativeTo: anchor.bounds, of: anchor)
    }

    // MARK: Banner (app-owned entries)

    func noteHang(seconds: Double, file: String) {
        lastHang = HangNote(seconds: seconds, file: file, at: Date())
        updateAppBanner()
    }

    private func updateAppBanner() {
        var items: [ListBannerItem] = []
        if let hang = lastHang {
            let dir = HangWatchdog.logDir
            items.append(ListBannerItem(
                id: "hang", kind: .warning, title: "Relay froze for \(Int(hang.seconds.rounded())) seconds",
                detail: hang.file.isEmpty ? "Logged in \(dir.path)/hangs.log"
                    : "What it was doing is saved in \(dir.path)/\(hang.file). Please send that file.",
                actionTitle: "Show File", action: { [weak self] in
                    let url = hang.file.isEmpty ? dir.appendingPathComponent("hangs.log") : dir.appendingPathComponent(hang.file)
                    self?.reveal(url)
                    self?.lastHang = nil
                    self?.updateAppBanner()
                }))
        }
        if let err = storeError {
            items.append(ListBannerItem(id: "store", kind: .error, title: "Local database unavailable", detail: err))
        }
        windowController?.sidebar.setAppBannerItems(items)
    }

    /// Shows a file in Finder (recorded in lab runs).
    func reveal(_ url: URL) {
        if let lab = env.lab {
            lab.recordOpened("reveal \(url.lastPathComponent)")
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: Settings and sheets

    func showSettings() {
        if let lab = env.lab {
            lab.recordSheet("Settings")
            return
        }
        let wc = settingsController ?? SettingsWindowController(model: SettingsModel(app: self))
        settingsController = wc
        wc.model.refresh()
        wc.model.update(session: sessionFeed.current)
        NSApp.activate(ignoringOtherApps: true)
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
    }

    /// Presents `vc` as a sheet on the main window (lab: recorded and kept for the scenario).
    func presentSheet(_ vc: NSViewController) {
        if let lab = env.lab {
            lab.recordSheet(String(describing: type(of: vc)))
            labSheet = vc
            return
        }
        showMainWindow()
        guard let host = windowController?.contentViewController else { return }
        host.presentAsSheet(vc)
    }

    /// The sheet a lab run would have shown (the scenario hosts it offscreen).
    var labSheet: NSViewController?

    func presentPairing() {
        pairing.error = nil
        pairing.update(session: sessionFeed.current, hasEngine: engine != nil)
        guard pairingSheet == nil || pairingSheet?.presentingViewController == nil else { return }
        let vc = PairingSheet.controller(model: pairing)
        pairingSheet = vc
        presentSheet(vc)
    }

    func dismissPairing() {
        pairing.busy = nil
        if let vc = pairingSheet, vc.presentingViewController != nil { vc.dismiss(nil) }
        pairingSheet = nil
    }
}

struct HangNote: Equatable {
    var seconds: Double
    var file: String
    var at: Date
}
