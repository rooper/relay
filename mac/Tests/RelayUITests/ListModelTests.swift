import RelayCore
import RelayLab
@testable import RelayUI
import XCTest

final class ListModelTests: XCTestCase {
    private func rows(_ n: Int, pinned: Int = 0, unreadEvery: Int = 0) -> [ConversationRow] {
        (0..<n).map { i in
            let c = Conversation(id: "c\(i)", seq: Int64(i), name: "Chat \(i)", unread: unreadEvery > 0 && i % unreadEvery == 0,
                                 pinned: i < pinned, lastTs: Int64(1_000_000 - i))
            return ConversationRow(conversation: c, title: c.displayName, snippet: "hi \(i)", timeLabel: "3:41 PM")
        }
    }

    private func inputs(_ inbox: [ConversationRow], archive: [ConversationRow] = [], archiveMode: Bool = false,
                        unreadOnly: Bool = false, composing: Bool = false, generation: UInt64 = 1) -> ListInputs {
        ListInputs(generation: generation, inbox: inbox, archive: archive, showingArchive: archiveMode,
                   unreadOnly: unreadOnly, composing: composing)
    }

    /// Applies steps the way NSTableView does: removals (old indexes), then insertions (new indexes).
    private func apply(_ change: ListChange, old: [String], new: [String]) -> [String] {
        switch change {
        case .none: return old
        case .reload: return new
        case let .steps(removals, insertions, _):
            var out = old
            for i in removals.reversed() { out.remove(at: i) }
            for j in insertions { out.insert(new[j], at: j) }
            return out
        }
    }

    func testPinnedGridOnlyInInboxWhenNotUnreadOnly() {
        let r = rows(20, pinned: 3, unreadEvery: 4)
        let inbox = ListModel.build(serial: 1, inputs: inputs(r))
        XCTAssertEqual(inbox.pinned.map(\.id), ["c0", "c1", "c2"])
        XCTAssertEqual(inbox.rows.count, 17)
        XCTAssertEqual(inbox.headerCount, 1)
        XCTAssertEqual(inbox.numberOfRows, 18)
        XCTAssertEqual(inbox.visible.count, 20, "⌃Tab walks pinned chats too")
        XCTAssertEqual(inbox.tableRow(of: "c3"), 1)
        XCTAssertNil(inbox.tableRow(of: "c0"), "pinned chats are tiles, not rows")

        let unread = ListModel.build(serial: 1, inputs: inputs(r, unreadOnly: true))
        XCTAssertTrue(unread.pinned.isEmpty)
        XCTAssertEqual(unread.rows.map(\.id), ["c0", "c4", "c8", "c12", "c16"])

        let archive = ListModel.build(serial: 1, inputs: inputs([], archive: r, archiveMode: true))
        XCTAssertTrue(archive.pinned.isEmpty, "archive lists pinned chats as ordinary rows")
        XCTAssertEqual(archive.rows.count, 20)
    }

    func testComposingRowComesFirst() {
        let m = ListModel.build(serial: 1, inputs: inputs(rows(5, pinned: 2), composing: true))
        XCTAssertEqual(m.newMessageRow, 0)
        XCTAssertEqual(m.pinnedRow, 1)
        XCTAssertEqual(m.item(at: 0), .newMessage)
        XCTAssertEqual(m.item(at: 1), .pinnedGrid)
        XCTAssertEqual(m.conversationRow(at: 2)?.id, "c2")
        XCTAssertNil(m.item(at: 99))
        XCTAssertNil(m.item(at: -1))
        XCTAssertEqual(m.keys.prefix(2), [ListModel.newMessageKey, ListModel.pinnedKey])
    }

