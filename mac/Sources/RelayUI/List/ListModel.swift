import Foundation
import RelayCore

/// What the conversation table shows, built from an InboxSnapshot and the
/// sidebar's modes. Immutable and Sendable: large ones are built off main.
struct ListModel: Sendable {
    /// Increases with every model the sidebar applies.
    var serial: UInt64
    var generation: UInt64
    var showingArchive: Bool
    var unreadOnly: Bool
    var composing: Bool
    /// Every conversation the sidebar lists, in order (pinned first): the
    /// order ⌃Tab walks and the empty-state check.
    var visible: [ConversationRow]
    /// Pinned grid tiles (empty when the grid isn't shown).
    var pinned: [ConversationRow]
    /// Conversations shown as table rows, after the header rows.
    var rows: [ConversationRow]
    /// Conversation id -> index in `rows`.
    var rowIndex: [String: Int]
    /// Conversation id -> index in `visible`.
    var visibleIndex: [String: Int]

    static let newMessageKey = "\u{0}new-message"
    static let pinnedKey = "\u{0}pinned"

    static let empty = ListModel(serial: 0, generation: 0, showingArchive: false, unreadOnly: false, composing: false,
                                 visible: [], pinned: [], rows: [], rowIndex: [:], visibleIndex: [:])

    var hasPinnedGrid: Bool { !pinned.isEmpty }
    var headerCount: Int { (composing ? 1 : 0) + (hasPinnedGrid ? 1 : 0) }
    var numberOfRows: Int { headerCount + rows.count }
    var newMessageRow: Int? { composing ? 0 : nil }
    var pinnedRow: Int? { hasPinnedGrid ? (composing ? 1 : 0) : nil }

    enum Item: Equatable {
        case newMessage
        case pinnedGrid
        case conversation(ConversationRow)
    }

    func item(at row: Int) -> Item? {
        if row == newMessageRow { return .newMessage }
        if row == pinnedRow { return .pinnedGrid }
        let i = row - headerCount
        guard i >= 0, i < rows.count else { return nil }
        return .conversation(rows[i])
    }

    func conversationRow(at row: Int) -> ConversationRow? {
        if case .conversation(let r)? = item(at: row) { return r }
        return nil
    }

    /// Table row of a conversation listed as a row (nil for pinned tiles and absent ids).
    func tableRow(of id: String) -> Int? {
        rowIndex[id].map { $0 + headerCount }
    }

    func isPinnedTile(_ id: String) -> Bool { pinned.contains { $0.id == id } }

    /// Diff keys, one per table row.
    var keys: [String] {
        var k: [String] = []
        k.reserveCapacity(numberOfRows)
        if composing { k.append(Self.newMessageKey) }
        if hasPinnedGrid { k.append(Self.pinnedKey) }
        for r in rows { k.append(r.id) }
        return k
    }

    /// v1 visibleConversations + the pinned-grid rule (inbox only, not unread-only).
    static func build(serial: UInt64, inputs: ListInputs) -> ListModel {
        let base = inputs.showingArchive ? inputs.archive : inputs.inbox
        let visible = inputs.unreadOnly ? base.filter(\.conversation.unread) : base
        let grid = !inputs.showingArchive && !inputs.unreadOnly
        let pinned = grid ? visible.filter(\.conversation.pinned) : []
        let rows = grid && !pinned.isEmpty ? visible.filter { !$0.conversation.pinned } : visible
        var rowIndex: [String: Int] = [:]
        rowIndex.reserveCapacity(rows.count)
        for (i, r) in rows.enumerated() where rowIndex[r.id] == nil { rowIndex[r.id] = i }
        var visibleIndex: [String: Int] = [:]
        visibleIndex.reserveCapacity(visible.count)
        for (i, r) in visible.enumerated() where visibleIndex[r.id] == nil { visibleIndex[r.id] = i }
        return ListModel(serial: serial, generation: inputs.generation, showingArchive: inputs.showingArchive,
                         unreadOnly: inputs.unreadOnly, composing: inputs.composing, visible: visible,
                         pinned: pinned, rows: rows, rowIndex: rowIndex, visibleIndex: visibleIndex)
    }

    /// The next model plus how to get the table from `base` to it.
    static func plan(from base: ListModel, inputs: ListInputs, limit: Int = ListChange.incrementalLimit) -> ListPlan {
        let model = build(serial: base.serial &+ 1, inputs: inputs)
        let change = ListChange.between(old: base.keys, new: model.keys, limit: limit)
        return ListPlan(baseSerial: base.serial, model: model, change: change)
    }
}

