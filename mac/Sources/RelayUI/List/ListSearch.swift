import AppKit
import RelayCore

/// One message hit, display strings prepared off main.
struct ListSearchHit: Sendable, Equatable {
    var hit: LocalStore.SearchHit
    var time: String
    var prefix: String
    var text: String
    /// Matched ranges in `text` (UTF-16 offsets).
    var ranges: [Range<Int>]
}

/// The search results table's rows (v1 SearchResultsView), built off main.
struct ListSearchModel: Sendable, Equatable {
    enum Item: Sendable, Equatable {
        case header(String)
        case conversation(ConversationRow, detail: String)
        case message(ListSearchHit)
        case note(String, isError: Bool)
    }

    var query: String
    var items: [Item]
    var error: String?

    static let empty = ListSearchModel(query: "", items: [], error: nil)

    static func build(_ r: SearchResults, now: Date = Date()) -> ListSearchModel {
        var items: [Item] = []
        if !r.conversations.isEmpty {
            items.append(.header("Conversations"))
            for c in r.conversations {
                items.append(.conversation(c, detail: ListText.conversationDetail(c.conversation)))
            }
        }
        if r.messages.isEmpty {
            items.append(.note(ListWording.noMatches(query: r.query, anyConversations: !r.conversations.isEmpty), isError: false))
        } else {
            items.append(.header(ListWording.messagesHeader(count: r.messages.count, capped: r.capped)))
            let fmt = ListTimeFormatter(now: now)
            for h in r.messages {
                let (text, ranges) = ListText.highlightRanges(h.snippet)
                let cut = Self.capped(text, ranges)
                items.append(.message(ListSearchHit(hit: h, time: fmt.label(h.message.date), prefix: ListText.hitPrefix(h),
                                                    text: cut.0, ranges: cut.1)))
            }
        }
        return ListSearchModel(query: r.query, items: items, error: nil)
    }

    static func failure(_ message: String, query: String) -> ListSearchModel {
        ListSearchModel(query: query, items: [.note(message, isError: true)], error: message)
    }

    /// Snippets are short, but a message without FTS context falls back to its full text.
    private static func capped(_ text: String, _ ranges: [Range<Int>], limit: Int = 400) -> (String, [Range<Int>]) {
        let ns = text as NSString
        guard ns.length > limit else { return (text, ranges) }
        let r = ns.rangeOfComposedCharacterSequences(for: NSRange(location: 0, length: limit))
        let cut = ns.substring(with: r) + "…"
        let kept = ranges.compactMap { range -> Range<Int>? in
            let upper = min(range.upperBound, r.length)
            return range.lowerBound < upper ? range.lowerBound..<upper : nil
        }
        return (cut, kept)
    }

    func hitRow(id: String) -> Int? {
        items.firstIndex { if case .message(let m) = $0 { return m.hit.id == id } else { return false } }
    }

    func conversationRow(id: String) -> Int? {
        items.firstIndex { if case .conversation(let c, _) = $0 { return c.id == id } else { return false } }
    }

    var titles: [String] {
        items.compactMap {
            switch $0 {
            case .header(let t), .note(let t, _): return t
            case .conversation, .message: return nil
            }
        }
    }

    var messageCount: Int { items.reduce(0) { if case .message = $1 { return $0 + 1 } else { return $0 } } }
    var conversationCount: Int { items.reduce(0) { if case .conversation = $1 { return $0 + 1 } else { return $0 } } }
}

/// The search table: remembers which row was selected before a click so a
/// click on the already-selected row still opens it.
@MainActor
final class ListSearchTableView: NSTableView {
    private(set) var rowBeforeClick = -1

    override func mouseDown(with event: NSEvent) {
        rowBeforeClick = selectedRow
        super.mouseDown(with: event)
    }
}

