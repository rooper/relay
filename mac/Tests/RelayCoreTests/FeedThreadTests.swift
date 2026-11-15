import XCTest
@testable import RelayCore

@MainActor
final class FeedThreadTests: XCTestCase {
    typealias F = FeedFixtures

    private func messageIds(_ s: ThreadSnapshot?) -> [String] {
        (s?.rows ?? []).filter(\.isMessage).map(\.id)
    }

    func testWindowRowsConversationAndPaging() async throws {
        let msgs = F.messages("t", count: 1_000)
        let store = try F.store([F.conversation("t", name: "Thread", group: true)], msgs)
        let feed = ThreadFeed(store: store, conversationId: "t")
        XCTAssertNil(feed.current)
        await waitUntil(5, "first snapshot") { feed.current != nil }
        let s = try XCTUnwrap(feed.current)
        XCTAssertEqual(s.generation, 1)
        XCTAssertEqual(s.reason, .initial)
        XCTAssertEqual(s.conversation?.name, "Thread", "the conversation comes with the rows")
        XCTAssertTrue(s.hasEarlier)
        XCTAssertEqual(messageIds(s), msgs.suffix(300).map(\.id))
        // Same rows as ThreadLayout over the same window.
        let expected = ThreadLayout.items(for: Array(msgs.suffix(300)), isGroup: true).map(\.id)
        XCTAssertEqual(s.rows.map(\.id), expected)
        if case .bubble(_, let flags, _) = s.rows.last?.kind {
            XCTAssertTrue(flags.tail)
        } else {
            XCTFail("last row should be a bubble")
        }

        feed.loadEarlier()
        await waitUntil(5, "older page") { feed.current?.generation == 2 }
        XCTAssertEqual(feed.current?.reason, .older)
        XCTAssertEqual(messageIds(feed.current), msgs.suffix(600).map(\.id))
        XCTAssertEqual(feed.limit, 600)

        for g in [UInt64(3), 4] {
            feed.loadEarlier()
            await waitUntil(5, "page \(g)") { feed.current?.generation == g }
        }
        XCTAssertEqual(messageIds(feed.current).count, 1_000)
        XCTAssertEqual(feed.current?.hasEarlier, false)
        let limit = feed.limit
        feed.loadEarlier()
        XCTAssertEqual(feed.limit, limit, "no-op without hasEarlier")
    }

    func testNewerEditAndStatusReasons() async throws {
        let msgs = F.messages("t", count: 400)
        let store = try F.store([F.conversation("t")], msgs)
        let feed = ThreadFeed(store: store, conversationId: "t")
        await waitUntil(5, "first snapshot") { feed.current != nil }

        // A new incoming message: the window keeps 300, the oldest drops.
        let new = Message(id: "t-new", seq: 5_000, conversationId: "t", senderId: "p1", senderName: "Person 1",
                          ts: msgs[399].ts + 30_000_000, text: "brand new")
        try store.apply(SyncPage(conversations: [], messages: [new], next: 5_000, more: false))
        await waitUntil(5, "newer") { feed.current?.generation == 2 }
        XCTAssertEqual(feed.current?.reason, .newer)
        XCTAssertEqual(messageIds(feed.current).last, "t-new")
        XCTAssertEqual(messageIds(feed.current).count, 300)

        // A reaction in the middle.
        var middle = msgs[250]
        middle.seq = 6_000
        middle.reactions = [Reaction(emoji: "❤️", participantIds: ["p1"])]
        try store.apply(SyncPage(conversations: [], messages: [middle], next: 6_000, more: false))
        await waitUntil(5, "edit") { feed.current?.generation == 3 }
        XCTAssertEqual(feed.current?.reason, .edit)

        // My latest message gets read: a change at the end.
        var mine = msgs[399]
        XCTAssertTrue(mine.fromMe)
        mine.seq = 7_000
        mine.status = "read"
        try store.apply(SyncPage(conversations: [], messages: [mine], next: 7_000, more: false))
        await waitUntil(5, "status") { feed.current?.generation == 4 }
        XCTAssertEqual(feed.current?.reason, .newer)

        // Writes elsewhere re-run the query but deliver nothing.
        try store.apply(SyncPage(conversations: [], messages: F.messages("other", count: 10, seqBase: 8_000), next: 8_100, more: false))
        await settle(0.4)
        XCTAssertEqual(feed.current?.generation, 4)
    }