/// Everything a ListModel is built from.
struct ListInputs: Sendable, Equatable {
    var generation: UInt64
    var inbox: [ConversationRow]
    var archive: [ConversationRow]
    var showingArchive: Bool
    var unreadOnly: Bool
    var composing: Bool

    var size: Int { max(inbox.count, archive.count) }
}

struct ListPlan: Sendable {
    var baseSerial: UInt64
    var model: ListModel
    var change: ListChange
}

/// How the table's rows change between two models.
enum ListChange: Sendable, Equatable {
    /// Same rows in the same order (contents may differ: reconfigure visible cells).
    case none
    /// Remove `removals` (old row indexes), then insert `insertions` (new row
    /// indexes). Moves appear in both. `count` = removes + inserts + moves.
    case steps(removals: IndexSet, insertions: IndexSet, count: Int)
    /// Too many changes: reloadData (keeping the selection and scroll anchor).
    case reload

    /// "Small structural diffs" the table animates instead of reloading.
    static let incrementalLimit = 10

    static func between(old: [String], new: [String], limit: Int) -> ListChange {
        if old == new { return .none }
        if old.isEmpty || new.isEmpty {
            return abs(old.count - new.count) <= limit ? stepsAll(old: old.count, new: new.count) : .reload
        }
        // Cheap bound first: the count difference alone can exceed the limit.
        if abs(old.count - new.count) > limit { return .reload }
        var oldIndex: [String: Int] = [:]
        oldIndex.reserveCapacity(old.count)
        for (i, k) in old.enumerated() { oldIndex[k] = i }
        var newIndex: [String: Int] = [:]
        newIndex.reserveCapacity(new.count)
        for (i, k) in new.enumerated() { newIndex[k] = i }
        // Duplicate ids can't be diffed by identity.
        guard oldIndex.count == old.count, newIndex.count == new.count else { return .reload }

        var removals = IndexSet()
        for (i, k) in old.enumerated() where newIndex[k] == nil {
            removals.insert(i)
            if removals.count > limit { return .reload }
        }
        var insertions = IndexSet()
        for (j, k) in new.enumerated() where oldIndex[k] == nil {
            insertions.insert(j)
            if removals.count + insertions.count > limit { return .reload }
        }
        // Old positions of the kept rows, in new order. Rows on the longest
        // increasing run stay put; every other kept row moved.
        var keptNew: [Int] = []
        var keptOld: [Int] = []
        keptNew.reserveCapacity(new.count)
        keptOld.reserveCapacity(new.count)
        for (j, k) in new.enumerated() {
            if let i = oldIndex[k] {
                keptNew.append(j)
                keptOld.append(i)
            }
        }
        let stay = longestIncreasing(keptOld)
        let moves = keptOld.count - stay.count
        let count = removals.count + insertions.count + moves
        if count > limit { return .reload }
        if moves > 0 {
            var stayMask = [Bool](repeating: false, count: keptOld.count)
            for s in stay { stayMask[s] = true }
            for (n, staying) in stayMask.enumerated() where !staying {
                removals.insert(keptOld[n])
                insertions.insert(keptNew[n])
            }
        }
        return .steps(removals: removals, insertions: insertions, count: count)
    }

    private static func stepsAll(old: Int, new: Int) -> ListChange {
        .steps(removals: IndexSet(integersIn: 0..<old), insertions: IndexSet(integersIn: 0..<new), count: old + new)
    }

    /// Positions (into `a`) of one longest strictly increasing subsequence. O(n log n).
    static func longestIncreasing(_ a: [Int]) -> [Int] {
        guard !a.isEmpty else { return [] }
        var tailsValue: [Int] = []
        var tailsPos: [Int] = []
        var prev = [Int](repeating: -1, count: a.count)
        for (i, v) in a.enumerated() {
            var lo = 0
            var hi = tailsValue.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if tailsValue[mid] < v { lo = mid + 1 } else { hi = mid }
            }
            if lo > 0 { prev[i] = tailsPos[lo - 1] }
            if lo == tailsValue.count {
                tailsValue.append(v)
                tailsPos.append(i)
            } else {
                tailsValue[lo] = v
                tailsPos[lo] = i
            }
        }
        var out: [Int] = []
        out.reserveCapacity(tailsPos.count)
        var k = tailsPos.last ?? -1
        while k >= 0 {
            out.append(k)
            k = prev[k]
        }
        return out.reversed()
    }
}