/// Search results replacing the list while the search field has text:
/// debounced (120 ms), stale searches cancelled, errors shown in red.
@MainActor
final class ListSearchResults: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let table = ListSearchTableView()
    let scroll = NSScrollView()
    private(set) var model = ListSearchModel.empty
    private(set) var query = ""
    private(set) var openedHitId: String?
    var selectedConversationId: String? { didSet { if selectedConversationId != oldValue { syncHighlight() } } }

    private let search: SearchProviding
    private let media: MediaProviding
    private var task: Task<Void, Never>?
    private var applying = 0
    private(set) var searchesStarted = 0
    private(set) var searchesFinished = 0

    var onOpenHit: (@MainActor (LocalStore.SearchHit) -> Void)?
    var onSelectConversation: (@MainActor (String) -> Void)?
    var onApplied: (@MainActor () -> Void)?

    static let debounce: UInt64 = 120_000_000

    static let headerHeight: CGFloat = 26
    static let conversationHeight: CGFloat = 44
    static let messageHeight: CGFloat = 70
    static let noteHeight: CGFloat = 52

    init(search: SearchProviding, media: MediaProviding) {
        self.search = search
        self.media = media
        super.init()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("hit"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.identifier = NSUserInterfaceItemIdentifier("ListSearchTable")
        table.headerView = nil
        table.style = .sourceList
        table.usesAutomaticRowHeights = false
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.allowsTypeSelect = false
        table.allowsEmptySelection = true
        table.floatsGroupRows = false
        table.backgroundColor = .clear
        table.focusRingType = .none
        table.setAccessibilityLabel("Search Results")
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked)

        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 6, right: 0)
    }

    private var scale: CGFloat { table.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2 }

    /// True while a search is waiting, running or being prepared.
    var isSearching: Bool { task != nil }

    // MARK: Query

    func setQuery(_ q: String) {
        guard q != query else { return }
        query = q
        task?.cancel()
        task = nil
        guard !q.isEmpty else {
            apply(.empty)
            return
        }
        let search = self.search
        searchesStarted += 1
        task = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: Self.debounce)
                let results = try await search.search(q)
                try Task.checkCancellation()
                let built = await Task.detached(priority: .userInitiated) { ListSearchModel.build(results) }.value
                try Task.checkCancellation()
                guard let self, self.query == q else { return }
                self.task = nil
                self.searchesFinished += 1
                self.apply(built)
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.query == q, !Task.isCancelled else { return }
                self.task = nil
                self.searchesFinished += 1
                self.apply(.failure("Search failed: \(error.localizedDescription)", query: q))
            }
        }
    }

    private func apply(_ m: ListSearchModel) {
        guard m != model else { return }
        let queryChanged = m.query != model.query
        model = m
        applying += 1
        table.reloadData()
        applying -= 1
        if queryChanged { scroll.contentView.scroll(to: .zero); scroll.reflectScrolledClipView(scroll.contentView) }
        syncHighlight()
        onApplied?()
    }

    /// Visible hits re-render their avatars at a new backing scale.
    func backingScaleChanged() {
        let visible = table.rows(in: table.visibleRect)
        guard visible.length > 0 else { return }
        applying += 1
        table.reloadData(forRowIndexes: IndexSet(integersIn: visible.location..<(visible.location + visible.length)),
                         columnIndexes: IndexSet(integer: 0))
        applying -= 1
    }

    // MARK: Highlight

    /// The opened hit stays highlighted; otherwise the selected conversation's hit row.
    func syncHighlight() {
        var row: Int?
        if let id = openedHitId { row = model.hitRow(id: id) }
        if row == nil, openedHitId == nil, let id = selectedConversationId { row = model.conversationRow(id: id) }
        let want = row.map { IndexSet(integer: $0) } ?? IndexSet()
        guard table.selectedRowIndexes != want else { return }
        applying += 1
        table.selectRowIndexes(want, byExtendingSelection: false)
        applying -= 1
    }

    private func open(row: Int) {
        guard row >= 0, row < model.items.count else { return }
        switch model.items[row] {
        case .conversation(let c, _):
            openedHitId = nil
            syncHighlight()
            onSelectConversation?(c.id)
        case .message(let m):
            openedHitId = m.hit.id
            syncHighlight()
            onOpenHit?(m.hit)
        case .header, .note:
            break
        }
    }

    @objc private func clicked() {
        let r = table.clickedRow
        // A click that changed the selection was handled by selectionDidChange.
        if r >= 0, r == table.rowBeforeClick { open(row: r) }
    }

    // MARK: Data source / delegate

    func numberOfRows(in tableView: NSTableView) -> Int { model.items.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard row >= 0, row < model.items.count else { return Self.conversationHeight }
        switch model.items[row] {
        case .header: return Self.headerHeight
        case .conversation: return Self.conversationHeight
        case .message: return Self.messageHeight
        case .note: return Self.noteHeight
        }
    }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        guard row >= 0, row < model.items.count, case .header = model.items[row] else { return false }
        return true
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0, row < model.items.count else { return nil }
        switch model.items[row] {
        case .header(let title):
            let cell = tableView.makeView(withIdentifier: ListSearchHeaderCell.identifier, owner: nil) as? ListSearchHeaderCell
                ?? ListSearchHeaderCell(frame: .zero)
            cell.configure(title)
            return cell
        case let .conversation(c, detail):
            let cell = tableView.makeView(withIdentifier: ListSearchHitCell.identifier, owner: nil) as? ListSearchHitCell
                ?? ListSearchHitCell(frame: .zero)
            cell.configure(.conversation(c, detail: detail), media: media, scale: scale)
            return cell
        case .message(let m):
            let cell = tableView.makeView(withIdentifier: ListSearchHitCell.identifier, owner: nil) as? ListSearchHitCell
                ?? ListSearchHitCell(frame: .zero)
            cell.configure(.message(m), media: media, scale: scale)
            return cell
        case let .note(text, isError):
            let cell = tableView.makeView(withIdentifier: ListSearchNoteCell.identifier, owner: nil) as? ListSearchNoteCell
                ?? ListSearchNoteCell(frame: .zero)
            cell.configure(text, isError: isError)
            return cell
        }
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let v = tableView.makeView(withIdentifier: NSUserInterfaceItemIdentifier("ListSearchRowView"), owner: nil) as? ListRowView
            ?? ListRowView()
        v.identifier = NSUserInterfaceItemIdentifier("ListSearchRowView")
        v.neverEmphasized = true
        return v
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        guard row >= 0, row < model.items.count else { return false }
        switch model.items[row] {
        case .conversation, .message: return true
        case .header, .note: return false
        }
    }

    func tableView(_ tableView: NSTableView, selectionIndexesForProposedSelection proposed: IndexSet) -> IndexSet {
        if applying > 0 { return proposed }
        let valid = proposed.filteredIndexSet { self.tableView(tableView, shouldSelectRow: $0) }
        return valid.isEmpty ? tableView.selectedRowIndexes : valid
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard applying == 0 else { return }
        let r = table.selectedRow
        if r >= 0 { open(row: r) }
    }
}

