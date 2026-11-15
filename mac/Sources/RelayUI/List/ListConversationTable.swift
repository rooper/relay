import AppKit
import RelayCore

/// The conversation NSTableView: fixed row heights, no type-select, Delete
/// key, and clicks reach the pinned tiles.
@MainActor
final class ListConversationTableView: NSTableView {
    var onDeleteKey: (@MainActor () -> Void)?
    /// Up/down arrows: move by one conversation, skipping the header rows.
    var onArrow: (@MainActor (Int) -> Void)?

    override func keyDown(with event: NSEvent) {
        let ch = event.charactersIgnoringModifiers?.unicodeScalars.first.map { Int($0.value) }
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if mods.isEmpty {
            switch ch {
            case NSDeleteCharacter, NSBackspaceCharacter, NSDeleteFunctionKey:
                onDeleteKey?()
                return
            case NSDownArrowFunctionKey:
                onArrow?(1)
                return
            case NSUpArrowFunctionKey:
                onArrow?(-1)
                return
            default:
                break
            }
        }
        super.keyDown(with: event)
    }

    override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?) -> Bool {
        if responder is ListPinnedTileView { return true }
        return super.validateProposedFirstResponder(responder, for: event)
    }
}

/// Counters the lab and tests read to check how snapshots were applied.
public struct ListDebugState: Sendable, Equatable {
    /// Rows in the conversation table (header rows included).
    public var tableRows: Int
    /// Conversations in the visible list (pinned tiles included).
    public var visibleConversations: Int
    public var pinnedTiles: Int
    public var selectedId: String?
    /// The table's selected row (-1: none, e.g. a pinned tile is selected).
    public var selectedRow: Int
    /// Conversation id in the table's selected row.
    public var selectedRowId: String?
    public var firstVisibleId: String?
    public var appliedGeneration: UInt64
    public var reloads: Int
    public var incrementalUpdates: Int
    public var contentOnlyUpdates: Int
    public var offMainPlans: Int
    public var reconfiguredCells: Int
    public var emptyText: String?
    public var showingSearch: Bool
    public var searchRows: Int
    /// Section titles and notes in the search results ("Conversations", "200+ messages", "Nothing matches …").
    public var searchTitles: [String]
    public var searchError: String?
    public var bannerTitles: [String]
    public var footerArchiveTitle: String
    public var footerLink: String
    public var footerHistory: String?
}

