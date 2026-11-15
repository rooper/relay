import AppKit
import RelayCore
import RelayLab
@testable import RelayUI
import XCTest

// MARK: - Fakes

@MainActor
private final class ListTestInbox: InboxFeeding {
    private(set) var current: InboxSnapshot
    private var handlers: [@MainActor @Sendable (InboxSnapshot) -> Void] = []
    init(_ s: InboxSnapshot) { current = s }
    func subscribe(_ onChange: @escaping @MainActor @Sendable (InboxSnapshot) -> Void) -> FeedSubscription {
        handlers.append(onChange)
        return FeedSubscription {}
    }
    func push(_ s: InboxSnapshot) {
        current = s
        for h in handlers { h(s) }
    }
}

@MainActor
private final class ListTestSession: SessionFeeding {
    private(set) var current = SessionSnapshot(link: .live, hub: HubStatus(state: "connected"), syncError: nil,
                                               lastSyncedAt: nil, configError: nil)
    private var handlers: [@MainActor @Sendable (SessionSnapshot) -> Void] = []
    func subscribe(_ onChange: @escaping @MainActor @Sendable (SessionSnapshot) -> Void) -> FeedSubscription {
        handlers.append(onChange)
        return FeedSubscription {}
    }
    func push(_ s: SessionSnapshot) {
        current = s
        for h in handlers { h(s) }
    }
}

@MainActor
private final class ListTestDrafts: DraftsProviding {
    var text: [String: String] = [:]
    private var handlers: [@MainActor (Set<String>) -> Void] = []
    func draft(for conversationId: String) -> String? { text[conversationId] }
    func setDraft(_ t: String, for conversationId: String) {
        text[conversationId] = t
        for h in handlers { h([conversationId]) }
    }
    func subscribe(_ onChange: @escaping @MainActor (Set<String>) -> Void) -> FeedSubscription {
        handlers.append(onChange)
        return FeedSubscription {}
    }
}

@MainActor
private final class ListTestMedia: MediaProviding {
    private let image: CGImage
    private(set) var requests = 0
    init() throws {
        guard let ctx = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let img = ctx.makeImage() else { throw XCTSkip("no bitmap context") }
        image = img
    }
    func cachedAvatar(_ key: AvatarKey, diameter: CGFloat, scale: CGFloat) -> CGImage? { nil }
    func avatar(_ key: AvatarKey, diameter: CGFloat, scale: CGFloat) async -> CGImage { requests += 1; return image }
    func cachedThumbnail(_ message: Message, _ attachment: Attachment, maxPixel: Int) -> CGImage? { nil }
    func thumbnail(_ message: Message, _ attachment: Attachment, maxPixel: Int) async throws -> CGImage? { nil }
}

private struct ListTestSearchError: LocalizedError {
    var errorDescription: String? { "index offline" }
}

private final class ListTestSearch: SearchProviding {
    let rows: [ConversationRow]
    init(rows: [ConversationRow]) { self.rows = rows }
    func search(_ query: String) async throws -> SearchResults {
        try Task.checkCancellation()
        if query == "boom" { throw ListTestSearchError() }
        let matches = rows.filter { $0.title.lowercased().contains(query.lowercased()) }
        return SearchResults(query: query, conversations: Array(matches.prefix(6)), messages: [], capped: false)
    }
}

