import RelayCore
import RelayLab
@testable import RelayUI
import XCTest

final class ContractTests: XCTestCase {
    func testAvatarKeyInitials() {
        XCTAssertEqual(AvatarKey.initials("ann fake"), "AF")
        XCTAssertEqual(AvatarKey.initials("+1 555"), "")
        XCTAssertEqual(AvatarKey.initials("Cher"), "C")
    }

    func testSyntheticIsDeterministic() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let a = Synthetic.conversations(count: 50, seed: 7, now: now)
        let b = Synthetic.conversations(count: 50, seed: 7, now: now)
        XCTAssertEqual(a.map(\.participants), b.map(\.participants))
        XCTAssertEqual(Synthetic.messages(for: a[4], count: 100), Synthetic.messages(for: b[4], count: 100))
    }

    func testFeedSubscriptionCancelsOnce() {
        final class Counter: @unchecked Sendable { var n = 0 }
        let c = Counter()
        let sub = FeedSubscription { c.n += 1 }
        sub.cancel()
        sub.cancel()
        XCTAssertEqual(c.n, 1)
    }
}

// Compile-time guard: Swift 6 code must be able to conform to every feed
// protocol (RelayCore is Swift 5 mode; handler types need explicit @Sendable).
@MainActor private final class ContractInboxFake: InboxFeeding {
    var current: InboxSnapshot { .empty }
    func subscribe(_ onChange: @escaping @MainActor @Sendable (InboxSnapshot) -> Void) -> FeedSubscription { FeedSubscription {} }
}
@MainActor private final class ContractThreadFake: ThreadFeeding {
    let conversationId = "c"
    var current: ThreadSnapshot? { nil }
    func subscribe(_ onChange: @escaping @MainActor @Sendable (ThreadSnapshot) -> Void) -> FeedSubscription { FeedSubscription {} }
    func loadEarlier() {}
    func ensureLoaded(messageId: String) {}
}
@MainActor private final class ContractSessionFake: SessionFeeding {
    var current: SessionSnapshot { .initial }
    func subscribe(_ onChange: @escaping @MainActor @Sendable (SessionSnapshot) -> Void) -> FeedSubscription { FeedSubscription {} }
}
@MainActor private final class ContractTypingFake: TypingFeeding {
    func typingParticipants(in conversationId: String) -> [String] { [] }
    func subscribe(conversationId: String, _ onChange: @escaping @MainActor @Sendable ([String]) -> Void) -> FeedSubscription { FeedSubscription {} }
}
@MainActor private final class ContractPeopleFake: PeopleProviding {
    var current: PeopleSnapshot { .empty }
    func subscribe(_ onChange: @escaping @MainActor @Sendable (PeopleSnapshot) -> Void) -> FeedSubscription { FeedSubscription {} }
    func refresh() {}
    func search(_ query: String, excluding: Set<String>) async -> [Person] { [] }
    func conversation(with people: [Person]) async -> Conversation? { nil }
}