    func testChatJumpingToTopIsOneMove() {
        let old = (0..<1600).map { "c\($0)" }
        var new = old
        new.remove(at: 700)
        new.insert("c700", at: 0)
        let change = ListChange.between(old: old, new: new, limit: 10)
        guard case let .steps(removals, insertions, count) = change else { return XCTFail("\(change)") }
        XCTAssertEqual(count, 1)
        XCTAssertEqual(Array(removals), [700])
        XCTAssertEqual(Array(insertions), [0])
        XCTAssertEqual(apply(change, old: old, new: new), new)
    }

    func testContentOnlyAndReloadThresholds() {
        let old = (0..<100).map { "c\($0)" }
        XCTAssertEqual(ListChange.between(old: old, new: old, limit: 10), .none)
        let shuffled = old.reversed().map { $0 }
        XCTAssertEqual(ListChange.between(old: old, new: shuffled, limit: 10), .reload)
        let many = Array(old.dropFirst(20))
        XCTAssertEqual(ListChange.between(old: old, new: many, limit: 10), .reload)
        XCTAssertEqual(ListChange.between(old: ["a", "a"], new: ["a"], limit: 10), .reload, "duplicate ids reload")
        XCTAssertEqual(apply(ListChange.between(old: [], new: ["x", "y"], limit: 10), old: [], new: ["x", "y"]), ["x", "y"])
        XCTAssertEqual(apply(ListChange.between(old: ["x"], new: [], limit: 10), old: ["x"], new: []), [])
    }

    func testRandomEditsApplyExactly() {
        var rng = SplitMix64(seed: 99)
        for round in 0..<400 {
            let n = Int.random(in: 0..<60, using: &rng)
            let old = (0..<n).map { "k\($0)" }
            var new = old
            let edits = Int.random(in: 0..<8, using: &rng)
            var fresh = 0
            for _ in 0..<edits {
                switch Int.random(in: 0..<3, using: &rng) {
                case 0 where !new.isEmpty:
                    new.remove(at: Int.random(in: 0..<new.count, using: &rng))
                case 1:
                    fresh += 1
                    new.insert("new\(round)-\(fresh)", at: Int.random(in: 0...new.count, using: &rng))
                default:
                    guard !new.isEmpty else { continue }
                    let k = new.remove(at: Int.random(in: 0..<new.count, using: &rng))
                    new.insert(k, at: Int.random(in: 0...new.count, using: &rng))
                }
            }
            let change = ListChange.between(old: old, new: new, limit: 10)
            XCTAssertEqual(apply(change, old: old, new: new), new, "round \(round): \(old) → \(new) via \(change)")
            if case let .steps(_, _, count) = change { XCTAssertLessThanOrEqual(count, 10) }
        }
    }

    func testLongestIncreasing() {
        XCTAssertEqual(ListChange.longestIncreasing([]), [])
        XCTAssertEqual(ListChange.longestIncreasing([5]), [0])
        let a = [3, 1, 4, 1, 5, 9, 2, 6]
        let lis = ListChange.longestIncreasing(a).map { a[$0] }
        XCTAssertEqual(lis.count, 4)
        XCTAssertEqual(lis, lis.sorted())
    }

    func testPlanCarriesSerials() {
        let base = ListModel.build(serial: 7, inputs: inputs(rows(5)))
        let plan = ListModel.plan(from: base, inputs: inputs(rows(6), generation: 2))
        XCTAssertEqual(plan.baseSerial, 7)
        XCTAssertEqual(plan.model.serial, 8)
        XCTAssertEqual(plan.model.generation, 2)
        guard case .steps(_, let ins, 1) = plan.change else { return XCTFail("\(plan.change)") }
        XCTAssertEqual(Array(ins), [5])
    }
}

final class ListTextTests: XCTestCase {
    func testHighlightRanges() {
        let s = "a \u{1}lunch\u{2} b \u{1}é\u{2}\nnext"
        let (text, ranges) = ListText.highlightRanges(s)
        XCTAssertEqual(text, "a lunch b é next")
        XCTAssertEqual(ranges, [2..<7, 10..<11])
        let (t2, r2) = ListText.highlightRanges("😀 \u{1}x\u{2}")
        XCTAssertEqual(t2, "😀 x")
        XCTAssertEqual(r2, [3..<4], "UTF-16 offsets (the emoji is 2 units)")
        XCTAssertEqual(ListText.highlightRanges("\u{1}open").ranges, [0..<4], "an unterminated mark runs to the end")
    }

