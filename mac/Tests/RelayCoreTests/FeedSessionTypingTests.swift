import XCTest
@testable import RelayCore

/// An engine stand-in: no network, state set directly.
@MainActor
final class FeedFakeEngine: SessionSource, TypingSource {
    private let handlers = FeedHandlers<FeedSourceChange>()
    var link: SyncEngine.Link = .connecting { didSet { handlers.notify(.session) } }
    var hubStatus: HubStatus? { didSet { handlers.notify(.session) } }
    var syncError: String? { didSet { handlers.notify(.session) } }
    var lastSyncedAt: Date? { didSet { handlers.notify(.session) } }
    var typing: [String: [String: Date]] = [:] { didSet { handlers.notify(.typing) } }

    func observeChanges(_ onChange: @escaping @MainActor @Sendable (FeedSourceChange) -> Void) -> FeedSubscription {
        handlers.add(onChange)
    }
}

@MainActor
final class FeedSessionTests: XCTestCase {
    func testCoalescesFiftyHertzToFourHertz() async {
        let engine = FeedFakeEngine()
        let feed = SessionFeed(source: engine)
        var times: [Double] = []
        let sub = feed.subscribe { _ in times.append(ProcessInfo.processInfo.systemUptime) }
        defer { sub.cancel() }
        let start = ProcessInfo.processInfo.systemUptime
        for i in 0..<50 {
            engine.hubStatus = HubStatus(state: "connected", backfill: HubStatus.Backfill(running: true, messages: i))
            await settle(0.02)
        }
        let inputSeconds = ProcessInfo.processInfo.systemUptime - start
        await settle(0.4)
        XCTAssertEqual(feed.current.hub?.backfill.messages, 49, "the last state wins")
        XCTAssertGreaterThanOrEqual(times.count, 2)
        XCTAssertLessThanOrEqual(Double(times.count), (inputSeconds / SessionFeed.minInterval).rounded(.up) + 1)
        for (a, b) in zip(times, times.dropFirst()) {
            XCTAssertGreaterThanOrEqual(b - a, SessionFeed.minInterval - 0.01, "at most 4 Hz")
        }
    }

    func testConfigErrorDedupeAndSourceSwap() async {
        let engine = FeedFakeEngine()
        engine.link = .live
        let feed = SessionFeed(source: engine)
        XCTAssertEqual(feed.current.link, .live, "current reflects the source at once")
        var count = 0
        let sub = feed.subscribe { _ in count += 1 }
        defer { sub.cancel() }

        feed.setConfigError("No hub configured. Enter the hub URL and token in Settings.")
        await waitUntil(2, "config error") { count == 1 }
        XCTAssertEqual(feed.current.configError, "No hub configured. Enter the hub URL and token in Settings.")

        engine.link = .live   // same value: no delivery
        feed.setConfigError("No hub configured. Enter the hub URL and token in Settings.")
        await settle(0.4)
        XCTAssertEqual(count, 1)

        let other = FeedFakeEngine()
        other.link = .unreachable("Can't reach hub")
        feed.setSource(other)
        await waitUntil(2, "swap") { feed.current.link == .unreachable("Can't reach hub") }
        engine.syncError = "old engine"   // detached: ignored
        await settle(0.4)
        XCTAssertNil(feed.current.syncError)
        feed.setSource(nil)
        await waitUntil(2, "no source") { feed.current.link == .connecting }
    }

    func testSyncEngineFeedsSessionAndTyping() async throws {
        let engine = SyncEngine(api: APIClient(config: RelayConfig(hubURL: URL(fileURLWithPath: "/dev/null"), token: "t")),
                                store: try LocalStore(path: nil))
        let session = SessionFeed(source: engine)
        let typing = TypingFeed(source: engine)
        var typed: [[String]] = []
        let sub = typing.subscribe(conversationId: "c1") { typed.append($0) }
        defer { sub.cancel() }
        engine.handle(SSEEvent(event: "status", data: #"{"state":"connected","seq":3}"#))
        await waitUntil(2, "status") { session.current.hub?.state == "connected" }
        engine.handle(SSEEvent(event: "typing", data: #"{"conversation_id":"c1","participant_id":"p9","typing":true}"#))
        XCTAssertEqual(typed, [["p9"]])
        XCTAssertEqual(typing.typingParticipants(in: "c1"), ["p9"])
        engine.handle(SSEEvent(event: "typing", data: #"{"conversation_id":"c1","participant_id":"p9","typing":false}"#))
        XCTAssertEqual(typed, [["p9"], []])
        engine.handle(SSEEvent(event: "bogus-shape", data: "{}"))
        engine.handle(SSEEvent(event: "status", data: "not json"))
        // One bad event or failed sync is retried, not shown; a lasting failure is.
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(session.current.syncError)
        for _ in 0..<SyncEngine.syncFailuresShown {
            engine.triggerSync()
            try await Task.sleep(for: .milliseconds(100))
        }
        await waitUntil(5, "lasting failure") { session.current.syncError?.hasPrefix("Sync failed") == true }
    }
}

@MainActor
final class FeedTypingTests: XCTestCase {
    func testNotifiesOnlyTheChangedConversation() {
        let engine = FeedFakeEngine()
        let feed = TypingFeed(source: engine)
        var a: [[String]] = [], b: [[String]] = []
        let s1 = feed.subscribe(conversationId: "a") { a.append($0) }
        let s2 = feed.subscribe(conversationId: "b") { b.append($0) }
        defer { s1.cancel(); s2.cancel() }
        let later = Date().addingTimeInterval(60)
        engine.typing = ["a": ["p2": later, "p1": later]]
        XCTAssertEqual(a, [["p1", "p2"]], "sorted")
        XCTAssertEqual(b, [])
        engine.typing = ["a": ["p2": later, "p1": later], "b": ["p3": later]]
        XCTAssertEqual(a.count, 1, "a's set didn't change")
        XCTAssertEqual(b, [["p3"]])
        engine.typing = ["b": ["p3": later]]
        XCTAssertEqual(a.last, [])
        XCTAssertEqual(feed.typingParticipants(in: "a"), [])
        XCTAssertEqual(feed.typingParticipants(in: "b"), ["p3"])
    }

    func testExpiresWithoutASourceChange() async {
        let engine = FeedFakeEngine()
        let feed = TypingFeed(source: engine)
        var seen: [[String]] = []
        let sub = feed.subscribe(conversationId: "a") { seen.append($0) }
        defer { sub.cancel() }
        engine.typing = ["a": ["p1": Date().addingTimeInterval(0.3)]]
        XCTAssertEqual(seen, [["p1"]])
        await waitUntil(2, "expiry") { seen.count == 2 }
        XCTAssertEqual(seen.last, [])
    }
}
