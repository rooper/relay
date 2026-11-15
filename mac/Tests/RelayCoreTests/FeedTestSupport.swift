import Foundation
import XCTest
@testable import RelayCore

/// Helpers shared by the Feed*Tests.
enum FeedFixtures {
    static let me = Participant(id: "me", name: "Me", number: "+15550000000", isMe: true)
    static let base: Int64 = 1_780_000_000_000_000   // µs

    static func person(_ i: Int, name: String? = nil) -> Participant {
        Participant(id: "p\(i)", name: name ?? "Person \(i)", number: String(format: "+1555010%04d", i), avatarColor: "#1e88e5")
    }

    static func conversation(_ id: String, seq: Int64 = 1, name: String = "", group: Bool = false, people: [Participant]? = nil,
                             lastTs: Int64 = base, snippet: String = "hi", fromMe: Bool = false, sender: String = "",
                             status: String = "active", unread: Bool = false, pinned: Bool = false, muted: Bool = false) -> Conversation {
        Conversation(id: id, seq: seq, name: name, isGroup: group, status: status, unread: unread, pinned: pinned,
                     lastTs: lastTs, snippet: snippet, snippetFromMe: fromMe, snippetSender: sender,
                     participants: [me] + (people ?? [person(1)]), muted: muted)
    }

    /// `count` messages oldest first, one a minute, ids "<cid>-m<j>".
    static func messages(_ cid: String, count: Int, start: Int64 = base - 100_000 * 60_000_000, seqBase: Int64 = 0) -> [Message] {
        (0..<count).map { j in
            let fromMe = j % 3 == 0
            return Message(id: "\(cid)-m\(j)", seq: seqBase + Int64(j + 1), conversationId: cid, senderId: fromMe ? "me" : "p1",
                           senderName: fromMe ? "" : "Person 1", fromMe: fromMe, ts: start + Int64(j) * 60_000_000,
                           status: fromMe ? "delivered" : "received", text: "message \(j)")
        }
    }

    static func store(_ conversations: [Conversation], _ messages: [Message] = []) throws -> LocalStore {
        let store = try LocalStore(path: nil)
        try store.apply(SyncPage(conversations: conversations, messages: messages, next: 1, more: false))
        return store
    }
}

/// A mutable clock for crossing midnight in tests.
final class FeedTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date
    let calendar: Calendar

    init(_ date: Date, calendar: Calendar) {
        self.date = date
        self.calendar = calendar
    }

    var now: Date {
        get { lock.lock(); defer { lock.unlock() }; return date }
        set { lock.lock(); date = newValue; lock.unlock() }
    }

    var feedClock: FeedClock {
        let cal = calendar
        return FeedClock(now: { [unowned self] in self.now }, calendar: { cal })
    }
}

extension XCTestCase {
    /// Lets the main actor run until `condition` holds (or `timeout` passes).
    @MainActor
    func waitUntil(_ timeout: Double = 5, _ what: String = "", file: StaticString = #filePath, line: UInt = #line,
                   _ condition: () -> Bool) async {
        let end = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < end {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        if !condition() { XCTFail("timed out waiting \(what)", file: file, line: line) }
    }

    /// Lets the main actor run for `seconds`.
    @MainActor
    func settle(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
    }
}