@MainActor
private final class ListTestActions: RelayActions {
    var log: [String] = []
    func select(conversationId: String?) { log.append("select \(conversationId ?? "nil")") }
    func startNewMessage() { log.append("startNewMessage") }
    func cancelNewMessage() { log.append("cancelNewMessage") }
    func open(searchHit: LocalStore.SearchHit) { log.append("open \(searchHit.id)") }
    func toggleUnread(_ c: Conversation) { log.append("toggleUnread \(c.id)") }
    func togglePin(_ c: Conversation) { log.append("togglePin \(c.id)") }
    func toggleMute(_ c: Conversation) { log.append("toggleMute \(c.id)") }
    func toggleArchive(_ c: Conversation) { log.append("toggleArchive \(c.id)") }
    func delete(_ c: Conversation) { log.append("delete \(c.id)") }
    func block(_ c: Conversation) { log.append("block \(c.id)") }
    func markReadIfNeeded(conversationId: String) {}
    func addToContacts(number: String, suggestedName: String) {}
    func react(to message: Message, emoji: String) {}
    func reply(to message: Message) {}
    func retry(_ message: Message) {}
    func deleteMessage(_ message: Message) {}
    func saveAttachment(_ message: Message, _ attachment: Attachment) {}
    func copyAttachment(_ message: Message, _ attachment: Attachment) {}
    func openAttachment(_ message: Message, _ attachment: Attachment) {}
    func copyText(_ text: String) { log.append("copyText \(text)") }
    func send(text: String, conversationId: String, replyToId: String?) async -> Bool { true }
    func sendFiles(_ urls: [URL], conversationId: String, caption: String?) {}
    func sendNew(to recipients: [Person], groupName: String, text: String, files: [URL]) async -> Bool { true }
    func typingPing(conversationId: String) {}
    func stageFiles(_ urls: [URL], conversationId: String) {}
    func openSettings() { log.append("openSettings") }
    func openPairing() { log.append("openPairing") }
    func reclaim() { log.append("reclaim") }
    func resync() { log.append("resync") }
}

// MARK: - Tests

@MainActor
final class ListSidebarTests: XCTestCase {
    private var window: NSWindow?
    private var inbox: ListTestInbox?
    private var session: ListTestSession?
    private var drafts: ListTestDrafts?
    private var actions: ListTestActions?
    private var sidebar: SidebarViewController?
    private var generation: UInt64 = 1

    private static func rows(_ n: Int, pinned: Int = 2) -> [ConversationRow] {
        let me = Participant(id: "me", name: "Me", isMe: true)
        return (0..<n).map { i in
            let p = Participant(id: "p\(i)", name: "Person \(i)", number: "+1555\(i)", formattedNumber: "(555) \(i)")
            let c = Conversation(id: "c\(i)", seq: Int64(i), isGroup: false, status: i % 10 == 9 ? "archived" : "active",
                                 unread: i % 3 == 0, pinned: i < pinned, lastTs: Int64(1_000_000_000 - i),
                                 snippet: "message \(i)", participants: [me, p], muted: i % 7 == 6)
            return ConversationRow(conversation: c, title: c.displayName, snippet: c.snippet, timeLabel: "3:4\(i % 10) PM")
        }
    }

    private func snapshot(_ rows: [ConversationRow]) -> InboxSnapshot {
        generation += 1
        let inbox = rows.filter { $0.conversation.isVisibleInInbox }
        let archive = rows.filter { $0.conversation.isArchived }
        return InboxSnapshot(generation: generation, inbox: inbox.filter(\.conversation.pinned) + inbox.filter { !$0.conversation.pinned },
                             archive: archive, unreadCount: 0, error: nil)
    }

    @discardableResult
    private func make(_ rows: [ConversationRow]) throws -> SidebarViewController {
        _ = NSApplication.shared
        let inbox = ListTestInbox(snapshot(rows))
        let session = ListTestSession()
        let drafts = ListTestDrafts()
        let actions = ListTestActions()
        let vc = SidebarViewController(inbox: inbox, session: session, search: ListTestSearch(rows: rows), drafts: drafts,
                                       media: try ListTestMedia(), actions: actions)
        let w = OffscreenWindow(size: NSSize(width: 320, height: 700))
        w.contentViewController = vc
        w.setFrame(NSRect(origin: OffscreenWindow.origin, size: NSSize(width: 320, height: 700)), display: false)
        vc.view.layoutSubtreeIfNeeded()
        self.window = w
        self.inbox = inbox
        self.session = session
        self.drafts = drafts
        self.actions = actions
        self.sidebar = vc
        return vc
    }

    override func tearDown() async throws {
        await MainActor.run {
            window?.close()
            window = nil
            sidebar = nil
        }
    }

