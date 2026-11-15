import AppKit
import RelayCore

/// The sidebar root: a vertical stack laid out by frame (search field,
/// status banner, list or search results, footer). Nothing here asks the
/// window to measure; the banner measures only its own labels.
@MainActor
final class ListSidebarView: NSView {
    let material = NSVisualEffectView()
    var searchField: NSView?
    var banner: ListBannerView?
    var content: [NSView] = []
    var emptyLabel: NSTextField?
    var footer: ListFooterView?
    /// Top of the empty-state text inside the content area.
    var emptyLabelTop: CGFloat = 30
    var onBackingChange: (@MainActor () -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        material.material = .sidebar
        material.blendingMode = .behindWindow
        material.state = .followsWindowActiveState
        addSubview(material)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        onBackingChange?()
    }

    override func layout() {
        super.layout()
        let b = bounds
        material.frame = b
        let safe = safeAreaRect
        var y = safe.minY + 6
        let w = b.width
        if let s = searchField {
            let h = max(22, ceil(s.intrinsicContentSize.height))
            s.frame = NSRect(x: 10, y: y, width: max(0, w - 20), height: h)
            y += h + 6
        }
        if let banner {
            let bw = max(0, w - 20)
            let h = banner.height(forWidth: bw)
            banner.frame = NSRect(x: 10, y: y, width: bw, height: h)
            banner.isHidden = h == 0
            y += h
        }
        let footerH = ListFooterView.height
        let bottom = b.height - footerH
        footer?.frame = NSRect(x: 0, y: bottom, width: w, height: footerH)
        let contentRect = NSRect(x: 0, y: y, width: w, height: max(0, bottom - y))
        for v in content { v.frame = contentRect }
        if let label = emptyLabel {
            let lh = ListFonts.lineHeight(label.font ?? ListFonts.callout) * 2 + 2
            label.frame = NSRect(x: 16, y: contentRect.minY + emptyLabelTop, width: max(0, w - 32), height: lh)
        }
    }
}

/// The v2 sidebar: search field, status banner, conversation list (or search
/// results) and footer. Feeds in, `RelayActions` out; everything heavy
/// (diffing large lists, building search rows, avatars) happens off main.
@MainActor
public final class SidebarViewController: NSViewController, NSSearchFieldDelegate {
    private let inbox: InboxFeeding
    private let session: SessionFeeding
    private let drafts: DraftsProviding
    private let media: MediaProviding
    private let actions: RelayActions

    private let list: ListConversationList
    private let results: ListSearchResults
    private let searchField = NSSearchField()
    private let banner = ListBannerView()
    private let footer = ListFooterView()
    private let emptyLabel = NSTextField(wrappingLabelWithString: "")
    private var root: ListSidebarView?
    private var subscriptions: [FeedSubscription] = []
    private var appBannerItems: [ListBannerItem] = []
    private var composing = false

    /// Called after `showingArchive` or `unreadOnly` changes (from the footer
    /// button or a setter), with the new values.
    public var onModeChange: (@MainActor (_ showingArchive: Bool, _ unreadOnly: Bool) -> Void)?

    /// Shows the archive instead of the inbox.
    public var showingArchive = false {
        didSet {
            guard showingArchive != oldValue else { return }
            modeChanged()
        }
    }

    /// Shows only unread conversations (the pinned grid hides, v1 rule).
    public var unreadOnly = false {
        didSet {
            guard unreadOnly != oldValue else { return }
            modeChanged()
        }
    }

    /// Off by default when the sidebar sits in an NSSplitViewController
    /// sidebar item, which draws the same material behind it.
    public var drawsSidebarMaterial = true {
        didSet { root?.material.isHidden = !drawsSidebarMaterial }
    }

