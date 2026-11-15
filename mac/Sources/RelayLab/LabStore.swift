import Foundation
import RelayCore

/// A throwaway on-disk LocalStore full of Synthetic data, for scenarios that
/// need the real database (feeds, sync floods). Seeding and floods run off
/// the main thread. The directory is deleted when the LabStore goes away.
public final class LabStore: Sendable {
    public struct Config: Sendable {
        /// Conversations in total, including the pathological ones.
        public var conversations: Int
        /// Messages in total, including the pathological ones (≥ 1 per conversation).
        public var messages: Int
        /// Add `Synthetic.fuzz` (c8 shape, 50-person group, 200 reactions, huge images, replies, texts, big thread).
        public var fuzz: Bool
        /// Messages in `Synthetic.FuzzID.big`.
        public var bigThread: Int
        public var seed: UInt64
        public var now: Date

        public init(conversations: Int = 1_600, messages: Int = 35_000, fuzz: Bool = true, bigThread: Int = 10_000,
                    seed: UInt64 = 1, now: Date = Date()) {
            self.conversations = conversations
            self.messages = messages
            self.fuzz = fuzz
            self.bigThread = bigThread
            self.seed = seed
            self.now = now
        }

        /// A real inbox's scale: 1,600 conversations / 35k messages (incl. a 10k-message thread).
        public static var full: Config { Config() }
    }

    public struct FloodResult: Sendable {
        public var pages: Int
        public var messages: Int
        public var seconds: Double
        public var maxPageMs: Double
        public var averagePageMs: Double
    }

    public let store: LocalStore
    public let directory: URL
    /// Seeded conversation ids, newest first.
    public let conversationIds: [String]
    public let seededMessages: Int
    /// Wall time of the seeding transaction.
    public let seedSeconds: Double
    private let state: State

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var conversations: [String: Conversation]
        var nextSeq: Int64 = 100_000_000
        var nextTs: Int64
        var floods = 0
        var rng: SplitMix64