/// Section title row ("Conversations", "200+ messages").
@MainActor
final class ListSearchHeaderCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("ListSearchHeaderCell")
    private let label = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.identifier
        label.font = ListFonts.section
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    var title: String { label.stringValue }

    func configure(_ title: String) { label.stringValue = title }

    override func layout() {
        super.layout()
        let lh = ListFonts.lineHeight(ListFonts.section)
        // Group rows span the full row width; line the title up with the hit avatars.
        label.frame = NSRect(x: 18, y: bounds.height - lh - 4, width: max(0, bounds.width - 22), height: lh)
    }
}

/// "Nothing matches …" / the red search error.
@MainActor
final class ListSearchNoteCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("ListSearchNoteCell")
    private let label = ListConversationCell.label(lines: 3)

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.identifier
        label.font = ListFonts.callout
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    var text: String { label.stringValue }

    func configure(_ text: String, isError: Bool) {
        label.stringValue = text
        label.textColor = isError ? .systemRed : .secondaryLabelColor
        label.toolTip = isError ? text : nil
    }

    override func layout() {
        super.layout()
        let lh = ListFonts.lineHeight(ListFonts.callout)
        label.frame = NSRect(x: 4, y: 8, width: max(0, bounds.width - 8), height: lh * 3 + 1)
    }
}

