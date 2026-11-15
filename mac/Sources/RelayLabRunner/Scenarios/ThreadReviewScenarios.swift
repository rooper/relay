import AppKit
import RelayCore
import RelayLab
import RelayUI

// Independent review (copy review-a): adversarial thread scenarios.

/// A feed whose message list can be replaced wholesale (deletes, reorders, edits).
@MainActor
final class ThreadReviewFeed: ThreadFeeding {
    let conversationId: String
    private(set) var current: ThreadSnapshot?
    var conversation: Conversation
    var all: [Message]
    var limit: Int
    var error: String?
    private var handlers: [Int: @MainActor @Sendable (ThreadSnapshot) -> Void] = [:]
    private var next = 0
    private var generation: UInt64 = 0
    private var building = false
    private var dirty = false
    private(set) var loadEarlierCalls = 0

    init(conversation: Conversation, messages: [Message], limit: Int = 300) {
        conversationId = conversation.id
        self.conversation = conversation
        all = messages
        self.limit = limit
        rebuild()
    }

    func subscribe(_ onChange: @escaping @MainActor @Sendable (ThreadSnapshot) -> Void) -> FeedSubscription {
        let id = next
        next += 1
        handlers[id] = onChange
        return FeedSubscription { [weak self] in ThreadFakes.onMain { self?.handlers[id] = nil } }
    }

    func loadEarlier() {
        loadEarlierCalls += 1
        guard all.count > limit else { return }
        limit += 300
        rebuild()
    }

    func ensureLoaded(messageId: String) {
        guard let i = all.lastIndex(where: { $0.id == messageId }) else { return }
        if all.count - i + 20 > limit {
            limit = all.count - i + 50
            rebuild()
        }
    }

    func rebuild() {
        if building {
            dirty = true
            return
        }
        building = true
        generation += 1
        let gen = generation, msgs = all, lim = limit, conv = conversation, err = error
        Task.detached(priority: .userInitiated) { [weak self] in
            let snap = ThreadFakes.buildSnapshot(conv, msgs, limit: lim, generation: gen, reason: .edit, error: err)
            await MainActor.run { [weak self] in self?.deliver(snap) }
        }
    }

    private func deliver(_ s: ThreadSnapshot) {
        building = false
        current = s
        for k in handlers.keys.sorted() { handlers[k]?(s) }
        if dirty {
            dirty = false
            rebuild()
        }
    }
}

/// Random interleaving of appends, edits, deletes, typing, resizes (plain and
/// live), scrolls, highlights, paging, error/read-only toggles and ⌘T, with an
/// audit after every burst. Any AppKit exception crashes the lab.
struct ThreadReviewChaosScenario: LabScenario {
    let name = "review-thread-chaos"
    var timeout: Double { 300 }