    func testEnsureLoadedGrowsWindowToTheHit() async throws {
        let msgs = F.messages("t", count: 2_000)
        let store = try F.store([F.conversation("t")], msgs)
        let feed = ThreadFeed(store: store, conversationId: "t")
        await waitUntil(5, "first snapshot") { feed.current != nil }
        feed.ensureLoaded(messageId: "t-m100")
        await waitUntil(5, "hit loaded") { self.messageIds(feed.current).contains("t-m100") }
        XCTAssertEqual(feed.current?.reason, .older)
        XCTAssertEqual(feed.limit, 1_900 + 50, "v1: messages since the hit plus 50")
        let generation = feed.current?.generation
        feed.ensureLoaded(messageId: "t-m1500")   // already inside: nothing to do
        await settle(0.3)
        XCTAssertEqual(feed.current?.generation, generation)
        XCTAssertEqual(feed.limit, 1_950)
    }

    func testRepliesCarryTheQuotedMessage() async throws {
        var msgs = F.messages("t", count: 400)
        msgs[399].replyToId = "t-m398"   // in the window
        msgs[398].replyToId = "t-m5"     // above the window
        msgs[397].replyToId = "gone"     // not in the store
        let store = try F.store([F.conversation("t")], msgs)
        let feed = ThreadFeed(store: store, conversationId: "t")
        await waitUntil(5, "first snapshot") { feed.current != nil }
        var quoted: [String: String?] = [:]
        for row in feed.current?.rows ?? [] {
            if case .bubble(let m, _, let replied) = row.kind, !m.replyToId.isEmpty { quoted.updateValue(replied?.id, forKey: m.id) }
        }
        XCTAssertEqual(quoted["t-m399"], "t-m398")
        XCTAssertEqual(quoted["t-m398"], "t-m5")
        XCTAssertEqual(quoted["t-m397"], .some(nil))
    }

    func testMissingConversationAndEmptyThread() async throws {
        let store = try F.store([])
        let feed = ThreadFeedProvider(store: store).threadFeed(conversationId: "nope")
        await waitUntil(5, "first snapshot") { feed.current != nil }
        XCTAssertNil(feed.current?.conversation)
        XCTAssertEqual(feed.current?.rows, [])
        XCTAssertEqual(feed.current?.conversationId, "nope")
        try store.apply(SyncPage(conversations: [F.conversation("nope")], messages: F.messages("nope", count: 3), next: 5, more: false))
        await waitUntil(5, "messages arrive") { feed.current?.generation == 2 }
        XCTAssertEqual(feed.current?.reason, .newer)
        XCTAssertNotNil(feed.current?.conversation)
    }

    func testClassify() {
        func rows(_ ids: [Int], status: Int? = nil) -> [ThreadRow] {
            ids.map { i in
                var flags = BubbleFlags()
                if i == status { flags.statusLine = "Read" }
                let m = Message(id: "m\(i)", seq: Int64(i), conversationId: "c", ts: Int64(i))
                return ThreadRow(id: m.id, kind: .bubble(m, flags, repliedTo: nil))
            }
        }
        XCTAssertEqual(ThreadBuilder.classify(old: nil, new: rows([1])), .initial)
        XCTAssertEqual(ThreadBuilder.classify(old: rows([]), new: rows([1])), .newer)
        XCTAssertEqual(ThreadBuilder.classify(old: rows([1, 2, 3]), new: rows([1, 2, 3, 4])), .newer)
        XCTAssertEqual(ThreadBuilder.classify(old: rows([1, 2, 3]), new: rows([2, 3, 4])), .newer, "full window drops the oldest")
        XCTAssertEqual(ThreadBuilder.classify(old: rows([3, 4]), new: rows([1, 2, 3, 4])), .older)
        XCTAssertEqual(ThreadBuilder.classify(old: rows([2, 3]), new: rows([1, 2, 3, 4])), .edit, "older and newer at once")
        XCTAssertEqual(ThreadBuilder.classify(old: rows([1, 2, 3]), new: rows([1, 3])), .edit, "a delete")
        XCTAssertEqual(ThreadBuilder.classify(old: rows([1, 2, 3], status: 2), new: rows([1, 2, 3], status: 3)), .newer)
        XCTAssertEqual(ThreadBuilder.classify(old: rows([1, 2, 3]), new: rows([1, 2, 3])), .edit)
    }
}