/// A conversation hit (v1 ConversationHitRow) or message hit (v1 SearchHitRow).
@MainActor
final class ListSearchHitCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("ListSearchHitCell")
    static let avatarSize: CGFloat = 30

    enum Content: Equatable {
        case conversation(ConversationRow, detail: String)
        case message(ListSearchHit)
    }

    private let avatar = ListAvatarView(frame: .zero)
    private let name = NSTextField(labelWithString: "")
    private let time = NSTextField(labelWithString: "")
    private let detail = ListConversationCell.label(lines: 1)
    private let snippet = ListConversationCell.label(lines: 3)
    private(set) var content: Content?
    private var timeWidth: CGFloat = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.identifier
        name.font = ListFonts.hitTitle
        name.textColor = .labelColor
        name.lineBreakMode = .byTruncatingTail
        time.font = ListFonts.time
        time.textColor = .secondaryLabelColor
        time.alignment = .right
        detail.font = ListFonts.hitDetail
        detail.textColor = .secondaryLabelColor
        for v in [avatar, name, time, detail, snippet] as [NSView] { addSubview(v) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    var nameText: String { name.stringValue }
    var snippetText: String { snippet.stringValue }

    func configure(_ c: Content, media: MediaProviding, scale: CGFloat) {
        let conversation: Conversation
        switch c {
        case .conversation(let row, _): conversation = row.conversation
        case .message(let m): conversation = m.hit.conversation
        }
        avatar.show(AvatarKey.conversation(conversation), diameter: Self.avatarSize, scale: scale, media: media)
        guard c != content else { return }
        content = c
        switch c {
        case let .conversation(row, detailText):
            name.stringValue = row.title
            setTime(row.timeLabel)
            detail.stringValue = detailText
            detail.isHidden = false
            snippet.isHidden = true
        case .message(let m):
            name.stringValue = m.hit.conversation.displayName
            setTime(m.time)
            detail.isHidden = true
            snippet.isHidden = false
            snippet.attributedStringValue = ListHighlight.attributed(prefix: m.prefix, text: m.text, ranges: m.ranges, emphasized: false)
        }
        needsLayout = true
    }

    private func setTime(_ s: String) {
        time.stringValue = s
        timeWidth = ListFonts.labelWidth(s, ListFonts.time)
    }

    override func layout() {
        super.layout()
        let b = bounds
        let s = Self.avatarSize
        let x0: CGFloat = 4
        let textX = x0 + s + 8
        let right = b.width - 4
        let nameLH = ListFonts.lineHeight(ListFonts.hitTitle)
        let timeLH = ListFonts.lineHeight(ListFonts.time)
        let baselineShift = ListFonts.hitTitle.ascender - ListFonts.time.ascender
        switch content {
        case .conversation?:
            let detailLH = ListFonts.lineHeight(ListFonts.hitDetail)
            let block = nameLH + 1 + detailLH
            let top = round((b.height - block) / 2)
            avatar.frame = NSRect(x: x0, y: round((b.height - s) / 2), width: s, height: s)
            time.frame = NSRect(x: right - timeWidth, y: round((b.height - timeLH) / 2), width: timeWidth, height: timeLH)
            name.frame = NSRect(x: textX, y: top, width: max(0, right - timeWidth - 6 - textX), height: nameLH)
            detail.frame = NSRect(x: textX, y: top + nameLH + 1, width: max(0, right - timeWidth - 6 - textX), height: detailLH)
        case .message?:
            let top: CGFloat = 6
            avatar.frame = NSRect(x: x0, y: top, width: s, height: s)
            time.frame = NSRect(x: right - timeWidth, y: top + baselineShift, width: timeWidth, height: timeLH)
            name.frame = NSRect(x: textX, y: top, width: max(0, right - timeWidth - 6 - textX), height: nameLH)
            let snipLH = ListFonts.lineHeight(ListFonts.snippet)
            snippet.frame = NSRect(x: textX, y: top + nameLH + 1, width: max(0, right - textX), height: snipLH * 3 + 1)
        case nil:
            break
        }
    }
}