    func testFlattened() {
        XCTAssertEqual(ListText.flattened("one\n\n\ntwo\tthree"), "one two three")
        let long = String(repeating: "x", count: 5000)
        XCTAssertEqual(ListText.flattened(long).count, ListText.displayLimit + 1)
        XCTAssertEqual(ListText.flattened(""), "")
    }

    func testHitPrefixAndDetail() {
        let me = Participant(id: "me", name: "Me", isMe: true)
        let ann = Participant(id: "p1", name: "Ann Fake", number: "+15550001", formattedNumber: "(555) 000-1")
        let ben = Participant(id: "p2", name: "Ben Demo")
        let group = Conversation(id: "g", seq: 1, name: "Group", isGroup: true, participants: [me, ann, ben])
        let oneToOne = Conversation(id: "o", seq: 2, protocol: "rcs", participants: [me, ann])
        func hit(_ c: Conversation, fromMe: Bool, sender: String = "", senderName: String = "") -> LocalStore.SearchHit? {
            // SearchHit has no public init: build it through an in-memory store.
            guard let store = try? LocalStore(path: nil) else { return nil }
            let m = Message(id: "\(c.id)-m", seq: 1, conversationId: c.id, senderId: sender, senderName: senderName,
                            fromMe: fromMe, ts: 1_000_000, text: "lunch later")
            _ = try? store.apply(SyncPage(conversations: [c], messages: [m], next: 1, more: false))
            return (try? store.search("lunch"))?.first
        }
        XCTAssertEqual(hit(group, fromMe: true).map(ListText.hitPrefix), "You: ")
        XCTAssertEqual(hit(group, fromMe: false, sender: "p2").map(ListText.hitPrefix), "Ben Demo: ")
        XCTAssertEqual(hit(group, fromMe: false, sender: "p2", senderName: "B").map(ListText.hitPrefix), "B: ")
        XCTAssertEqual(hit(oneToOne, fromMe: false, sender: "p1").map(ListText.hitPrefix), "")
        XCTAssertEqual(ListText.conversationDetail(group), "3 people")
        XCTAssertEqual(ListText.conversationDetail(oneToOne), "(555) 000-1")
        var unnamed = oneToOne
        unnamed.participants = [me, Participant(id: "p3", number: "+1555")]
        XCTAssertEqual(ListText.conversationDetail(unnamed), "RCS", "number equals the display name")
        XCTAssertEqual(ListText.pinnedName(oneToOne, title: "Ann Fake"), "Ann Fake")
        var withFirst = oneToOne
        withFirst.participants = [me, Participant(id: "p1", name: "Ann Fake", firstName: "Ann")]
        XCTAssertEqual(ListText.pinnedName(withFirst, title: "Ann Fake"), "Ann")
    }