        init(conversations: [String: Conversation], now: Date, seed: UInt64) {
            self.conversations = conversations
            nextTs = Int64(now.timeIntervalSince1970 * 1_000_000)
            rng = SplitMix64(seed: seed ^ 0xF100D)
        }
    }

    private init(store: LocalStore, directory: URL, conversations: [Conversation], messages: Int, seconds: Double, config: Config) {
        self.store = store
        self.directory = directory
        conversationIds = conversations.map(\.id)
        seededMessages = messages
        seedSeconds = seconds
        state = State(conversations: Dictionary(conversations.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }),
                      now: config.now, seed: config.seed)
    }

    deinit {
        // The pool may still be open; unlinking open SQLite files is fine.
        try? FileManager.default.removeItem(at: directory)
    }

    /// Creates and seeds a store off the main thread (one transaction).
    public static func make(_ config: Config = .full) async throws -> LabStore {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<LabStore, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(with: Result { try build(config) })
            }
        }
    }

    private static func build(_ config: Config) throws -> LabStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("relay-lab-\(UUID().uuidString)", isDirectory: true)
        let store = try LocalStore(path: dir.appendingPathComponent("relay.sqlite").path)
        let fuzz = config.fuzz ? Synthetic.fuzz(now: config.now, bigThread: config.bigThread) : []
        let regularCount = max(0, config.conversations - fuzz.count)
        let regular = Synthetic.conversations(count: regularCount, seed: config.seed, now: config.now)
        let fuzzMessages = fuzz.reduce(0) { $0 + $1.messages.count }
        let budget = max(regularCount, config.messages - fuzzMessages)
        // Recent conversations hold most of the history (1/(1 + i/40) weights).
        let weights = (0..<regularCount).map { 1.0 / (1.0 + Double($0) / 40.0) }
        let total = weights.reduce(0, +)
        var counts = weights.map { max(1, Int(Double(budget) * $0 / max(total, 1))) }
        var short = budget - counts.reduce(0, +)
        var i = 0
        while short > 0 && !counts.isEmpty { counts[i % counts.count] += 1; short -= 1; i += 1 }

        var messages: [Message] = []
        messages.reserveCapacity(budget + fuzzMessages)
        for (k, c) in regular.enumerated() where k < counts.count {
            messages += Synthetic.messages(for: c, count: counts[k], seed: config.seed &+ 2)
        }
        var conversations = regular
        for s in fuzz {
            conversations.append(s.conversation)
            messages += s.messages
        }
        conversations.sort { $0.lastTs > $1.lastTs }
        let t0 = ProcessInfo.processInfo.systemUptime
        try store.apply(SyncPage(conversations: conversations, messages: messages, next: Int64(messages.count), more: false))
        let seconds = ProcessInfo.processInfo.systemUptime - t0
        return LabStore(store: store, directory: dir, conversations: conversations, messages: messages.count,
                        seconds: seconds, config: config)
    }

    /// Simulates a sync flood: `count` pages of `size` new messages through
    /// `LocalStore.apply` (one transaction per page, like SyncEngine), off
    /// main. Every message moves its conversation to the top with a new
    /// snippet; every 10th goes to one of `focus` (e.g. the open thread).
    /// `pause` seconds between pages; `onPage(index)` after each commit.
    public func applySyncPages(count: Int, size: Int, focus: [String] = [], pause: Double = 0,
                               onPage: (@Sendable (Int) -> Void)? = nil) async throws -> FloodResult {
        let state = self.state
        let store = self.store
        let ids = conversationIds
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<FloodResult, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(with: Result {
                    let t0 = ProcessInfo.processInfo.systemUptime
                    var pageMs: [Double] = []
                    for p in 0..<count {
                        let page = Self.makePage(state: state, ids: ids, focus: focus, size: size, more: p < count - 1)
                        let a = ProcessInfo.processInfo.systemUptime
                        try store.apply(page)
                        pageMs.append((ProcessInfo.processInfo.systemUptime - a) * 1000)
                        onPage?(p)
                        if pause > 0 { Thread.sleep(forTimeInterval: pause) }
                    }
                    return FloodResult(pages: count, messages: count * size, seconds: ProcessInfo.processInfo.systemUptime - t0,
                                       maxPageMs: pageMs.max() ?? 0,
                                       averagePageMs: pageMs.isEmpty ? 0 : pageMs.reduce(0, +) / Double(pageMs.count))
                })
            }
        }
    }

    /// The conversation as the flood last wrote it.
    public func conversation(_ id: String) -> Conversation? {
        state.lock.lock()
        defer { state.lock.unlock() }
        return state.conversations[id]
    }

    private static func makePage(state: State, ids: [String], focus: [String], size: Int, more: Bool) -> SyncPage {
        state.lock.lock()
        defer { state.lock.unlock() }
        state.floods += 1
        let flood = state.floods
        var touched: [String: Conversation] = [:]
        var msgs: [Message] = []
        msgs.reserveCapacity(size)
        for k in 0..<size {
            let cid: String?
            if !focus.isEmpty && k % 10 == 0 {
                cid = focus[(k / 10) % focus.count]
            } else {
                cid = ids.randomElement(using: &state.rng)
            }
            guard let cid, var c = touched[cid] ?? state.conversations[cid] else { continue }
            state.nextSeq += 1
            state.nextTs += Int64.random(in: 1_000...400_000, using: &state.rng)
            let others = c.otherParticipants
            let fromMe = others.isEmpty || Int.random(in: 0..<4, using: &state.rng) == 0
            let sender = fromMe ? Synthetic.me : others[Int.random(in: 0..<others.count, using: &state.rng)]
            let text = "flood \(flood) message \(k): " + Synthetic.sentence(&state.rng)
            msgs.append(Message(id: "flood\(flood)-\(k)", seq: state.nextSeq, conversationId: cid, senderId: sender.id,
                                senderName: fromMe ? "" : sender.name, fromMe: fromMe, ts: state.nextTs,
                                status: fromMe ? "delivered" : "received", protocol: c.protocol, text: text))
            state.nextSeq += 1
            c.seq = state.nextSeq
            c.lastTs = state.nextTs
            c.snippet = text
            c.snippetFromMe = fromMe
            c.snippetSender = fromMe ? "" : sender.displayName
            if !fromMe && Int.random(in: 0..<3, using: &state.rng) == 0 { c.unread = true }
            touched[cid] = c
        }
        for (id, c) in touched { state.conversations[id] = c }
        return SyncPage(conversations: Array(touched.values), messages: msgs, next: state.nextSeq, more: more)
    }
}
