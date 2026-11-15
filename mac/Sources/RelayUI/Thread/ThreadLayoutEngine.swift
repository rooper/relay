import AppKit
import RelayCore

/// What the main thread has on screen, for diffing.
struct ThreadItemKey: Sendable, Hashable {
    var id: String
    var content: Int
    var height: CGFloat
}

/// How to get the table from the applied items to the new ones.
enum ThreadItemsChange: Sendable, Equatable {
    /// Replace everything (first snapshot, other conversation, or a big change).
    case reload
    /// Removals are indexes into the old items, insertions and reloads into the new ones.
    case batch(removed: IndexSet, inserted: IndexSet, reloaded: IndexSet, heightChanged: IndexSet)

    var isEmpty: Bool {
        if case .batch(let r, let i, let c, let h) = self { return r.isEmpty && i.isEmpty && c.isEmpty && h.isEmpty }
        return false
    }
}

struct ThreadLayoutRequest: Sendable {
    var snapshot: ThreadSnapshot
    var bucket: Int
    var previous: [ThreadItemKey]
    var previousConversationId: String?
    var now: Date
}

struct ThreadLayoutResult: Sendable {
    var conversationId: String
    var generation: UInt64
    var bucket: Int
    var items: [ThreadItemLayout]
    /// Item index by row id.
    var index: [String: Int]
    var change: ThreadItemsChange
    var hasEarlier: Bool
    /// Newest incoming message (for mark-read).
    var newestIncomingTs: Int64?
    /// Rows laid out from scratch (cache misses).
    var measuredRows: Int
}

/// Turns snapshots into laid-out rows off the main thread, with a height
/// cache keyed by (row id, content hash, width bucket). Sendable: any thread
/// may call it; the cache is behind a lock.
final class ThreadLayoutEngine: @unchecked Sendable {
    private struct Entry {
        var input: ThreadRowInput
        var item: ThreadItemLayout
        var stamp: UInt64
    }

    private let lock = NSLock()
    private var cache: [ThreadCacheKey: Entry] = [:]
    /// Last-use stamps, kept apart from the entries so trimming sorts small
    /// (key, stamp) pairs instead of copying whole entries under the lock
    /// (that sort once blocked main for 0.5–1.2 s on width changes).
    private var stamps: [ThreadCacheKey: UInt64] = [:]
    private var stamp: UInt64 = 0
    private let cacheLimit: Int
    let detector: NSDataDetector?

    init(cacheLimit: Int = 12_000) {
        self.cacheLimit = cacheLimit
        detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    }

    /// The cache size as of the last change. Has its own lock, held only for a
    /// read or write of one Int: main never waits behind a layout pass.
    private let countLock = NSLock()
    private var publishedCount = 0
    var cachedCount: Int {
        countLock.lock()
        defer { countLock.unlock() }
        return publishedCount
    }

    private func publishCountLocked() {
        let n = cache.count
        countLock.lock()
        publishedCount = n
        countLock.unlock()
    }

    func makeWorker() -> ThreadWorker { ThreadWorker(detector: detector) }

    // MARK: Inputs

    /// The per-row inputs for a snapshot (sender labels, derived strings).
    static func inputs(for snapshot: ThreadSnapshot, now: Date, formatters: ThreadFormatters) -> [ThreadRowInput] {
        let c = snapshot.conversation
        let isGroup = c?.isGroup ?? false
        let readOnly = c?.readOnly ?? false
        var people: [String: Participant] = [:]
        for p in c?.participants ?? [] { people[p.id] = p }
        func label(_ m: Message) -> String {
            if !m.senderName.isEmpty { return m.senderName }
            return people[m.senderId]?.displayName ?? ""
        }
        return snapshot.rows.map { row in
            var input = ThreadRowInput(row: row, isGroup: isGroup, readOnly: readOnly)
            switch row.kind {
            case .timestamp(let date):
                input.derived = formatters.separator(date, now: now)
            case .info:
                break
            case .bubble(let m, let flags, let repliedTo):
                if flags.showSenderName { input.senderLabel = label(m) }
                if let r = repliedTo { input.quoteName = r.fromMe ? "You" : label(r) }
                if m.status == "pending_download" { input.derived = DownloadNote.pending(m, now: now) }
                if m.status == "download_failed" { input.derived = DownloadNote.failed(m) }
                if !m.reactions.isEmpty { input.reactionSummary = ThreadTextTools.reactionSummary(m.reactions, in: c) }
                if isGroup && !m.fromMe && flags.showAvatar {
                    let p = people[m.senderId] ?? Participant(id: m.senderId, name: m.senderName)
                    input.avatar = .participant(p)
                }
            }
            return input
        }
    }

