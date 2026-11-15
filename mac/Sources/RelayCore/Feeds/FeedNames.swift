import Foundation

/// Names for numbers the local store doesn't have a name for (Google
/// Contacts), applied to unnamed participants while the feeds build their
/// snapshots, off the main thread. Setting new names makes every feed that
/// uses this object rebuild its snapshot, so a contact saved in Relay shows
/// its name right away.
///
/// Thread-safe. `set` is O(1): the caller passes a dictionary it already has
/// (GoogleContactsIndex.nameByNumberKey) and decides when it changed.
public final class FeedNames: @unchecked Sendable {
    private let lock = NSLock()
    private var map: [String: String] = [:]
    private var version: UInt64 = 0
    private var nextId = 0
    private var observers: [Int: @Sendable () -> Void] = [:]

    public init(_ names: [String: String] = [:]) {
        map = names
    }

    /// `PhoneNumber.key(number)` → name.
    public var current: [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return map
    }

    /// Bumped by every `set`.
    public var generation: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return version
    }

    /// Replaces the names and tells the feeds (observers run on the caller's thread).
    public func set(_ names: [String: String]) {
        lock.lock()
        map = names
        version &+= 1
        let list = Array(observers.values)
        lock.unlock()
        for o in list { o() }
    }

    /// `onChange` runs after each `set`, on the thread that called it. Keep it
    /// tiny (feeds hop to their own queue).
    public func observe(_ onChange: @escaping @Sendable () -> Void) -> FeedSubscription {
        lock.lock()
        nextId += 1
        let id = nextId
        observers[id] = onChange
        lock.unlock()
        return FeedSubscription { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.observers[id] = nil
            self.lock.unlock()
        }
    }

    // MARK: Applying (pure; call off main)

    /// `c` with unnamed participants named from `names`. A 1:1 chat whose
    /// title is the other person's number (or empty) takes their name; a
    /// group preview sender shown as a number does too.
    public static func apply(_ c: Conversation, _ names: [String: String]) -> Conversation {
        guard !names.isEmpty else { return c }
        var out = c
        var changed = false
        for i in out.participants.indices {
            let p = out.participants[i]
            guard p.name.isEmpty, !p.isMe, let n = name(for: p, names) else { continue }
            out.participants[i].name = n
            changed = true
        }
        if !out.snippetSender.isEmpty, PhoneNumber.looksLikeNumber(out.snippetSender),
           let n = names[PhoneNumber.key(out.snippetSender)], !n.isEmpty {
            out.snippetSender = n
            changed = true
        }
        guard changed else { return c }
        let others = out.otherParticipants
        if !out.isGroup, others.count == 1, let other = others.first, !other.name.isEmpty,
           out.name.isEmpty || isNumberTitle(out.name, of: other) {
            out.name = other.name
        }
        return out
    }

    /// `m` with a sender name that's just a number replaced by its contact name.
    public static func apply(_ m: Message, _ names: [String: String]) -> Message {
        guard !names.isEmpty, !m.fromMe, !m.senderName.isEmpty, PhoneNumber.looksLikeNumber(m.senderName),
              let n = names[PhoneNumber.key(m.senderName)], !n.isEmpty else { return m }
        var out = m
        out.senderName = n
        return out
    }

    /// The contact name for a participant's number, if any.
    public static func name(for p: Participant, _ names: [String: String]) -> String? {
        let key = PhoneNumber.key(p.number.isEmpty ? p.formattedNumber : p.number)
        guard !key.isEmpty, let n = names[key], !n.isEmpty else { return nil }
        return n
    }

    /// The title is the participant's number in some format ("+1 555…", "(555) …").
    static func isNumberTitle(_ title: String, of p: Participant) -> Bool {
        guard PhoneNumber.looksLikeNumber(title) else { return false }
        let key = PhoneNumber.key(title)
        return !key.isEmpty && (key == PhoneNumber.key(p.number) || key == PhoneNumber.key(p.formattedNumber))
    }
}