    private func settle(_ vc: SidebarViewController, timeout: Double = 3) async throws {
        let start = Date()
        while !vc.isSettled {
            if Date().timeIntervalSince(start) > timeout { return XCTFail("sidebar didn't settle") }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        vc.view.layoutSubtreeIfNeeded()
    }

    private var table: ListConversationTableView? {
        sidebar.flatMap { find(in: $0.view) { $0 is ListConversationTableView } as? ListConversationTableView }
    }

    private func find(in view: NSView, _ match: (NSView) -> Bool) -> NSView? {
        if match(view) { return view }
        for s in view.subviews { if let v = find(in: s, match) { return v } }
        return nil
    }

    private func key(_ code: UInt16, _ scalar: Int) -> NSEvent? {
        let chars = UnicodeScalar(UInt32(scalar)).map { String(Character($0)) } ?? ""
        return NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)
    }

    func testRowsSelectionAndSnapshotUpdates() async throws {
        var rows = Self.rows(50)
        let vc = try make(rows)
        try await settle(vc)
        var st = vc.debugState
        let inboxCount = rows.filter { $0.conversation.isVisibleInInbox }.count
        XCTAssertEqual(st.tableRows, inboxCount - 2 + 1, "grid row + unpinned rows")
        XCTAssertEqual(st.pinnedTiles, 2)

        vc.setSelection("c10")
        XCTAssertEqual(vc.debugState.selectedRowId, "c10")
        XCTAssertTrue(actions?.log.isEmpty == true, "setSelection doesn't call select()")

        // Content-only: no reload, no table updates.
        let before = vc.debugState
        rows[12].conversation.snippet = "changed"
        rows[12] = ConversationRow(conversation: rows[12].conversation, title: rows[12].title, snippet: "changed", timeLabel: "Now")
        inbox?.push(snapshot(rows))
        try await settle(vc)
        st = vc.debugState
        XCTAssertEqual(st.reloads, before.reloads)
        XCTAssertEqual(st.incrementalUpdates, before.incrementalUpdates)
        XCTAssertEqual(st.contentOnlyUpdates, before.contentOnlyUpdates + 1)

        // A chat jumps to the top: one incremental update, selection kept.
        let moved = rows.remove(at: 30)
        rows.insert(moved, at: 2)
        inbox?.push(snapshot(rows))
        try await settle(vc)
        st = vc.debugState
        XCTAssertEqual(st.incrementalUpdates, before.incrementalUpdates + 1)
        XCTAssertEqual(st.reloads, before.reloads)
        XCTAssertEqual(st.selectedRowId, "c10")
        XCTAssertEqual(table?.numberOfRows, st.tableRows)

        // Big reorder: reload, selection kept.
        let unpinned = Array(rows.dropFirst(2)).reversed()
        rows = Array(rows.prefix(2)) + unpinned
        inbox?.push(snapshot(rows))
        try await settle(vc)
        st = vc.debugState
        XCTAssertEqual(st.reloads, before.reloads + 1)
        XCTAssertEqual(st.selectedRowId, "c10")
        XCTAssertTrue(actions?.log.isEmpty == true, "snapshots never call select()")
    }

    func testSmallInboxUsesRowUpdatesSafely() async throws {
        var rows = Self.rows(5, pinned: 0)
        let vc = try make(rows)
        try await settle(vc)
        XCTAssertEqual(vc.debugState.tableRows, 5)
        let before = vc.debugState
        rows.insert(contentsOf: Self.rows(12, pinned: 0).suffix(2), at: 0)
        inbox?.push(snapshot(rows))
        try await settle(vc)
        XCTAssertEqual(vc.debugState.tableRows, 7)
        XCTAssertEqual(table?.numberOfRows, 7)
        XCTAssertEqual(vc.debugState.incrementalUpdates, before.incrementalUpdates + 1)
        inbox?.push(snapshot([]))
        try await settle(vc)
        XCTAssertEqual(table?.numberOfRows, 0)
    }

    func testSelectionBeforeFirstSnapshotScrollsIntoView() async throws {
        let vc = try make([])
        try await settle(vc)
        vc.setSelection("c150")
        let rows = Self.rows(300)
        inbox?.push(snapshot(rows))
        try await settle(vc)
        guard let table else { return XCTFail("no table") }
        let visible = table.rows(in: table.visibleRect)
        XCTAssertEqual(vc.debugState.selectedRowId, "c150")
        XCTAssertTrue(NSLocationInRange(table.selectedRow, visible), "row \(table.selectedRow) not in \(visible)")
    }