    // MARK: Layout

    /// Lays out a whole snapshot and diffs it against `request.previous`.
    func layout(_ request: ThreadLayoutRequest) -> ThreadLayoutResult {
        let worker = makeWorker()
        let snapshot = request.snapshot
        let inputs = Self.inputs(for: snapshot, now: request.now, formatters: worker.formatters)
        let keys = inputs.map { ThreadCacheKey(id: $0.row.id, content: $0.hashValue, bucket: request.bucket) }
        var items = [ThreadItemLayout?](repeating: nil, count: inputs.count)
        var misses: [Int] = []
        lock.lock()
        stamp &+= 1
        let now = stamp
        for i in inputs.indices {
            if let e = cache[keys[i]], e.input == inputs[i] {
                stamps[keys[i]] = now
                items[i] = e.item
            } else {
                misses.append(i)
            }
        }
        lock.unlock()

        let laid = layoutRows(misses.map { (inputs[$0], keys[$0]) }, worker: worker)
        lock.lock()
        for (n, i) in misses.enumerated() where n < laid.count {
            items[i] = laid[n]
            cache[keys[i]] = Entry(input: inputs[i], item: laid[n], stamp: now)
            stamps[keys[i]] = now
        }
        trimLocked(keep: now)
        publishCountLocked()
        lock.unlock()

        var out: [ThreadItemLayout] = []
        out.reserveCapacity(items.count + 1)
        if snapshot.hasEarlier { out.append(ThreadRowLayouter.earlier(bucket: request.bucket, worker: worker)) }
        out.append(contentsOf: items.compactMap { $0 })

        var newestIncoming: Int64?
        for row in snapshot.rows.reversed() {
            if case .bubble(let m, _, _) = row.kind, !m.fromMe {
                newestIncoming = m.ts
                break
            }
        }
        let change: ThreadItemsChange = request.previousConversationId == snapshot.conversationId
            ? Self.diff(old: request.previous, new: out)
            : .reload
        var index: [String: Int] = [:]
        index.reserveCapacity(out.count)
        for (i, item) in out.enumerated() { index[item.id] = i }
        return ThreadLayoutResult(conversationId: snapshot.conversationId, generation: snapshot.generation,
                                  bucket: request.bucket, items: out, index: index, change: change, hasEarlier: snapshot.hasEarlier,
                                  newestIncomingTs: newestIncoming, measuredRows: misses.count)
    }

    /// Re-lays out `items` at another width with `worker` (the main thread uses this for
    /// the visible rows during live resize). Cached results are reused when the
    /// cache is free; this never waits for the lock: while a background pass
    /// holds it the row is measured uncached (one row: well under a millisecond).
    func relayout(_ item: ThreadItemLayout, bucket: Int, worker: ThreadWorker) -> ThreadItemLayout {
        guard let input = item.input else {
            return item.id == ThreadRowLayouter.earlierId ? ThreadRowLayouter.earlier(bucket: bucket, worker: worker) : item
        }
        let key = ThreadCacheKey(id: item.id, content: item.key.content, bucket: bucket)
        if lock.try() {
            let hit = cache[key].flatMap { $0.input == input ? $0.item : nil }
            lock.unlock()
            if let hit { return hit }
        }
        let laid = ThreadRowLayouter.layout(input, key: key, worker: worker)
        if lock.try() {
            cache[key] = Entry(input: input, item: laid, stamp: stamp)
            stamps[key] = stamp
            publishCountLocked()
            lock.unlock()
        }
        return laid
    }