    func run(_ lab: LabContext) async throws {
        await ThreadLab.prewarm()
        let c = ThreadFakes.conversation(id: "chaos", people: 5)
        let base = await Task.detached { Synthetic.messages(for: c, count: 1_200) }.value
        guard let media = ThreadFakes.Media() else { throw LabFailure("media") }
        media.delay = 0.01
        let window = lab.makeWindow(size: NSSize(width: 760, height: 700))
        window.showOffscreen()
        let feed = ThreadReviewFeed(conversation: c, messages: base)
        let typing = ThreadFakes.Typing()
        let actions = ThreadFakes.Actions()
        let presenter = ThreadFakes.Presenter()
        let vc = ThreadViewController(feed: feed, typing: typing, media: media, actions: actions, presenter: presenter)
        ThreadLab.install(vc, in: window)
        var rng = SplitMix64(seed: UInt64(ProcessInfo.processInfo.environment["REVIEW_SEED"] ?? "2026") ?? 2026)
        var ts = base.last?.ts ?? 0
        var n = 0
        var ops: [String: Int] = [:]

        func settle() async -> Bool {
            let start = ProcessInfo.processInfo.systemUptime
            while ProcessInfo.processInfo.systemUptime - start < 5 {
                let s = vc.debugState
                if !s.layoutPending, let cur = feed.current, cur.generation == s.appliedGeneration {
                    try? await Task.sleep(nanoseconds: 40_000_000)
                    return true
                }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            return false
        }

        lab.step("open")
        _ = await settle()
        var liveResizing = false
        for burst in 0..<60 {
            lab.step("burst-\(burst)")
            let k = Int.random(in: 3...12, using: &rng)
            for _ in 0..<k {
                let op = Int.random(in: 0..<17, using: &rng)
                switch op {
                case 0, 1:
                    let count = Int.random(in: 1...4, using: &rng)
                    for _ in 0..<count {
                        let m = ThreadFakes.newMessage(c, n: n, after: ts, rng: &rng)
                        n += 1
                        ts = m.ts
                        feed.all.append(m)
                    }
                    feed.rebuild(); ops["append", default: 0] += 1
                case 2:
                    if !feed.all.isEmpty {
                        let i = Int.random(in: max(0, feed.all.count - 400)..<feed.all.count, using: &rng)
                        var m = feed.all[i]
                        m.reactions = m.reactions.isEmpty ? [Reaction(emoji: "❤️", participantIds: ["me"], fromMe: true)] : []
                        feed.all[i] = m
                        feed.rebuild(); ops["react", default: 0] += 1
                    }
                case 3:
                    if !feed.all.isEmpty {
                        let i = Int.random(in: max(0, feed.all.count - 400)..<feed.all.count, using: &rng)
                        feed.all.remove(at: i)
                        feed.rebuild(); ops["delete", default: 0] += 1
                    }
                case 4:
                    if feed.all.count > 30 {
                        let i = Int.random(in: (feed.all.count - 30)..<feed.all.count, using: &rng)
                        var m = feed.all[i]
                        m.text = m.text.count > 200 ? "short" : String(repeating: m.text + " ", count: 8)
                        feed.all[i] = m
                        feed.rebuild(); ops["retext", default: 0] += 1
                    }
                case 5:
                    let on = typing.typingParticipants(in: c.id).isEmpty
                    typing.set(on ? [c.otherParticipants.first?.id ?? "p"] : [], in: c.id); ops["typing", default: 0] += 1
                case 6:
                    let w = CGFloat(Int.random(in: 300...1300, using: &rng))
                    let h = CGFloat(Int.random(in: 260...900, using: &rng))
                    window.resize(to: NSSize(width: w, height: h)); ops["resize", default: 0] += 1
                case 7:
                    if liveResizing { vc.view.viewDidEndLiveResize() } else { vc.view.viewWillStartLiveResize() }
                    liveResizing.toggle(); ops["live", default: 0] += 1
                case 8:
                    let s = vc.debugState
                    vc.debugScroll(toY: CGFloat.random(in: 0...max(1, s.documentHeight), using: &rng)); ops["scroll", default: 0] += 1
                case 9:
                    vc.debugScroll(toY: 0); ops["top", default: 0] += 1
                case 10:
                    if !feed.all.isEmpty {
                        let i = Int.random(in: 0..<feed.all.count, using: &rng)
                        vc.highlight(messageId: feed.all[i].id); ops["highlight", default: 0] += 1
                    }
                case 11:
                    feed.error = feed.error == nil ? "Database error: disk I/O error (synthetic) " + String(repeating: "x", count: Int.random(in: 0...200, using: &rng)) : nil
                    feed.rebuild(); ops["error", default: 0] += 1
                case 12:
                    feed.conversation.readOnly.toggle()
                    feed.rebuild(); ops["readOnly", default: 0] += 1
                case 13:
                    vc.reactToLatest(); ops["cmdT", default: 0] += 1
                case 14:
                    // Reorder: a message's timestamp jumps (phone clock fix).
                    if feed.all.count > 50 {
                        let i = Int.random(in: (feed.all.count - 50)..<feed.all.count, using: &rng)
                        let m = feed.all.remove(at: i)
                        feed.all.insert(m, at: Int.random(in: (feed.all.count - 40)...feed.all.count, using: &rng))
                        feed.rebuild(); ops["reorder", default: 0] += 1
                    }
                case 15:
                    // Status churn on the last outgoing message.
                    if let i = feed.all.lastIndex(where: \.fromMe) {
                        let statuses = ["sending", "sent", "delivered", "read", "failed"]
                        feed.all[i].status = statuses[Int.random(in: 0..<statuses.count, using: &rng)]
                        feed.rebuild(); ops["status", default: 0] += 1
                    }
                default:
                    vc.highlight(messageId: "does-not-exist-\(burst)"); ops["highlightMissing", default: 0] += 1
                }
                if Int.random(in: 0..<3, using: &rng) == 0 { try? await Task.sleep(nanoseconds: UInt64(Int.random(in: 0...20, using: &rng)) * 1_000_000) }
            }
            if burst % 4 == 3 {
                if liveResizing {
                    vc.view.viewDidEndLiveResize()
                    liveResizing = false
                }
                let ok = await settle()
                // layoutPending also stays true for a highlight that can never land; check rows instead.
                let s = vc.debugState
                lab.expect(s.tableRowCount == s.itemCount + 2 + (s.typingVisible ? 1 : 0),
                           "burst \(burst): table rows \(s.tableRowCount) vs items \(s.itemCount)")
                let problems = vc.debugAuditVisibleRows()
                lab.expect(problems.isEmpty, "burst \(burst) settled=\(ok): \(problems.prefix(4).joined(separator: "; "))")
                let hp = await vc.debugVerifyHeights()
                if !hp.contains("snapshot not applied yet") {
                    lab.expect(hp.isEmpty, "burst \(burst) heights: \(hp.prefix(4).joined(separator: "; "))")
                }
            }
        }
        lab.note("ops: \(ops.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
        lab.note("pendingHighlight stuck (layoutPending=\(vc.debugState.layoutPending))")
        lab.snapshot(window, "end")
        await lab.waitForIdle(timeout: 5, "after chaos")
    }
}

/// Production path for the cache-trim stall: a long loaded window (as after a
/// search jump deep into a thread) and width changes outside live resize
/// (sidebar divider, zoom). Never calls debugState inside the loop, so only
/// app code touches the engine lock on main (remeasureVisible → relayout).
struct ThreadReviewTrimStallScenario: LabScenario {
    var name = "review-thread-trim-stall"
    var count = 4_000
    var limit = 4_000
    var seconds: Double = 6
    var timeout: Double { 180 }

    func run(_ lab: LabContext) async throws {
        await ThreadLab.prewarm()
        let c = ThreadFakes.conversation(id: "trim", people: 3)
        let n = count
        let msgs = await Task.detached { Synthetic.messages(for: c, count: n) }.value
        let rig = try await ThreadLab.makeRig(lab, conversation: c, messages: msgs, limit: limit)
        lab.step("open")
        lab.expect(await ThreadLab.settle(rig, timeout: 20), "never applied the first snapshot")
        lab.note("rows: \(rig.controller.debugState.itemCount), cached: \(rig.controller.debugState.cachedLayouts)")
        lab.step("widths")
        // Width steps like a slow divider drag: each frame changes the width by 8 pt.
        var w: CGFloat = 760
        var dir: CGFloat = -8
        let start = ProcessInfo.processInfo.systemUptime
        var frames = 0
        while ProcessInfo.processInfo.systemUptime - start < seconds {
            w += dir
            if w < 480 || w > 1100 { dir = -dir }
            rig.window.resize(to: NSSize(width: w, height: 720))
            rig.window.displayIfNeeded()
            frames += 1
            try? await Task.sleep(nanoseconds: 16_000_000)
        }
        lab.note("frames: \(frames)")
        lab.step("settle")
        _ = await ThreadLab.settle(rig, timeout: 20)
        lab.note("cached after: \(rig.controller.debugState.cachedLayouts)")
        await lab.waitForIdle(timeout: 10, "after widths")
    }
}