/// Owns the conversation table: turns inputs into ListModels (off main when
/// large), applies them as in-place reconfigures, small table updates, or a
/// reload that keeps the selection and scroll position.
@MainActor
final class ListConversationList: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    let table = ListConversationTableView()
    let scroll = NSScrollView()
    private(set) var model = ListModel.empty
    private(set) var selectedId: String?

    private let media: MediaProviding
    private let drafts: DraftsProviding
    private let actions: RelayActions
    private let rowMenu = NSMenu()

    /// User picked a conversation in the list or grid.
    var onUserSelect: (@MainActor (String) -> Void)?
    var onCancelNewMessage: (@MainActor () -> Void)?
    var onModelApplied: (@MainActor () -> Void)?

    // Pipeline: latest inputs win; one plan in flight at a time.
    private var inputs = ListInputs(generation: 0, inbox: [], archive: [], showingArchive: false, unreadOnly: false, composing: false)
    private var planning = false
    private var dirty = false
    /// Lists up to this size are planned synchronously (microseconds).
    static let syncPlanLimit = 200

    private var applying = 0
    private(set) var reloads = 0
    private(set) var incrementalUpdates = 0
    private(set) var contentOnlyUpdates = 0
    private(set) var offMainPlans = 0
    private(set) var reconfiguredCells = 0

    init(media: MediaProviding, drafts: DraftsProviding, actions: RelayActions) {
        self.media = media
        self.drafts = drafts
        self.actions = actions
        super.init()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("conversation"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.identifier = NSUserInterfaceItemIdentifier("ListConversationTable")
        table.headerView = nil
        table.style = .sourceList
        table.rowHeight = ListConversationCell.rowHeight
        table.usesAutomaticRowHeights = false
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.allowsTypeSelect = false
        table.allowsMultipleSelection = false
        table.allowsEmptySelection = true
        table.backgroundColor = .clear
        table.focusRingType = .none
        table.setAccessibilityLabel("Conversations")
        table.dataSource = self
        table.delegate = self
        rowMenu.delegate = self
        rowMenu.autoenablesItems = false
        table.menu = rowMenu
        table.onDeleteKey = { [weak self] in self?.deleteSelected() }
        table.onArrow = { [weak self] delta in self?.moveSelection(delta) }

        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 6, right: 0)
    }

    private var scale: CGFloat { table.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2 }

    // MARK: Inputs

    func setInputs(_ new: ListInputs) {
        guard new != inputs else { return }
        inputs = new
        schedulePlan()
    }

    var currentInputs: ListInputs { inputs }

    private func schedulePlan() {
        if planning { dirty = true; return }
        let base = model
        let target = inputs
        if max(target.size, base.rows.count) <= Self.syncPlanLimit {
            apply(ListModel.plan(from: base, inputs: target))
            return
        }
        planning = true
        offMainPlans += 1
        Task { [weak self] in
            let plan = await Task.detached(priority: .userInitiated) { ListModel.plan(from: base, inputs: target) }.value
            guard let self else { return }
            self.planning = false
            if self.model.serial == plan.baseSerial {
                self.apply(plan)
            } else {
                self.dirty = true
            }
            if self.dirty || self.inputs != target {
                self.dirty = false
                self.schedulePlan()
            }
        }
    }

    /// True while a plan is computing or inputs haven't been applied yet.
    var isSettled: Bool {
        !planning && !dirty && model.generation == inputs.generation && model.showingArchive == inputs.showingArchive
            && model.unreadOnly == inputs.unreadOnly && model.composing == inputs.composing
    }

    // MARK: Applying

    private struct AnchorCandidate {
        var id: String
        var offset: CGFloat
    }

    private func apply(_ plan: ListPlan) {
        let old = model
        let new = plan.model
        applying += 1
        defer { applying -= 1 }

        let clip = scroll.contentView
        let atTop = clip.bounds.minY <= 0.5
        let modeChanged = old.showingArchive != new.showingArchive || old.unreadOnly != new.unreadOnly
        let startedComposing = new.composing && !old.composing
        var candidates: [AnchorCandidate] = []
        if !atTop && !modeChanged && !startedComposing && table.numberOfRows > 0 {
            let visible = table.rows(in: clip.bounds)
            for r in visible.location..<(visible.location + visible.length) {
                guard let row = old.conversationRow(at: r) else { continue }
                candidates.append(AnchorCandidate(id: row.id, offset: table.rect(ofRow: r).minY - clip.bounds.minY))
            }
        }

        // The table must agree with the old model before row updates (a mismatch
        // raises an exception); the first load and any disagreement reload instead.
        var change = plan.change
        if old.serial == 0 || table.numberOfRows != old.numberOfRows {
            if case .steps = change { change = .reload }
        }
        model = new
        var touched: Set<String> = []
        switch change {
        case .none:
            contentOnlyUpdates += 1
        case let .steps(removals, insertions, _):
            incrementalUpdates += 1
            let oldKeys = old.keys
            for i in removals where i < oldKeys.count { touched.insert(oldKeys[i]) }
            let animate: NSTableView.AnimationOptions = atTop && !modeChanged ? [.effectFade] : []
            table.beginUpdates()
            if !removals.isEmpty { table.removeRows(at: removals, withAnimation: animate) }
            if !insertions.isEmpty { table.insertRows(at: insertions, withAnimation: animate) }
            table.endUpdates()
        case .reload:
            reloads += 1
            table.reloadData()
        }
        if let pr = new.pinnedRow, old.pinnedRow == pr,
           ListPinnedGridCell.height(count: old.pinned.count) != ListPinnedGridCell.height(count: new.pinned.count) {
            table.noteHeightOfRows(withIndexesChanged: IndexSet(integer: pr))
        }
        syncTableSelection()

        if scrollToSelectionOnApply, let id = selectedId, let r = new.tableRow(of: id) {
            scrollToSelectionOnApply = false
            table.scrollRowToVisible(r)
        } else if modeChanged || startedComposing {
            scrollToTop()
        } else if !atTop {
            for c in candidates where !touched.contains(c.id) {
                guard let r = new.tableRow(of: c.id) else { continue }
                let y = table.rect(ofRow: r).minY - c.offset
                scrollTo(y: y)
                break
            }
        }
        refreshVisibleCells()
        onModelApplied?()
    }

    private func scrollTo(y: CGFloat) {
        let clip = scroll.contentView
        let maxY = max(0, table.frame.height - clip.bounds.height + scroll.contentInsets.bottom)
        let target = min(max(0, y), maxY)
        guard abs(target - clip.bounds.minY) > 0.25 else { return }
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: target))
        scroll.reflectScrolledClipView(clip)
    }

    func scrollToTop() { scrollTo(y: 0) }

    /// Reconfigures the visible cells whose contents changed (no reloadData).
    func refreshVisibleCells() {
        let visible = table.rows(in: table.visibleRect)
        guard visible.length > 0 else { return }
        for r in visible.location..<(visible.location + visible.length) {
            guard let view = table.view(atColumn: 0, row: r, makeIfNecessary: false) else { continue }
            configure(view, row: r)
        }
    }

    private func configure(_ view: NSView, row r: Int) {
        switch model.item(at: r) {
        case .conversation(let row)?:
            guard let cell = view as? ListConversationCell else { return }
            let content = content(for: row)
            if cell.content != content { reconfiguredCells += 1 }
            cell.configure(content, media: media, scale: scale)
        case .pinnedGrid?:
            (view as? ListPinnedGridCell)?.configure(rows: model.pinned, selectedId: selectedId, media: media, scale: scale)
        case .newMessage?, nil:
            break
        }
    }

    private func content(for row: ConversationRow) -> ListCellContent {
        let draft = drafts.draft(for: row.id).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        return ListCellContent(row: row, draft: draft, selected: row.id == selectedId)
    }

    // MARK: Selection

    /// Set when a selection arrives before its row exists (restoring the last
    /// conversation at launch): the next applied model scrolls to it.
    private var scrollToSelectionOnApply = false

    /// Programmatic selection (no action callback). Scrolls the row into view.
    func setSelection(_ id: String?, scrollIntoView: Bool = true) {
        let changed = id != selectedId
        selectedId = id
        scrollToSelectionOnApply = scrollIntoView && id != nil && model.tableRow(of: id ?? "") == nil
            && !(id.map(model.isPinnedTile) ?? false)
        applying += 1
        syncTableSelection()
        applying -= 1
        if scrollIntoView, let id, let r = model.tableRow(of: id) {
            let rect = table.rect(ofRow: r)
            if !scroll.contentView.bounds.contains(rect) { table.scrollRowToVisible(r) }
        } else if scrollIntoView, let id, model.isPinnedTile(id), let pr = model.pinnedRow {
            table.scrollRowToVisible(pr)
        }
        if changed { refreshVisibleCells() }
    }

    private func syncTableSelection() {
        let want: IndexSet = selectedId.flatMap { model.tableRow(of: $0) }.map { IndexSet(integer: $0) } ?? IndexSet()
        if table.selectedRowIndexes != want {
            applying += 1
            table.selectRowIndexes(want, byExtendingSelection: false)
            applying -= 1
        }
    }

    private func userSelected(_ id: String) {
        guard id != selectedId else { return }
        selectedId = id
        scrollToSelectionOnApply = false
        syncTableSelection()
        refreshVisibleCells()
        onUserSelect?(id)
    }

    /// v1 selectAdjacent: wraps around the visible list (pinned included).
    func selectAdjacent(_ offset: Int) -> String? {
        let list = model.visible
        guard !list.isEmpty else { return nil }
        let next: String
        if let cur = selectedId, let i = model.visibleIndex[cur] {
            let n = list.count
            next = list[((i + offset) % n + n) % n].id
        } else if let first = list.first?.id {
            next = first
        } else {
            return nil
        }
        setSelection(next)
        return next
    }

    /// Arrow keys: the next/previous conversation row (no wrap). From a pinned
    /// tile or no selection, down goes to the first row.
    func moveSelection(_ delta: Int) {
        let n = model.numberOfRows
        guard n > 0, delta != 0 else { return }
        var r: Int
        let current = selectedId.flatMap { model.tableRow(of: $0) }
        if let current {
            r = current + delta
        } else if delta > 0 {
            r = model.headerCount
        } else {
            return
        }
        while r >= 0, r < n, model.conversationRow(at: r) == nil { r += delta }
        guard r >= 0, r < n, let row = model.conversationRow(at: r) else { return }
        userSelected(row.id)
        table.scrollRowToVisible(r)
    }

    func conversation(id: String) -> Conversation? {
        if let i = model.visibleIndex[id] { return model.visible[i].conversation }
        return (inputs.inbox.first { $0.id == id } ?? inputs.archive.first { $0.id == id })?.conversation
    }

    private func deleteSelected() {
        guard let id = selectedId, let c = conversation(id: id) else { return }
        actions.delete(c)
    }

    // MARK: Data source / delegate

    func numberOfRows(in tableView: NSTableView) -> Int { model.numberOfRows }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        row == model.pinnedRow ? ListPinnedGridCell.height(count: model.pinned.count) : ListConversationCell.rowHeight
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch model.item(at: row) {
        case .conversation?:
            let cell = tableView.makeView(withIdentifier: ListConversationCell.identifier, owner: nil) as? ListConversationCell
                ?? ListConversationCell(frame: .zero)
            configure(cell, row: row)
            return cell
        case .pinnedGrid?:
            let cell = tableView.makeView(withIdentifier: ListPinnedGridCell.identifier, owner: nil) as? ListPinnedGridCell
                ?? ListPinnedGridCell(frame: .zero)
            cell.onSelect = { [weak self] id in self?.userSelected(id) }
            cell.menuProvider = { [weak self] c in
                guard let self else { return nil }
                return ConversationMenu.menu(for: c, actions: self.actions)
            }
            configure(cell, row: row)
            return cell
        case .newMessage?:
            let cell = tableView.makeView(withIdentifier: ListNewMessageCell.identifier, owner: nil) as? ListNewMessageCell
                ?? ListNewMessageCell(frame: .zero)
            cell.onCancel = { [weak self] in self?.onCancelNewMessage?() }
            return cell
        case nil:
            return nil
        }
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let v = tableView.makeView(withIdentifier: NSUserInterfaceItemIdentifier("ListRowView"), owner: nil) as? ListRowView
            ?? ListRowView()
        v.identifier = NSUserInterfaceItemIdentifier("ListRowView")
        v.accentFill = row == model.newMessageRow
        return v
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        model.conversationRow(at: row) != nil
    }

    func tableView(_ tableView: NSTableView, selectionIndexesForProposedSelection proposed: IndexSet) -> IndexSet {
        if applying > 0 { return proposed }
        let valid = proposed.filteredIndexSet { model.conversationRow(at: $0) != nil }
        // Clicking empty space doesn't deselect (Messages behaviour).
        return valid.isEmpty ? tableView.selectedRowIndexes : valid
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard applying == 0 else { return }
        let r = table.selectedRow
        guard r >= 0, let row = model.conversationRow(at: r) else { return }
        userSelected(row.id)
    }

    func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? { nil }

    // Swipe actions as in v1: leading Read/Unread; trailing Delete, Archive/Inbox, Hide Alerts/Alerts.
    func tableView(_ tableView: NSTableView, rowActionsForRow row: Int, edge: NSTableView.RowActionEdge) -> [NSTableViewRowAction] {
        guard let c = model.conversationRow(at: row)?.conversation else { return [] }
        let actions = self.actions
        switch edge {
        case .leading:
            let read = NSTableViewRowAction(style: .regular, title: c.unread ? "Read" : "Unread") { [weak tableView] _, _ in
                actions.toggleUnread(c)
                tableView?.rowActionsVisible = false
            }
            read.backgroundColor = ListPalette.blue
            read.image = ListFonts.symbol(c.unread ? "envelope.open" : "envelope.badge", size: 13)
            return [read]
        case .trailing:
            let delete = NSTableViewRowAction(style: .destructive, title: "Delete") { [weak tableView] _, _ in
                tableView?.rowActionsVisible = false
                actions.delete(c)
            }
            delete.image = ListFonts.symbol("trash", size: 13)
            let archive = NSTableViewRowAction(style: .regular, title: c.isArchived ? "Inbox" : "Archive") { [weak tableView] _, _ in
                tableView?.rowActionsVisible = false
                actions.toggleArchive(c)
            }
            archive.backgroundColor = .systemOrange
            archive.image = ListFonts.symbol(c.isArchived ? "tray.and.arrow.up" : "archivebox", size: 13)
            let mute = NSTableViewRowAction(style: .regular, title: c.muted ? "Alerts" : "Hide Alerts") { [weak tableView] _, _ in
                tableView?.rowActionsVisible = false
                actions.toggleMute(c)
            }
            mute.backgroundColor = .systemIndigo
            mute.image = ListFonts.symbol(c.muted ? "bell" : "bell.slash", size: 13)
            return [delete, archive, mute]
        @unknown default:
            return []
        }
    }

    // Context menu, built for the clicked row when it opens.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let r = table.clickedRow
        guard r >= 0, let c = model.conversationRow(at: r)?.conversation else { return }
        for item in ConversationMenu.items(for: c, actions: actions) { menu.addItem(item) }
    }

    // MARK: Debug

    var firstVisibleId: String? {
        let visible = table.rows(in: scroll.contentView.bounds)
        guard visible.length > 0 else { return nil }
        for r in visible.location..<(visible.location + visible.length) {
            if let row = model.conversationRow(at: r) { return row.id }
        }
        return nil
    }

    /// Refreshes drafts on the visible rows whose ids changed.
    func draftsChanged(_ ids: Set<String>) {
        let visible = table.rows(in: table.visibleRect)
        guard visible.length > 0 else { return }
        for r in visible.location..<(visible.location + visible.length) {
            guard let row = model.conversationRow(at: r), ids.contains(row.id),
                  let view = table.view(atColumn: 0, row: r, makeIfNecessary: false) else { continue }
            configure(view, row: r)
        }
    }

    /// Avatars re-render at the new scale (configure re-checks the scale).
    func backingScaleChanged() { refreshVisibleCells() }
}