    private func layoutRows(_ work: [(ThreadRowInput, ThreadCacheKey)], worker: ThreadWorker) -> [ThreadItemLayout] {
        if work.count < 96 {
            return work.map { ThreadRowLayouter.layout($0.0, key: $0.1, worker: worker) }
        }
        // Big batches (older pages, first open of a long window): split across cores,
        // one TextKit stack per chunk.
        let chunks = min(8, max(2, ProcessInfo.processInfo.activeProcessorCount - 1))
        let per = (work.count + chunks - 1) / chunks
        let box = ThreadChunkResults(count: chunks)
        let detector = self.detector
        DispatchQueue.concurrentPerform(iterations: chunks) { c in
            let lo = c * per
            let hi = min(work.count, lo + per)
            guard lo < hi else { return }
            let w = ThreadWorker(detector: detector)
            let part = work[lo..<hi].map { ThreadRowLayouter.layout($0.0, key: $0.1, worker: w) }
            box.set(c, part)
        }
        return box.joined()
    }

    private func trimLocked(keep: UInt64) {
        guard cache.count > cacheLimit else { return }
        // Keep what the latest pass used plus the newest entries; drop the rest.
        let order = stamps.sorted { $0.value > $1.value }
        for (k, s) in order.dropFirst(cacheLimit / 2) where s != keep {
            cache.removeValue(forKey: k)
            stamps.removeValue(forKey: k)
        }
    }

    // MARK: Diff

    static func diff(old: [ThreadItemKey], new: [ThreadItemLayout]) -> ThreadItemsChange {
        if old.isEmpty { return .reload }
        let oldIds = old.map(\.id)
        let newIds = new.map(\.id)
        if oldIds == newIds {
            var reloaded = IndexSet()
            var heights = IndexSet()
            for i in new.indices where i < old.count {
                if old[i].content != new[i].key.content { reloaded.insert(i) }
                if old[i].height != new[i].height { heights.insert(i) }
            }
            return .batch(removed: [], inserted: [], reloaded: reloaded, heightChanged: heights)
        }
        // Trim the common prefix and suffix, then diff the middle.
        var p = 0
        while p < oldIds.count, p < newIds.count, oldIds[p] == newIds[p] { p += 1 }
        var s = 0
        while s < oldIds.count - p, s < newIds.count - p, oldIds[oldIds.count - 1 - s] == newIds[newIds.count - 1 - s] { s += 1 }
        let oldMid = Array(oldIds[p..<(oldIds.count - s)])
        let newMid = Array(newIds[p..<(newIds.count - s)])
        var removed = IndexSet()
        var inserted = IndexSet()
        if oldMid.isEmpty {
            inserted.insert(integersIn: p..<(p + newMid.count))
        } else if newMid.isEmpty {
            removed.insert(integersIn: p..<(p + oldMid.count))
        } else {
            if oldMid.count + newMid.count > 12_000 { return .reload }
            let d = newMid.difference(from: oldMid)
            if d.removals.count + d.insertions.count > 6_000 { return .reload }
            for change in d {
                switch change {
                case .remove(let offset, _, _): removed.insert(p + offset)
                case .insert(let offset, _, _): inserted.insert(p + offset)
                }
            }
        }
        // Ids are unique per snapshot; a duplicate would make the matching below wrong.
        if Set(newIds).count != newIds.count || Set(oldIds).count != oldIds.count { return .reload }
        var reloaded = IndexSet()
        var heights = IndexSet()
        var oi = 0
        var ni = 0
        while oi < old.count, ni < new.count {
            if removed.contains(oi) { oi += 1; continue }
            if inserted.contains(ni) { ni += 1; continue }
            if old[oi].id != new[ni].id { return .reload }
            if old[oi].content != new[ni].key.content { reloaded.insert(ni) }
            if old[oi].height != new[ni].height { heights.insert(ni) }
            oi += 1
            ni += 1
        }
        if removed.count + inserted.count > max(600, new.count) { return .reload }
        return .batch(removed: removed, inserted: inserted, reloaded: reloaded, heightChanged: heights)
    }
}

/// Collects per-chunk results from concurrentPerform.
private final class ThreadChunkResults: @unchecked Sendable {
    private let lock = NSLock()
    private var parts: [[ThreadItemLayout]]

    init(count: Int) { parts = Array(repeating: [], count: count) }

    func set(_ i: Int, _ part: [ThreadItemLayout]) {
        lock.lock()
        if parts.indices.contains(i) { parts[i] = part }
        lock.unlock()
    }

    func joined() -> [ThreadItemLayout] {
        lock.lock()
        defer { lock.unlock() }
        return parts.flatMap { $0 }
    }
}
