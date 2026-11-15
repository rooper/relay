import AppKit
import RelayCore

/// Read-only view of the thread's scroll and layout state (lab scenarios and tests).
public struct ThreadDebugState: Sendable, Equatable {
    public var conversationId: String
    /// Generation of the snapshot on screen.
    public var appliedGeneration: UInt64
    /// Laid-out rows (messages, separators, info rows, "Load earlier").
    public var itemCount: Int
    public var tableRowCount: Int
    public var isAtBottom: Bool
    /// First visible message/separator row and its distance from the top of the viewport.
    public var firstVisibleRowId: String?
    public var firstVisibleRowOffset: CGFloat
    public var scrollY: CGFloat
    public var documentHeight: CGFloat
    public var viewportHeight: CGFloat
    /// A layout is running or queued, or a newer snapshot hasn't been applied yet.
    public var layoutPending: Bool
    public var flashingMessageId: String?
    public var typingVisible: Bool
    public var hasEarlierRow: Bool
    public var layoutWidth: CGFloat
    public var cachedLayouts: Int
    /// Rows laid out from scratch by the last background pass.
    public var lastMeasuredRows: Int
}

/// The message view: error strip, messages, read-only notice. Rows are laid
/// out off the main thread (ThreadLayoutEngine) and the table only applies
/// the result; scroll position is anchored by hand.
public final class ThreadViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, ThreadCellHost {
    /// Window title and subtitle ("N people" / number · RCS/SMS). Fires on change, and once when set.
    public var onTitleChange: (@MainActor ((title: String, subtitle: String)) -> Void)? {
        didSet { if let t = lastTitle { onTitleChange?(t) } }
    }

    /// The conversation as of the latest snapshot.
    public private(set) var conversation: Conversation?
    public var conversationId: String { feed.conversationId }

    private let feed: ThreadFeeding
    private let typing: TypingFeeding
    private let media: MediaProviding
    private let actions: RelayActions
    private let presenter: RelayPresenting
    private let engine = ThreadLayoutEngine()
    private lazy var mainWorker = engine.makeWorker()
    private var feedSub: FeedSubscription?
    private var typingSub: FeedSubscription?

    private let root = ThreadRootView()
    private let scrollView = NSScrollView()
    private let table = ThreadTableView()
    private let errorStrip = ThreadErrorStrip()
    private let notice = ThreadNoticeView()

    // What's on screen.
    private var snapshot: ThreadSnapshot?
    private var items: [ThreadItemLayout] = []
    private var index: [String: Int] = [:]
    private var appliedBucket = 0
    private var appliedConversationId: String?
    private var appliedGeneration: UInt64 = 0
    private var hasEarlierRow = false
    private var typingOn = false
    private var spacerHeight: CGFloat = ThreadMetrics.topPad
    private var contentHeight: CGFloat = ThreadMetrics.bottomPad
    private var lastMeasuredRows = 0

    // Layout jobs (one in flight; the newest request waits).
    private var jobRunning = false
    private var jobQueued = false
    /// Bumped when the main thread re-measures rows itself (live resize).
    private var localEdits = 0
    private var liveResizing = false
    private var lastViewport: CGSize = .zero
    private var didInitialScroll = false
    private var applying = false
    private var earlierRequested = false
    private var firstAnchorId: String?

    private var pendingHighlight: String?
    private var flashId: String?
    private var flashTask: Task<Void, Never>?
    private var didMarkRead = false
    private var newestIncomingTs: Int64?
    private var lastTitle: (title: String, subtitle: String)?

