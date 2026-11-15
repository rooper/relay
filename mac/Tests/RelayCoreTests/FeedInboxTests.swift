import XCTest
@testable import RelayCore

@MainActor
final class FeedInboxTests: XCTestCase {
    typealias F = FeedFixtures

    func testRowsSnippetsOrderArchiveAndBadge() async throws {
        let ann = F.person(2, name: "Ann Fake")
        let ben = F.person(3, name: "Ben Sample")
        let photoMsg = Message(id: "photo", seq: 5, conversationId: "photo-chat", senderId: "p2", ts: F.base - 50,
                               attachments: [Attachment(index: 0, kind: "image")])
        let store = try F.store([
            F.conversation("old-pinned", lastTs: F.base - 10_000_000_000, snippet: "pinned one", fromMe: true, pinned: true),
            F.conversation("group", name: "Weekend", group: true, people: [ann, ben], lastTs: F.base - 100,
                           snippet: "see you", sender: "Ann Fake", unread: true),
            F.conversation("photo-chat", people: [ann], lastTs: F.base - 50, snippet: ""),
            F.conversation("empty", people: [ben], lastTs: 0, snippet: ""),
            F.conversation("muted-unread", lastTs: F.base - 200, unread: true, muted: true),
            F.conversation("archived", lastTs: F.base - 300, status: "archived", unread: true),
            F.conversation("deleted", lastTs: F.base, status: "active"),
        ], [photoMsg])
        try store.updateConversationLocally(id: "deleted") { $0.deleted = true }

        let feed = InboxFeed(store: store)
        XCTAssertEqual(feed.current, .empty, "nothing until the first background build")
        await waitUntil(5, "first snapshot") { feed.current.generation == 1 }
        let s = feed.current
        XCTAssertEqual(s.inbox.map(\.id), ["old-pinned", "photo-chat", "group", "muted-unread", "empty"], "pinned first, then newest")
        XCTAssertEqual(s.archive.map(\.id), ["archived"])
        XCTAssertEqual(s.unreadCount, 1, "muted and archived chats don't count")
        XCTAssertNil(s.error)

        let row = Dictionary(uniqueKeysWithValues: s.inbox.map { ($0.id, $0) })
        XCTAssertEqual(row["old-pinned"]?.snippet, "You: pinned one")
        XCTAssertEqual(row["group"]?.snippet, "Ann Fake: see you")
        XCTAssertEqual(row["group"]?.title, "Weekend")
        XCTAssertEqual(row["photo-chat"]?.snippet, "📷 Photo", "latest attachment fills an empty snippet")
        XCTAssertEqual(row["photo-chat"]?.title, "Ann Fake")
        XCTAssertEqual(row["empty"]?.snippet, " ")
        XCTAssertEqual(row["empty"]?.timeLabel, "", "no timestamp, no label")
        XCTAssertFalse(row["group"]?.timeLabel.isEmpty ?? true)
    }

    func testLongSnippetIsCut() {
        let c = F.conversation("long", group: true, snippet: String(repeating: "word ", count: 1_000), sender: "Ann")
        let s = InboxBuilder.snippet(c)
        XCTAssertTrue(s.hasPrefix("Ann: word word"))
        XCTAssertEqual(s.count, "Ann: ".count + InboxBuilder.snippetLimit + 1)
        XCTAssertTrue(s.hasSuffix("…"))
    }

    func testRelabelsAfterMidnight() async throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/Los_Angeles") ?? .current
        let evening = cal.date(from: DateComponents(year: 2026, month: 11, day: 13, hour: 23, minute: 50)) ?? Date()
        let message = cal.date(from: DateComponents(year: 2026, month: 11, day: 13, hour: 21, minute: 5)) ?? Date()
        let clock = FeedTestClock(evening, calendar: cal)
        let store = try F.store([F.conversation("c", lastTs: Int64(message.timeIntervalSince1970 * 1_000_000))])
        let feed = InboxFeed(store: store, clock: clock.feedClock)
        await waitUntil(5, "first snapshot") { feed.current.generation == 1 }
        let format = FeedFormat(calendar: cal)
        XCTAssertEqual(feed.current.inbox.first?.timeLabel, format.listTime(message, now: evening))
        XCTAssertNotEqual(feed.current.inbox.first?.timeLabel, "Yesterday")

        clock.now = evening.addingTimeInterval(20 * 60)   // 00:10 the next day
        feed.relabelForTesting()
        await waitUntil(5, "relabel") { feed.current.generation == 2 }
        XCTAssertEqual(feed.current.inbox.first?.timeLabel, "Yesterday")