    public init(inbox: InboxFeeding, session: SessionFeeding, search: SearchProviding,
                drafts: DraftsProviding, media: MediaProviding, actions: RelayActions) {
        self.inbox = inbox
        self.session = session
        self.drafts = drafts
        self.media = media
        self.actions = actions
        list = ListConversationList(media: media, drafts: drafts, actions: actions)
        results = ListSearchResults(search: search, media: media)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    public override func loadView() {
        let root = ListSidebarView(frame: NSRect(x: 0, y: 0, width: 320, height: 600))
        root.material.isHidden = !drawsSidebarMaterial
        searchField.placeholderString = "Search"
        searchField.sendsSearchStringImmediately = true
        searchField.sendsWholeSearchString = false
        searchField.delegate = self
        searchField.target = self
        searchField.action = #selector(searchChanged)
        searchField.focusRingType = .default
        searchField.setAccessibilityIdentifier("ListSearchField")
        emptyLabel.font = ListFonts.callout
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.maximumNumberOfLines = 2
        emptyLabel.isSelectable = false
        emptyLabel.isHidden = true
        results.scroll.isHidden = true
        root.addSubview(searchField)
        root.addSubview(banner)
        root.addSubview(list.scroll)
        root.addSubview(results.scroll)
        root.addSubview(emptyLabel)
        root.addSubview(footer)
        root.searchField = searchField
        root.banner = banner
        root.content = [list.scroll, results.scroll]
        root.emptyLabel = emptyLabel
        root.footer = footer
        root.onBackingChange = { [weak self] in
            self?.list.backingScaleChanged()
            self?.results.backingScaleChanged()
        }
        self.root = root
        view = root

        banner.onCopy = { [weak self] s in self?.actions.copyText(s) }
        footer.onToggleArchive = { [weak self] in
            guard let self else { return }
            self.showingArchive.toggle()
        }
        list.onUserSelect = { [weak self] id in
            guard let self else { return }
            self.results.selectedConversationId = id
            self.actions.select(conversationId: id)
        }
        list.onCancelNewMessage = { [weak self] in self?.actions.cancelNewMessage() }
        list.onModelApplied = { [weak self] in self?.updateEmptyState() }
        results.onOpenHit = { [weak self] hit in
            guard let self else { return }
            self.list.setSelection(hit.conversation.id, scrollIntoView: false)
            self.actions.open(searchHit: hit)
        }
        results.onSelectConversation = { [weak self] id in
            guard let self else { return }
            self.list.setSelection(id, scrollIntoView: false)
            self.results.selectedConversationId = id
            self.actions.select(conversationId: id)
        }

        subscriptions.append(inbox.subscribe { [weak self] _ in self?.inboxChanged() })
        subscriptions.append(session.subscribe { [weak self] _ in self?.sessionChanged() })
        subscriptions.append(drafts.subscribe { [weak self] ids in self?.list.draftsChanged(ids) })
        inboxChanged()
        sessionChanged()
    }

    // MARK: Public API

    /// The conversation the sidebar shows as selected.
    public var selectedConversationId: String? { list.selectedId }

    /// Selects `id` without calling `actions.select`, scrolling its row into view if needed.
    public func setSelection(_ id: String?) {
        loadViewIfNeeded()
        list.setSelection(id)
        results.selectedConversationId = id
    }

    public var isComposing: Bool { composing }

    /// Shows or hides the "New Message" stand-in row. Turning it on also clears the search (v1 startNewMessage).
    public func setComposing(_ on: Bool) {
        loadViewIfNeeded()
        guard on != composing else { return }
        composing = on
        if on && !searchField.stringValue.isEmpty { searchText = "" }
        pushInputs()
    }

    /// ⌃Tab / ⌃⇧Tab: the next or previous conversation in the visible list, wrapping around (v1).
    public func selectAdjacent(_ offset: Int) {
        loadViewIfNeeded()
        guard let id = list.selectAdjacent(offset) else { return }
        results.selectedConversationId = id
        actions.select(conversationId: id)
    }

    /// ⌘F: focuses the search field and selects its text.
    public func focusSearch() {
        loadViewIfNeeded()
        searchField.selectText(nil)
    }

    /// The search field's text. Setting it runs the search (or clears the results).
    public var searchText: String {
        get { searchField.stringValue }
        set {
            loadViewIfNeeded()
            searchField.stringValue = newValue
            searchChanged()
        }
    }

    /// Banner entries the app owns (the hang note, the local store error), shown first.
    public func setAppBannerItems(_ items: [ListBannerItem]) {
        appBannerItems = items
        updateBanner()
    }

    /// Counters for lab scenarios and tests.
    public var debugState: ListDebugState {
        let m = list.model
        let r = list.table.selectedRow
        return ListDebugState(
            tableRows: list.table.numberOfRows, visibleConversations: m.visible.count, pinnedTiles: m.pinned.count,
            selectedId: list.selectedId, selectedRow: r, selectedRowId: m.conversationRow(at: r)?.id,
            firstVisibleId: list.firstVisibleId, appliedGeneration: m.generation, reloads: list.reloads,
            incrementalUpdates: list.incrementalUpdates, contentOnlyUpdates: list.contentOnlyUpdates,
            offMainPlans: list.offMainPlans, reconfiguredCells: list.reconfiguredCells,
            emptyText: emptyLabel.isHidden ? nil : emptyLabel.stringValue, showingSearch: !results.scroll.isHidden,
            searchRows: results.table.numberOfRows, searchTitles: results.model.titles, searchError: results.model.error,
            bannerTitles: banner.titles, footerArchiveTitle: footer.archiveTitle, footerLink: footer.linkText,
            footerHistory: footer.historyText)
    }

    /// True once the latest inputs are applied and no search is pending (lab/tests).
    public var isSettled: Bool { list.isSettled && !results.isSearching }

    // MARK: Feeds

    private func inboxChanged() {
        pushInputs()
        updateFooter()
        updateBanner()
    }

    private func sessionChanged() {
        updateFooter()
        updateBanner()
        updateEmptyState()
    }

    private func modeChanged() {
        pushInputs()
        updateFooter()
        updateEmptyState()
        onModeChange?(showingArchive, unreadOnly)
    }

    private func pushInputs() {
        guard isViewLoaded else { return }
        let s = inbox.current
        list.setInputs(ListInputs(generation: s.generation, inbox: s.inbox, archive: s.archive,
                                  showingArchive: showingArchive, unreadOnly: unreadOnly, composing: composing))
    }

    private func updateFooter() {
        guard isViewLoaded else { return }
        footer.update(showingArchive: showingArchive, archivedCount: inbox.current.archive.count, session: session.current)
    }

    private func updateBanner() {
        guard isViewLoaded else { return }
        let items = ListBannerContent.items(app: appBannerItems, inboxError: inbox.current.error,
                                            session: session.current, actions: actions)
        if banner.setItems(items) { root?.needsLayout = true }
    }

    private func updateEmptyState() {
        guard isViewLoaded else { return }
        let m = list.model
        let s = session.current
        let known = m.generation > 0 || s.configError != nil
        let searching = !results.scroll.isHidden
        let show = known && m.visible.isEmpty && !searching && list.isSettled
        if show {
            emptyLabel.stringValue = ListWording.emptyText(unreadOnly: m.unreadOnly, showingArchive: m.showingArchive,
                                                           configError: s.configError != nil)
        }
        let top = (m.composing ? ListConversationCell.rowHeight : 0) + 30
        if root?.emptyLabelTop != top {
            root?.emptyLabelTop = top
            root?.needsLayout = true
        }
        emptyLabel.isHidden = !show
    }

    // MARK: Search field

    @objc private func searchChanged() {
        let q = searchField.stringValue
        let searching = !q.isEmpty
        results.setQuery(q)
        if results.scroll.isHidden == searching {
            results.scroll.isHidden = !searching
            list.scroll.isHidden = searching
            if !searching {
                list.refreshVisibleCells()
            }
            updateEmptyState()
        }
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            // Esc clears the search and leaves the field (v1 onExitCommand).
            searchText = ""
            view.window?.makeFirstResponder(list.table)
            return true
        }
        return false
    }
}