    public init(feed: ThreadFeeding, typing: TypingFeeding, media: MediaProviding,
                actions: RelayActions, presenter: RelayPresenting) {
        self.feed = feed
        self.typing = typing
        self.media = media
        self.actions = actions
        self.presenter = presenter
        super.init(nibName: nil, bundle: nil)
        typingOn = !typing.typingParticipants(in: feed.conversationId).isEmpty
        feedSub = feed.subscribe { [weak self] s in self?.received(s) }
        typingSub = typing.subscribe(conversationId: feed.conversationId) { [weak self] ids in self?.typingChanged(ids) }
        if let s = feed.current { snapshotArrived(s) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Pays the once-per-process cost of the first thread (emoji bitmaps, TextKit
    /// drawing, symbols) on a background thread. Call at launch; safe to call again.
    public static func prewarm() async {
        await Task.detached(priority: .utility) { ThreadWarmup.run() }.value
    }

    // MARK: View

    public override func loadView() {
        root.controller = self
        root.wantsLayer = true

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("thread"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .none
        table.backgroundColor = ThreadPalette.background
        table.gridStyleMask = []
        table.usesAlternatingRowBackgroundColors = false
        table.allowsTypeSelect = false
        table.allowsColumnReordering = false
        table.allowsColumnResizing = false
        table.allowsMultipleSelection = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.rowSizeStyle = .custom
        table.usesAutomaticRowHeights = false
        table.focusRingType = .none
        table.dataSource = self
        table.delegate = self

        scrollView.documentView = table
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = ThreadPalette.background
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsetsZero
        scrollView.autoresizingMask = []
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(clipBoundsChanged(_:)),
                                               name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(clipFrameChanged(_:)),
                                               name: NSView.frameDidChangeNotification, object: scrollView.contentView)

        errorStrip.isHidden = true
        notice.isHidden = true
        root.addSubview(scrollView)
        root.addSubview(errorStrip)
        root.addSubview(notice)
        root.addSubview(root.dropOverlay)
        view = root
        table.reloadData()
    }

    public override func viewDidAppear() {
        super.viewDidAppear()
        markReadIfFirstDisplay()
    }

    /// Lays out the strip, table and notice; handles viewport size changes.
    func layoutRoot() {
        let b = root.bounds
        guard b.width > 0, b.height > 0 else { return }
        let anchor = captureAnchor()
        let wasApplying = applying
        applying = true
        defer { applying = wasApplying }
        let stripH = errorStrip.height(for: snapshot?.error, width: b.width)
        errorStrip.isHidden = stripH == 0
        errorStrip.frame = CGRect(x: 0, y: 0, width: b.width, height: stripH)
        let readOnly = snapshot?.conversation?.readOnly == true
        let noticeH = readOnly ? notice.height(for: b.width) : 0
        notice.isHidden = !readOnly
        notice.frame = CGRect(x: 0, y: b.height - noticeH, width: b.width, height: noticeH)
        let frame = CGRect(x: 0, y: stripH, width: b.width, height: max(0, b.height - stripH - noticeH))
        if frame != scrollView.frame { scrollView.frame = frame }
        // The clip view is the real viewport: legacy (always-visible) scrollers take their width from it.
        let viewport = scrollView.contentView.bounds.size
        guard viewport != lastViewport else { return }
        let old = lastViewport
        lastViewport = viewport
        if items.isEmpty {
            scheduleLayout()
            return
        }
        if old.width != viewport.width {
            remeasureVisible(anchor: anchor)
            if !liveResizing { scheduleLayout() }
        }
        if updateSpacer() || old.height != viewport.height {
            tileTable()
            restore(anchor)
        }
    }

    /// Rows are laid out for the clip view's width (the table column fills it).
    private var layoutWidth: CGFloat { scrollView.contentView.bounds.width }
    private var currentBucket: Int { ThreadMetrics.bucket(layoutWidth) }

    /// The scroller appeared or went away (legacy scrollers): the viewport width changed without a resize.
    @objc private func clipFrameChanged(_ note: Notification) {
        guard isViewLoaded, scrollView.contentView.bounds.size != lastViewport else { return }
        root.needsLayout = true
    }

    /// Retiles the table and makes it take every row height now. NSTableView
    /// estimates the offsets of rows it hasn't asked about yet (inserted rows,
    /// rows after a reload) and corrects them later, which moves the content and
    /// leaves its frame, which the clip view clamps scrolling to, short of the
    /// real document height. Asking for each row's rect makes them exact
    /// (about 1 ms per 300 new rows, 0.2 µs per known row); row views already
    /// placed with the estimates don't move by themselves, so put them where
    /// the table now says their rows are.
    private func tileTable() {
        table.tile()
        for row in 0..<table.numberOfRows { _ = table.rect(ofRow: row) }
        table.enumerateAvailableRowViews { rowView, row in
            let r = table.rect(ofRow: row)
            if rowView.frame != r { rowView.frame = r }
        }
    }

    func liveResizeWillStart() { liveResizing = true }

    func liveResizeDidEnd() {
        liveResizing = false
        if currentBucket != appliedBucket || localEdits > 0 { scheduleLayout() }
    }

    var acceptsDrops: Bool { snapshot?.conversation?.readOnly != true }

    func dropFiles(_ urls: [URL]) {
        actions.stageFiles(urls, conversationId: feed.conversationId)
    }

    // MARK: Snapshots

    private func received(_ s: ThreadSnapshot) {
        guard s.conversationId == feed.conversationId else { return }
        snapshotArrived(s)
    }

    private func snapshotArrived(_ s: ThreadSnapshot) {
        let errorChanged = snapshot?.error != s.error
        let readOnlyChanged = snapshot?.conversation?.readOnly != s.conversation?.readOnly
        snapshot = s
        conversation = s.conversation
        updateTitle()
        if (errorChanged || readOnlyChanged) && isViewLoaded { root.needsLayout = true }
        scheduleLayout()
    }

    private func updateTitle() {
        let c = snapshot?.conversation
        let t = (title: c?.displayName ?? "", subtitle: ThreadTextTools.subtitle(c))
        guard lastTitle?.title != t.title || lastTitle?.subtitle != t.subtitle else { return }
        lastTitle = t
        onTitleChange?(t)
    }

    private func scheduleLayout() {
        guard let s = snapshot, isViewLoaded else { return }
        let width = layoutWidth
        guard width >= 60, scrollView.contentView.bounds.height > 0 else { return }
        if jobRunning {
            jobQueued = true
            return
        }
        jobRunning = true
        let edits = localEdits
        let request = ThreadLayoutRequest(snapshot: s, bucket: ThreadMetrics.bucket(width),
                                          previous: items.map { ThreadItemKey(id: $0.id, content: $0.key.content, height: $0.height) },
                                          previousConversationId: appliedConversationId, now: Date())
        let engine = self.engine
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = engine.layout(request)
            await MainActor.run { [weak self] in self?.finishJob(result, edits: edits) }
        }
    }

    private func finishJob(_ r: ThreadLayoutResult, edits: Int) {
        jobRunning = false
        apply(r, localEditsChanged: edits != localEdits)
        // Resized while the job ran: fix the visible rows now, the rest in the next pass.
        let stale = r.bucket != currentBucket
        if stale { remeasureVisible(anchor: captureAnchor()) }
        if jobQueued || (stale && !liveResizing) {
            jobQueued = false
            scheduleLayout()
        }
        checkNearTop()
    }

    private func apply(_ r: ThreadLayoutResult, localEditsChanged: Bool) {
        guard r.conversationId == feed.conversationId else { return }
        let wasApplying = applying
        applying = true
        defer { applying = wasApplying }
        let anchor: ThreadAnchor = didInitialScroll ? captureAnchor() : .bottom
        let bucketChanged = r.bucket != appliedBucket
        items = r.items
        index = r.index
        appliedBucket = r.bucket
        appliedGeneration = r.generation
        appliedConversationId = r.conversationId
        hasEarlierRow = r.hasEarlier
        lastMeasuredRows = r.measuredRows
        localEdits = 0
        recomputeContentHeight()

        switch r.change {
        case .reload:
            table.reloadData()
        case .batch(let removed, let inserted, let reloaded, let heights):
            if !removed.isEmpty || !inserted.isEmpty {
                table.beginUpdates()
                if !removed.isEmpty { table.removeRows(at: shifted(removed), withAnimation: []) }
                if !inserted.isEmpty { table.insertRows(at: shifted(inserted), withAnimation: []) }
                table.endUpdates()
            }
            if !reloaded.isEmpty { table.reloadData(forRowIndexes: shifted(reloaded), columnIndexes: IndexSet(integer: 0)) }
            if localEditsChanged || bucketChanged {
                noteHeights(IndexSet(integersIn: 1..<(1 + items.count)))
            } else if !heights.isEmpty {
                noteHeights(shifted(heights))
            }
            if bucketChanged || localEditsChanged { reconfigureVisible() }
        }
        _ = updateSpacer()
        tileTable()

        // Older page arrived (or the window moved): allow the next auto-load.
        let firstAnchor = items.first(where: \.isAnchor)?.id
        if firstAnchor != firstAnchorId || !r.hasEarlier { earlierRequested = false }
        firstAnchorId = firstAnchor

        if let target = pendingHighlight, let i = index[target] {
            pendingHighlight = nil
            didInitialScroll = true
            flash(row: i + 1, id: target)
        } else {
            restore(anchor)
            didInitialScroll = true
        }

        // Mark read on first display and when new incoming messages arrive.
        if didMarkRead, let ts = r.newestIncomingTs, ts > (newestIncomingTs ?? Int64.min) {
            newestIncomingTs = ts
            actions.markReadIfNeeded(conversationId: feed.conversationId)
        } else if !didMarkRead {
            newestIncomingTs = r.newestIncomingTs
            markReadIfFirstDisplay()
        }
    }

    private func markReadIfFirstDisplay() {
        guard !didMarkRead, didInitialScroll, view.window != nil else { return }
        didMarkRead = true
        actions.markReadIfNeeded(conversationId: feed.conversationId)
    }

    private func shifted(_ s: IndexSet) -> IndexSet {
        var out = IndexSet()
        for range in s.rangeView { out.insert(integersIn: (range.lowerBound + 1)..<(range.upperBound + 1)) }
        return out
    }

    private func noteHeights(_ rows: IndexSet) {
        guard !rows.isEmpty else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0
            ctx.allowsImplicitAnimation = false
            table.noteHeightOfRows(withIndexesChanged: rows)
        }
    }

    private func recomputeContentHeight() {
        var h: CGFloat = ThreadMetrics.bottomPad
        // Reads each height in place: `for item in items` copied every (large)
        // layout struct, ~100 ms for 10k rows in debug builds.
        items.withUnsafeBufferPointer { buf in
            for i in buf.indices { h += buf[i].height }
        }
        if typingOn { h += ThreadMetrics.typingRowHeight }
        contentHeight = h
    }

    /// Spacer above the rows: bottom-aligns short threads. Returns true if it changed.
    @discardableResult
    private func updateSpacer() -> Bool {
        let viewport = scrollView.contentView.bounds.height
        let want = max(ThreadMetrics.topPad, floor(viewport - contentHeight))
        guard abs(want - spacerHeight) > 0.25 else { return false }
        spacerHeight = want
        noteHeights(IndexSet(integer: 0))
        return true
    }

    /// Re-measures only the visible rows on the main thread at the current width
    /// (live resize); everything else is re-laid out off main afterwards.
    private func remeasureVisible(anchor: ThreadAnchor) {
        let bucket = currentBucket
        guard !items.isEmpty else { return }
        let wasApplying = applying
        applying = true
        defer { applying = wasApplying }
        let range = table.rows(in: scrollView.contentView.bounds)
        var changed = IndexSet()
        var delta: CGFloat = 0
        if range.length > 0 {
            for row in range.location..<(range.location + range.length) {
                let i = row - 1
                guard items.indices.contains(i), items[i].key.bucket != bucket else { continue }
                let fresh = engine.relayout(items[i], bucket: bucket, worker: mainWorker)
                if fresh != items[i] {
                    delta += fresh.height - items[i].height
                    items[i] = fresh
                    changed.insert(row)
                }
            }
        }
        if !changed.isEmpty {
            localEdits += 1
            contentHeight += delta   // only the visible rows changed (live resize: every frame)
            noteHeights(changed)
            reconfigureVisible()
        }
        _ = updateSpacer()
        tileTable()
        restore(anchor)
    }

    /// Re-applies the current layouts to every cell the table holds, including
    /// the ones it keeps prepared just outside the viewport (those don't get
    /// `viewFor` again when they scroll in). Unchanged cells return early.
    private func reconfigureVisible() {
        table.enumerateAvailableRowViews { rowView, row in
            guard let cell = rowView.view(atColumn: 0) as? ThreadCell else { return }
            configure(cell, row: row)
        }
    }

    // MARK: Typing

    private func typingChanged(_ ids: [String]) {
        let on = !ids.isEmpty
        guard on != typingOn else { return }
        guard isViewLoaded else {
            typingOn = on
            return
        }
        let wasApplying = applying
        applying = true
        defer { applying = wasApplying }
        let anchor = captureAnchor()
        typingOn = on
        let row = 1 + items.count
        if on {
            table.insertRows(at: IndexSet(integer: row), withAnimation: [])
        } else {
            table.removeRows(at: IndexSet(integer: row), withAnimation: [])
        }
        recomputeContentHeight()
        _ = updateSpacer()
        tileTable()
        restore(anchor)
    }

    // MARK: Scrolling

    private enum ThreadAnchor {
        case bottom
        case rows([(id: String, offset: CGFloat)])
    }

    private var documentHeight: CGFloat { spacerHeight + contentHeight }

    private func isAtBottom() -> Bool {
        let clip = scrollView.contentView.bounds
        return clip.maxY >= documentHeight - 2
    }

    private func captureAnchor() -> ThreadAnchor {
        guard didInitialScroll, !items.isEmpty, isViewLoaded else { return .bottom }
        if isAtBottom() { return .bottom }
        let clip = scrollView.contentView.bounds
        let range = table.rows(in: clip)
        var out: [(id: String, offset: CGFloat)] = []
        if range.length > 0 {
            for row in range.location..<(range.location + range.length) {
                let i = row - 1
                guard items.indices.contains(i), items[i].isAnchor else { continue }
                let rect = table.rect(ofRow: row)
                if rect.maxY <= clip.minY { continue }
                out.append((items[i].id, rect.minY - clip.minY))
                if out.count >= 6 { break }
            }
        }
        return out.isEmpty ? .bottom : .rows(out)
    }

    private func restore(_ anchor: ThreadAnchor) {
        switch anchor {
        case .bottom:
            scroll(to: documentHeight)
        case .rows(let candidates):
            for c in candidates {
                guard let i = index[c.id], items.indices.contains(i), items[i].id == c.id else { continue }
                scroll(to: table.rect(ofRow: i + 1).minY - c.offset)
                return
            }
            // Every anchor row is gone: stay where we are.
        }
    }

    private func scroll(to y: CGFloat) {
        let clip = scrollView.contentView
        let maxY = max(0, documentHeight - clip.bounds.height)
        let scale = view.window?.backingScaleFactor ?? 2
        let target = (min(max(0, y), maxY) * scale).rounded() / scale
        guard abs(clip.bounds.origin.y - target) > 0.01 else { return }
        clip.scroll(to: NSPoint(x: 0, y: target))
        scrollView.reflectScrolledClipView(clip)
    }

    @objc private func clipBoundsChanged(_ note: Notification) {
        guard !applying, didInitialScroll else { return }
        checkNearTop()
    }

    /// Near the top: load the previous page (once per page).
    private func checkNearTop() {
        guard didInitialScroll, !applying, let s = snapshot, s.hasEarlier, hasEarlierRow, !earlierRequested else { return }
        let clip = scrollView.contentView.bounds
        guard clip.minY < max(300, clip.height) else { return }
        earlierRequested = true
        feed.loadEarlier()
    }

    // MARK: Public actions

    /// Loads the message if needed, scrolls it to the centre and flashes it for 2 s.
    public func highlight(messageId: String) {
        loadViewIfNeeded()
        if let i = index[messageId], items.indices.contains(i), didInitialScroll {
            flash(row: i + 1, id: messageId)
        } else {
            pendingHighlight = messageId
            feed.ensureLoaded(messageId: messageId)
        }
    }

    private func flash(row: Int, id: String) {
        let rect = table.rect(ofRow: row)
        let viewport = scrollView.contentView.bounds.height
        let wasApplying = applying
        applying = true
        scroll(to: rect.midY - viewport / 2)
        applying = wasApplying
        if let old = flashId, old != id, let i = index[old],
           let rv = table.rowView(atRow: i + 1, makeIfNecessary: false) as? ThreadRowView {
            rv.setFlash(false, animated: false)
        }
        flashId = id
        if let rv = table.rowView(atRow: row, makeIfNecessary: false) as? ThreadRowView {
            rv.setFlash(true, animated: true)
        }
        flashTask?.cancel()
        flashTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(ThreadMetrics.flashSeconds * 1e9))
            guard !Task.isCancelled else { return }
            self?.endFlash(id)
        }
    }

    private func endFlash(_ id: String) {
        guard flashId == id else { return }
        flashId = nil
        if let i = index[id], let rv = table.rowView(atRow: i + 1, makeIfNecessary: false) as? ThreadRowView {
            rv.setFlash(false, animated: true)
        }
    }

    /// ⌘T: opens the reaction picker on the newest incoming message (else the newest), scrolled into view.
    public func reactToLatest() {
        loadViewIfNeeded()
        var target: (Int, Message)?
        var fallback: (Int, Message)?
        for i in items.indices.reversed() {
            guard case .bubble(let b) = items[i].body, b.canReact else { continue }
            if fallback == nil { fallback = (i, b.message) }
            if !b.message.fromMe {
                target = (i, b.message)
                break
            }
        }
        guard let (i, m) = target ?? fallback else { return }
        let row = i + 1
        let rect = table.rect(ofRow: row)
        let clip = scrollView.contentView.bounds
        if rect.minY < clip.minY || rect.maxY > clip.maxY {
            let wasApplying = applying
            applying = true
            scroll(to: rect.maxY - clip.height)
            applying = wasApplying
        }
        table.layoutSubtreeIfNeeded()
        guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? ThreadBubbleCell else { return }
        cell.layoutSubtreeIfNeeded()
        cell.forceReactButton = true
        showPicker(for: m, from: cell.react)
    }

    private func showPicker(for m: Message, from view: NSView) {
        let current = m.reactions.first(where: \.fromMe)?.emoji
        presenter.showReactionPicker(current: current, relativeTo: view.bounds, of: view,
                                     preferredEdge: view.isFlipped ? .minY : .maxY) { [weak self] emoji in
            self?.actions.react(to: m, emoji: emoji)
        }
    }

    // MARK: ThreadCellHost

    var cellMedia: MediaProviding { media }

    func cellMenu(for message: Message) -> NSMenu? {
        ThreadMenu.menu(for: message, actions: actions)
    }

    func cellReact(_ message: Message, from view: NSView) { showPicker(for: message, from: view) }

    func cellShowReactions(_ message: Message, from view: NSView) {
        guard let c = conversation else { return }
        presenter.showReactionDetails(message.reactions, in: c, relativeTo: view.bounds, of: view)
    }

    func cellOpen(_ message: Message, _ attachment: Attachment) { actions.openAttachment(message, attachment) }
    func cellRetry(_ message: Message) { actions.retry(message) }
    func cellDelete(_ message: Message) { actions.deleteMessage(message) }

    func cellLoadEarlier() {
        earlierRequested = true
        feed.loadEarlier()
    }

    // MARK: NSTableViewDataSource / Delegate

    public func numberOfRows(in tableView: NSTableView) -> Int { 2 + items.count + (typingOn ? 1 : 0) }

    public func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if row == 0 { return spacerHeight }
        let i = row - 1
        if items.indices.contains(i) { return max(1, items[i].height) }
        if typingOn && i == items.count { return ThreadMetrics.typingRowHeight }
        return ThreadMetrics.bottomPad
    }

    public func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    public func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let rv = tableView.makeView(withIdentifier: ThreadRowView.identifier, owner: self) as? ThreadRowView ?? {
            let v = ThreadRowView()
            v.identifier = ThreadRowView.identifier
            return v
        }()
        let i = row - 1
        rv.setFlash(items.indices.contains(i) && flashId == items[i].id, animated: false)
        return rv
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let i = row - 1
        let cell: ThreadCell
        if items.indices.contains(i) {
            switch items[i].body {
            case .earlier: cell = make(ThreadEarlierCell.identifier) { ThreadEarlierCell() }
            case .caption: cell = make(ThreadCaptionCell.identifier) { ThreadCaptionCell() }
            case .bubble: cell = make(ThreadBubbleCell.identifier) { ThreadBubbleCell() }
            }
        } else if typingOn && i == items.count {
            cell = make(ThreadTypingCell.identifier) { ThreadTypingCell() }
        } else {
            cell = make(ThreadSpacerCell.identifier) { ThreadSpacerCell() }
        }
        configure(cell, row: row)
        return cell
    }

    private func make(_ id: NSUserInterfaceItemIdentifier, _ create: () -> ThreadCell) -> ThreadCell {
        if let reused = table.makeView(withIdentifier: id, owner: self) as? ThreadCell { return reused }
        let c = create()
        c.identifier = id
        return c
    }

    private func configure(_ cell: ThreadCell, row: Int) {
        let i = row - 1
        guard items.indices.contains(i) else {
            cell.configure(nil, host: self)
            return
        }
        let item = items[i]
        if let bubble = cell as? ThreadBubbleCell, case .bubble = item.body {
            bubble.configure(item, host: self)
        } else {
            cell.configure(item, host: self)
        }
    }

    // MARK: Lab / tests

    public var debugState: ThreadDebugState {
        loadViewIfNeeded()
        let clip = scrollView.contentView.bounds
        var firstId: String?
        var firstOffset: CGFloat = 0
        if case .rows(let c) = captureAnchorIgnoringBottom(), let f = c.first {
            firstId = f.id
            firstOffset = f.offset
        }
        let viewportStale = root.needsLayout || abs(root.bounds.width - scrollView.frame.width) > 0.5
            || scrollView.contentView.bounds.size != lastViewport
        let pending = jobRunning || jobQueued || (snapshot.map { $0.generation != appliedGeneration } ?? false)
            || pendingHighlight != nil || viewportStale
        return ThreadDebugState(conversationId: feed.conversationId, appliedGeneration: appliedGeneration,
                                itemCount: items.count, tableRowCount: table.numberOfRows, isAtBottom: isAtBottom(),
                                firstVisibleRowId: firstId, firstVisibleRowOffset: firstOffset, scrollY: clip.minY,
                                documentHeight: documentHeight, viewportHeight: clip.height, layoutPending: pending,
                                flashingMessageId: flashId, typingVisible: typingOn, hasEarlierRow: hasEarlierRow,
                                layoutWidth: ThreadMetrics.width(ofBucket: appliedBucket), cachedLayouts: engine.cachedCount,
                                lastMeasuredRows: lastMeasuredRows)
    }

    private func captureAnchorIgnoringBottom() -> ThreadAnchor {
        let clip = scrollView.contentView.bounds
        let range = table.rows(in: clip)
        guard range.length > 0 else { return .bottom }
        for row in range.location..<(range.location + range.length) {
            let i = row - 1
            guard items.indices.contains(i), items[i].isAnchor else { continue }
            let rect = table.rect(ofRow: row)
            if rect.maxY <= clip.minY { continue }
            return .rows([(items[i].id, rect.minY - clip.minY)])
        }
        return .bottom
    }

    /// Scrolls like the user would (posts bounds changes, so paging kicks in).
    public func debugScroll(toY y: CGFloat) {
        let clip = scrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: max(0, min(y, documentHeight - clip.bounds.height))))
        scrollView.reflectScrolledClipView(clip)
    }

    /// Ids of the rows in the viewport, top to bottom.
    public func debugVisibleRowIds() -> [String] {
        let range = table.rows(in: scrollView.contentView.bounds)
        guard range.length > 0 else { return [] }
        return (range.location..<(range.location + range.length)).compactMap { row in
            let i = row - 1
            return items.indices.contains(i) ? items[i].id : nil
        }
    }

    /// All row ids on screen (top to bottom), synthetic rows excluded.
    public func debugRowIds() -> [String] { items.map(\.id) }

    /// The row's frame in viewport coordinates (y from the top of the visible area).
    public func debugFrame(ofRowId id: String) -> NSRect? {
        guard let i = index[id], items.indices.contains(i) else { return nil }
        let r = table.rect(ofRow: i + 1)
        return r.offsetBy(dx: 0, dy: -scrollView.contentView.bounds.minY)
    }

    /// The context menu a right-click on the message would show (never pops it up).
    public func debugContextMenu(messageId: String) -> NSMenu? {
        guard let i = index[messageId], items.indices.contains(i), let m = items[i].message else { return nil }
        return cellMenu(for: m)
    }

    /// Clicks a part of a visible bubble: "badge", "react", "tryAgain", "delete", "earlier".
    @discardableResult
    public func debugClick(_ part: String, messageId: String) -> Bool {
        if part == "earlier" {
            guard hasEarlierRow, let cell = table.view(atColumn: 0, row: 1, makeIfNecessary: true) as? ThreadEarlierCell else { return false }
            cell.link.performClick()
            return true
        }
        guard let i = index[messageId],
              let cell = table.view(atColumn: 0, row: i + 1, makeIfNecessary: false) as? ThreadBubbleCell,
              let m = cell.bubbleLayout?.message else { return false }
        switch part {
        case "badge":
            guard let b = cell.badge, !b.isHidden else { return false }
            cellShowReactions(m, from: b)
        case "react":
            guard !cell.react.isHidden else { return false }
            cellReact(m, from: cell.react)
        case "tryAgain":
            guard let l = cell.tryAgain, !l.isHidden else { return false }
            l.performClick()
        case "delete":
            guard let l = cell.deleteLink, !l.isHidden else { return false }
            l.performClick()
        default:
            return false
        }
        return true
    }

    /// Checks every cell the table holds: the table agrees with the model, rendered text
    /// fits its frame (no clipping), blocks stay inside their row and don't overlap.
    public func debugAuditVisibleRows() -> [String] {
        loadViewIfNeeded()
        table.layoutSubtreeIfNeeded()
        var problems: [String] = []
        if table.numberOfRows != numberOfRows(in: table) { problems.append("table rows \(table.numberOfRows) ≠ model \(numberOfRows(in: table))") }
        // Every cell the table holds: the visible ones and those prepared just outside.
        var rows: [Int] = []
        table.enumerateAvailableRowViews { _, row in rows.append(row) }
        for row in rows.sorted() {
            let expected = tableView(table, heightOfRow: row)
            let rect = table.rect(ofRow: row)
            let id = items.indices.contains(row - 1) ? items[row - 1].id : "row\(row)"
            if abs(rect.height - expected) > 0.5 { problems.append("\(id): table height \(rect.height) ≠ layout \(expected)") }
            if let rv = table.rowView(atRow: row, makeIfNecessary: false), abs(rv.frame.minY - rect.minY) > 0.5 || abs(rv.frame.height - rect.height) > 0.5 {
                problems.append("\(id): row view at \(rv.frame) but the row is \(rect)")
            }
            guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? ThreadCell else { continue }
            if items.indices.contains(row - 1), cell.item != items[row - 1] { problems.append("\(id): cell shows a stale layout") }
            cell.layoutSubtreeIfNeeded()
            if abs(cell.frame.height - expected) > 0.5 { problems.append("\(id): cell height \(cell.frame.height) ≠ \(expected)") }
            for t in cell.auditTexts {
                if t.used.height > t.frame.height + 0.5 || t.used.width > t.frame.width + 0.5 {
                    problems.append("\(id): \(t.name) clipped (text \(t.used) in \(t.frame.size))")
                }
            }
            if let b = cell as? ThreadBubbleCell {
                let bounds = cell.bounds.insetBy(dx: -0.5, dy: -0.5)
                let blocks = b.auditBlocks
                for blk in blocks where !bounds.contains(blk.frame) {
                    problems.append("\(id): \(blk.name) \(blk.frame) outside row \(cell.bounds.size)")
                }
                let sorted = blocks.sorted { $0.frame.minY < $1.frame.minY }
                for (a, c) in zip(sorted, sorted.dropFirst()) where c.frame.minY < a.frame.maxY - 0.5 {
                    problems.append("\(id): \(a.name) overlaps \(c.name)")
                }
                if !b.text.isHidden, b.bubbleLayout?.text != nil {
                    let textInCell = b.text.frame.offsetBy(dx: b.textBlockFrame.minX, dy: b.textBlockFrame.minY)
                    if !b.textBlockFrame.insetBy(dx: -0.5, dy: -0.5).contains(textInCell) {
                        problems.append("\(id): text \(textInCell) outside its bubble \(b.textBlockFrame)")
                    }
                }
            }
        }
        if !errorStrip.isHidden {
            let s = errorStrip.labelUsed
            if s.used.height > s.frame.height + 0.5 || s.used.width > s.frame.width + 0.5 { problems.append("error strip clipped") }
        }
        if !notice.isHidden {
            let s = notice.labelUsed
            if s.used.height > s.frame.height + 0.5 || s.used.width > s.frame.width + 0.5 { problems.append("read-only notice clipped") }
        }
        return problems
    }

    /// Re-lays out every row from scratch off the main thread (no cache) and
    /// compares heights with what's on screen.
    public func debugVerifyHeights() async -> [String] {
        guard let s = snapshot, s.generation == appliedGeneration else { return ["snapshot not applied yet"] }
        let request = ThreadLayoutRequest(snapshot: s, bucket: appliedBucket, previous: [], previousConversationId: nil, now: Date())
        let fresh = await Task.detached(priority: .userInitiated) { ThreadLayoutEngine().layout(request).items }.value
        var problems: [String] = []
        if fresh.count != items.count { problems.append("row count \(items.count) ≠ fresh \(fresh.count)") }
        for (a, b) in zip(items, fresh) {
            if a.id != b.id {
                problems.append("row order differs at \(a.id) / \(b.id)")
                break
            }
            if a.key.bucket != appliedBucket { problems.append("\(a.id): stale width bucket \(a.key.bucket) ≠ \(appliedBucket)") }
            if a.height != b.height {
                problems.append("\(a.id): height \(a.height) ≠ fresh \(b.height) (buckets \(a.key.bucket)/\(b.key.bucket), applied \(appliedBucket), now \(currentBucket))")
            }
            if problems.count > 20 { break }
        }
        return problems
    }
}

/// The thread table: never selects or takes keyboard focus, but lets text in
/// bubbles become first responder for selection.
final class ThreadTableView: NSTableView {
    override var acceptsFirstResponder: Bool { false }
    override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?) -> Bool { true }
}