        // Nothing changed since: relabelling again delivers nothing.
        feed.relabelForTesting()
        await settle(0.3)
        XCTAssertEqual(feed.current.generation, 2)
    }

    func testLatestWinsInOrderAndDedupes() async throws {
        let store = try F.store((0..<50).map { F.conversation("c\($0)", seq: 1, lastTs: F.base - Int64($0) * 1_000_000) })
        let feed = InboxFeed(store: store)
        await waitUntil(5, "first snapshot") { feed.current.generation == 1 }
        var seen: [UInt64] = []
        let sub = feed.subscribe { s in seen.append(s.generation) }
        defer { sub.cancel() }

        // 40 commits as fast as the store takes them, off main.
        let finalSnippet = try await Task.detached {
            var snippet = ""
            for i in 0..<40 {
                snippet = "update \(i)"
                var c = F.conversation("c\(i % 50)", seq: Int64(10 + i), lastTs: F.base + Int64(i) * 1_000_000, snippet: snippet)
                c.unread = i % 2 == 0
                try store.apply(SyncPage(conversations: [c], messages: [], next: Int64(10 + i), more: false))
            }
            return snippet
        }.value
        await waitUntil(5, "final state") { feed.current.inbox.first?.conversation.snippet == finalSnippet }
        await settle(0.2)
        XCTAssertFalse(seen.isEmpty)
        XCTAssertEqual(seen, Array(2..<UInt64(2 + seen.count)), "every delivery is the next generation, in order")
        XCTAssertLessThanOrEqual(seen.count, 40)
        let expected = try await Task.detached { try store.writer.read { try LocalStore.fetchConversations($0) } }.value
        XCTAssertEqual(feed.current.inbox.map(\.conversation), expected, "the final snapshot matches the store")
        XCTAssertEqual(feed.latest.value.inbox, feed.current.inbox)

        // A message write that changes no row (snippet already set) delivers nothing.
        let generation = feed.current.generation
        try store.apply(SyncPage(conversations: [], messages: F.messages("c3", count: 5, seqBase: 1_000), next: 2_000, more: false))
        await settle(0.4)
        XCTAssertEqual(feed.current.generation, generation)
        XCTAssertGreaterThan(feed.stats.builds, 1)
        XCTAssertEqual(feed.stats.deliveries, Int(generation))
    }

    func testDatabaseErrorIsVisible() async throws {
        let store = try F.store([F.conversation("c1")])
        let feed = InboxFeed(store: store)
        await waitUntil(5, "first snapshot") { feed.current.generation == 1 }
        // Schema changes don't notify observers; the next message write re-runs the query and it fails.
        try await store.writer.write { db in try db.execute(sql: "DROP TABLE conversation") }
        try store.apply(SyncPage(conversations: [], messages: F.messages("c1", count: 1), next: 2, more: false))
        await waitUntil(5, "error snapshot") { feed.current.error != nil }
        XCTAssertTrue(feed.current.error?.hasPrefix("Local database error:") ?? false)
        XCTAssertEqual(feed.current.inbox.map(\.id), ["c1"], "the last good rows stay up with the error")

        // The table comes back: the feed restarts its observation and the error clears.
        try await store.writer.write { db in
            try db.execute(sql: """
                CREATE TABLE conversation (id TEXT PRIMARY KEY NOT NULL, seq INTEGER NOT NULL, name TEXT NOT NULL,
                    isGroup INTEGER NOT NULL, protocol TEXT NOT NULL, status TEXT NOT NULL, readOnly INTEGER NOT NULL,
                    unread INTEGER NOT NULL, pinned INTEGER NOT NULL, lastTs INTEGER NOT NULL, snippet TEXT NOT NULL,
                    snippetFromMe INTEGER NOT NULL, snippetSender TEXT NOT NULL, avatarColor TEXT NOT NULL,
                    participantsJSON TEXT NOT NULL, deleted INTEGER NOT NULL, markedUnread INTEGER NOT NULL DEFAULT 0,
                    muted INTEGER NOT NULL DEFAULT 0)
                """)
        }
        await waitUntil(5, "recovery") { feed.current.error == nil }
        XCTAssertEqual(feed.current.inbox, [], "the recreated table is empty")
    }

    func testSubscriptionCancelStopsDeliveries() async throws {
        let store = try F.store([F.conversation("c1")])
        let feed = InboxFeed(store: store)
        var count = 0
        let sub = feed.subscribe { _ in count += 1 }
        await waitUntil(5, "first snapshot") { count == 1 }
        sub.cancel()
        try store.apply(SyncPage(conversations: [F.conversation("c1", seq: 2, snippet: "new")], messages: [], next: 2, more: false))
        await waitUntil(5, "second snapshot") { feed.current.generation == 2 }
        XCTAssertEqual(count, 1)
    }
}