    func testScrollAnchorKeptWhenRowsMoveAbove() async throws {
        var rows = Self.rows(150, pinned: 0)
        let vc = try make(rows)
        try await settle(vc)
        guard let table, let clip = table.enclosingScrollView?.contentView else { return XCTFail("no table") }
        clip.scroll(to: NSPoint(x: 0, y: table.rect(ofRow: 80).minY + 10))
        table.enclosingScrollView?.reflectScrolledClipView(clip)
        let anchor = vc.debugState.firstVisibleId
        XCTAssertNotNil(anchor)

        // One chat from below jumps to the top: incremental, the view doesn't move.
        let moved = rows.remove(at: 140)
        rows.insert(moved, at: 0)
        inbox?.push(snapshot(rows))
        try await settle(vc)
        XCTAssertEqual(vc.debugState.firstVisibleId, anchor, "incremental update moved the view")

        // Twenty chats jump to the top: reload, same first visible row.
        let tail = Array(rows.suffix(20))
        rows = tail + rows.dropLast(20)
        let reloadsBefore = vc.debugState.reloads
        inbox?.push(snapshot(rows))
        try await settle(vc)
        XCTAssertEqual(vc.debugState.reloads, reloadsBefore + 1)
        XCTAssertEqual(vc.debugState.firstVisibleId, anchor, "reload moved the view")

        // At the very top, new chats show up at the top instead.
        clip.scroll(to: .zero)
        table.enclosingScrollView?.reflectScrolledClipView(clip)
        let fresh = Self.rows(160, pinned: 0)[155]
        rows.insert(fresh, at: 0)
        inbox?.push(snapshot(rows))
        try await settle(vc)
        XCTAssertEqual(vc.debugState.firstVisibleId, fresh.id)
    }

    func testLargeListPlansOffMain() async throws {
        let vc = try make(Self.rows(600))
        try await settle(vc)
        let st = vc.debugState
        XCTAssertGreaterThanOrEqual(st.offMainPlans, 1)
        XCTAssertEqual(st.visibleConversations, Self.rows(600).filter { $0.conversation.isVisibleInInbox }.count)
    }

    func testKeyboardSelectionDeleteAndAdjacent() async throws {
        let rows = Self.rows(30)
        let vc = try make(rows)
        try await settle(vc)
        guard let table else { return XCTFail("no table") }
        let down = key(125, NSDownArrowFunctionKey)
        let up = key(126, NSUpArrowFunctionKey)
        for _ in 0..<3 { if let down { table.keyDown(with: down) } }
        let unpinnedInbox = rows.filter { $0.conversation.isVisibleInInbox && !$0.conversation.pinned }
        XCTAssertEqual(vc.selectedConversationId, unpinnedInbox[2].id)
        XCTAssertEqual(actions?.log, unpinnedInbox.prefix(3).map { "select \($0.id)" })
        if let up { table.keyDown(with: up) }
        XCTAssertEqual(vc.selectedConversationId, unpinnedInbox[1].id)

        if let del = key(51, NSDeleteCharacter) { table.keyDown(with: del) }
        XCTAssertEqual(actions?.log.last, "delete \(unpinnedInbox[1].id)")

        let visible = rows.filter { $0.conversation.isVisibleInInbox }
        let ordered = visible.filter(\.conversation.pinned) + visible.filter { !$0.conversation.pinned }
        vc.setSelection(ordered.last?.id)
        vc.selectAdjacent(1)
        XCTAssertEqual(vc.selectedConversationId, ordered.first?.id, "⌃Tab wraps to the first (a pinned tile)")
        XCTAssertEqual(vc.debugState.selectedRow, -1, "a pinned tile leaves the table unselected")
        vc.selectAdjacent(-1)
        XCTAssertEqual(vc.selectedConversationId, ordered.last?.id)
        if let down { table.keyDown(with: down) }
        XCTAssertEqual(vc.selectedConversationId, ordered.last?.id, "down at the end stays put")
    }