    func testWording() {
        XCTAssertEqual(ListWording.emptyText(unreadOnly: true, showingArchive: false, configError: true), "You're all caught up")
        XCTAssertEqual(ListWording.emptyText(unreadOnly: true, showingArchive: true, configError: false), "No unread archived conversations")
        XCTAssertEqual(ListWording.emptyText(unreadOnly: false, showingArchive: true, configError: true), "No archived conversations")
        XCTAssertEqual(ListWording.emptyText(unreadOnly: false, showingArchive: false, configError: true), "Set up the hub in Settings")
        XCTAssertEqual(ListWording.emptyText(unreadOnly: false, showingArchive: false, configError: false), "No conversations yet")
        XCTAssertEqual(ListWording.archiveToggle(showingArchive: false, archivedCount: 12), "Archived (12)")
        XCTAssertEqual(ListWording.archiveToggle(showingArchive: true, archivedCount: 12), "Inbox")
        XCTAssertEqual(ListWording.messagesHeader(count: 200, capped: true), "200+ messages")
        XCTAssertEqual(ListWording.messagesHeader(count: 1, capped: false), "1 message")
        XCTAssertEqual(ListWording.noMatches(query: "zz", anyConversations: false), "Nothing matches “zz”")
        XCTAssertEqual(ListWording.noMatches(query: "zz", anyConversations: true), "No messages match “zz”")

        func session(_ link: SyncEngine.Link, _ hub: HubStatus?) -> SessionSnapshot {
            SessionSnapshot(link: link, hub: hub, syncError: nil, lastSyncedAt: nil, configError: nil)
        }
        XCTAssertEqual(ListWording.link(session(.live, HubStatus(state: "connected"))).1, "Connected")
        XCTAssertEqual(ListWording.link(session(.live, HubStatus(state: "connected", phoneResponding: false))).1, "Phone offline")
        XCTAssertEqual(ListWording.link(session(.live, HubStatus(state: "unpaired"))).1, "Not paired")
        XCTAssertEqual(ListWording.link(session(.live, HubStatus(state: "error"))).0, .red)
        XCTAssertEqual(ListWording.link(session(.unreachable("x"), nil)).1, "Hub offline")
        XCTAssertEqual(ListWording.link(session(.connecting, nil)).1, "Connecting")
        let unset = SessionSnapshot(link: .connecting, hub: nil, syncError: nil, lastSyncedAt: nil, configError: "No hub configured.")
        XCTAssertEqual(ListWording.link(unset).1, "Not set up")

        XCTAssertNil(ListWording.history(session(.live, HubStatus(state: "connected"))))
        let running = HubStatus(state: "connected", backfill: HubStatus.Backfill(running: true, conversationsTotal: 1600,
                                                                                 conversationsDone: 12, messages: 3456))
        let h = ListWording.history(session(.live, running))
        XCTAssertEqual(h?.text, "History \(12.formatted())/\(1600.formatted())")
        XCTAssertEqual(h?.paused, false)
        XCTAssertTrue(h?.help.hasPrefix("Loading older messages from your phone, slowly to keep Google happy: 12 of") == true)
        XCTAssertNil(ListWording.history(session(.connecting, running)), "only while live")
        let paused = HubStatus(state: "connected", backfill: HubStatus.Backfill(running: true, paused: "Phone battery low"))
        XCTAssertEqual(ListWording.history(session(.live, paused))?.text, "History paused")
        XCTAssertTrue(ListWording.history(session(.live, paused))?.help.hasSuffix("\nPaused: Phone battery low") == true)
    }

    func testTimeFormatter() {
        let cal = Calendar.current
        let now = Date()
        let f = ListTimeFormatter(now: now)
        if let y = cal.date(byAdding: .day, value: -1, to: now) { XCTAssertEqual(f.label(y), "Yesterday") }
        if let old = cal.date(byAdding: .day, value: -30, to: now) { XCTAssertFalse(f.label(old).isEmpty) }
    }

    func testSearchModelSections() {
        let c = Conversation(id: "c1", seq: 1, name: "Ann")
        let row = ConversationRow(conversation: c, title: "Ann", snippet: " ", timeLabel: "")
        let empty = ListSearchModel.build(SearchResults(query: "zz", conversations: [], messages: [], capped: false))
        XCTAssertEqual(empty.titles, ["Nothing matches “zz”"])
        let convOnly = ListSearchModel.build(SearchResults(query: "ann", conversations: [row], messages: [], capped: false))
        XCTAssertEqual(convOnly.titles, ["Conversations", "No messages match “ann”"])
        XCTAssertEqual(convOnly.conversationRow(id: "c1"), 1)
        let failed = ListSearchModel.failure("Search failed: boom", query: "x")
        XCTAssertEqual(failed.error, "Search failed: boom")
    }
}