    func testModesEmptyTextAndComposing() async throws {
        let rows = Self.rows(40)
        let vc = try make(rows)
        try await settle(vc)
        var changes: [(Bool, Bool)] = []
        vc.onModeChange = { changes.append(($0, $1)) }

        vc.showingArchive = true
        try await settle(vc)
        XCTAssertEqual(vc.debugState.tableRows, rows.filter { $0.conversation.isArchived }.count)
        XCTAssertEqual(vc.debugState.footerArchiveTitle, "Inbox")
        XCTAssertEqual(changes.count, 1)
        vc.showingArchive = false
        vc.unreadOnly = true
        try await settle(vc)
        XCTAssertEqual(vc.debugState.pinnedTiles, 0)
        XCTAssertEqual(vc.debugState.tableRows, rows.filter { $0.conversation.isVisibleInInbox && $0.conversation.unread }.count)
        vc.unreadOnly = false

        vc.setComposing(true)
        try await settle(vc)
        XCTAssertEqual(vc.debugState.tableRows, rows.filter { $0.conversation.isVisibleInInbox }.count - 2 + 2)
        vc.view.layoutSubtreeIfNeeded()
        table?.layoutSubtreeIfNeeded()
        let cancel = table?.view(atColumn: 0, row: 0, makeIfNecessary: true).flatMap {
            find(in: $0) { ($0 as? NSButton)?.toolTip == "Cancel (Esc)" } as? NSButton
        }
        cancel?.performClick(nil)
        XCTAssertEqual(actions?.log.last, "cancelNewMessage")
        vc.setComposing(false)

        inbox?.push(snapshot([]))
        try await settle(vc)
        XCTAssertEqual(vc.debugState.emptyText, "No conversations yet")
        session?.push(SessionSnapshot(link: .connecting, hub: nil, syncError: nil, lastSyncedAt: nil, configError: "no hub"))
        XCTAssertEqual(vc.debugState.emptyText, "Set up the hub in Settings")
        XCTAssertEqual(vc.debugState.bannerTitles, ["Hub not configured"])
    }

    func testMenusAndSwipeActions() async throws {
        let rows = Self.rows(20)
        let vc = try make(rows)
        try await settle(vc)
        guard let table, let actions else { return XCTFail("no table") }
        let delegate = table.delegate
        let unpinned = rows.filter { $0.conversation.isVisibleInInbox && !$0.conversation.pinned }
        // Row 1 is the first conversation row (row 0 is the pinned grid).
        let c = unpinned[0].conversation
        let leading = delegate?.tableView?(table, rowActionsForRow: 1, edge: .leading) ?? []
        let trailing = delegate?.tableView?(table, rowActionsForRow: 1, edge: .trailing) ?? []
        XCTAssertEqual(leading.map(\.title), [c.unread ? "Read" : "Unread"])
        XCTAssertEqual(trailing.map(\.title), ["Delete", "Archive", c.muted ? "Alerts" : "Hide Alerts"])
        XCTAssertEqual(trailing.first?.style, .destructive)
        XCTAssertTrue((delegate?.tableView?(table, rowActionsForRow: 0, edge: .trailing) ?? []).isEmpty)

        let list = ConversationMenu.items(for: c, actions: actions).map { $0.isSeparatorItem ? "-" : $0.title }
        XCTAssertEqual(list.first, c.unread ? "Mark as Read" : "Mark as Unread")
        XCTAssertTrue(list.contains("Block…"))
        XCTAssertEqual(list.last, "Copy (555) \(c.id.dropFirst())")
    }

    func testDraftShownOnlyWhenNotSelected() async throws {
        let rows = Self.rows(10)
        let vc = try make(rows)
        try await settle(vc)
        guard let table else { return XCTFail("no table") }
        let id = rows.filter { !$0.conversation.pinned }[0].id
        drafts?.setDraft("half-written", for: id)
        table.layoutSubtreeIfNeeded()
        var cell = table.view(atColumn: 0, row: 1, makeIfNecessary: true) as? ListConversationCell
        XCTAssertEqual(cell?.content?.draft, "half-written")
        XCTAssertEqual(cell?.snippetText, "Draft: half-written")
        vc.setSelection(id)
        cell = table.view(atColumn: 0, row: 1, makeIfNecessary: true) as? ListConversationCell
        XCTAssertEqual(cell?.content?.selected, true)
        XCTAssertEqual(cell?.snippetText, rows.first { $0.id == id }?.snippet)
    }

    func testSearchShowsResultsErrorsAndClears() async throws {
        let rows = Self.rows(20)
        let vc = try make(rows)
        try await settle(vc)
        vc.searchText = "person 1"
        XCTAssertTrue(vc.debugState.showingSearch)
        try await settle(vc)
        var st = vc.debugState
        XCTAssertEqual(st.searchTitles, ["Conversations", "No messages match “person 1”"])
        vc.searchText = "boom"
        try await settle(vc)
        st = vc.debugState
        XCTAssertEqual(st.searchError, "Search failed: index offline")
        vc.searchText = ""
        XCTAssertFalse(vc.debugState.showingSearch)
        vc.searchText = "person 1"
        vc.setComposing(true)
        XCTAssertEqual(vc.searchText, "", "starting a new message clears the search (v1)")
        XCTAssertFalse(vc.debugState.showingSearch)
    }

    func testBannerItemsAndLayout() throws {
        _ = NSApplication.shared
        let actions = ListTestActions()
        func items(_ s: SessionSnapshot, app: [ListBannerItem] = [], inboxError: String? = nil) -> [String] {
            ListBannerContent.items(app: app, inboxError: inboxError, session: s, actions: actions).map(\.title)
        }
        let live = { (hub: HubStatus) in SessionSnapshot(link: .live, hub: hub, syncError: nil, lastSyncedAt: nil, configError: nil) }
        XCTAssertEqual(items(live(HubStatus(state: "connected"))), [])
        XCTAssertEqual(items(SessionSnapshot(link: .connecting, hub: nil, syncError: nil, lastSyncedAt: nil, configError: nil)),
                       ["Connecting to hub…"])
        XCTAssertEqual(items(live(HubStatus(state: "connecting", error: "x"))), ["Connecting to Google Messages…"])
        XCTAssertEqual(items(live(HubStatus(state: "weird"))), ["Hub state: weird"])
        XCTAssertEqual(items(SessionSnapshot(link: .unreachable("t"), hub: HubStatus(state: "unpaired"), syncError: "s",
                                             lastSyncedAt: nil, configError: nil)),
                       ["Can't reach hub — showing saved messages", "Sync problem"], "hub state only counts while live")
        XCTAssertEqual(items(SessionSnapshot(link: .live, hub: nil, syncError: nil, lastSyncedAt: nil, configError: "c"),
                             app: [ListBannerItem(id: "hang", kind: .warning, title: "Relay froze for 3 seconds")],
                             inboxError: "db"),
                       ["Relay froze for 3 seconds", "Local database error", "Hub not configured"])
        let err = ListBannerContent.items(app: [], inboxError: nil, session: live(HubStatus(state: "error")), actions: actions)
        XCTAssertEqual(err.first?.detail, "The hub reported an error without details.")
        err.first?.action?()
        XCTAssertEqual(actions.log.last, "openPairing")

        // Layout: frames fill the given width and heights grow with wrapped text.
        let banner = ListBannerView()
        banner.setItems([ListBannerItem(id: "phone", kind: .warning, title: "Phone not responding",
                                        detail: "Messages will send when your phone is back online.")])
        let wide = banner.height(forWidth: 400)
        let narrow = banner.height(forWidth: 160)
        XCTAssertGreaterThan(narrow, wide)
        banner.frame = NSRect(x: 0, y: 0, width: 300, height: banner.height(forWidth: 300))
        banner.layoutSubtreeIfNeeded()
        guard let item = banner.itemViews.first else { return XCTFail("no item view") }
        XCTAssertEqual(item.frame.width, 300)
        XCTAssertEqual(item.detailFrame.width, 300 - 2 * ListBannerItemView.padding)
        XCTAssertFalse(banner.setItems(banner.items), "same items: no relayout")
    }
}
