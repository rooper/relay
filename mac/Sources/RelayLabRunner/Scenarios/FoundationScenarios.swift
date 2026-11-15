import AppKit
import RelayCore
import RelayLab
import RelayUI

/// Add scenarios to `all`.
@MainActor
enum FoundationScenarios {
    static var all: [any LabScenario] {
        [FoundationLabSelfTest(), FoundationCatchesStall(), FoundationSyncFlood(), FoundationStatusChurn(),
         FoundationThreadPaging(), FoundationImages()]
    }

    /// Lets the run loop turn until `condition` holds; records a failure on timeout.
    @discardableResult
    static func until(_ lab: LabContext, _ timeout: Double, _ what: String, _ condition: () -> Bool) async -> Bool {
        let end = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < end {
            if condition() { return true }
            await lab.pump(0.01)
        }
        if condition() { return true }
        lab.expect(false, "timed out after \(timeout) s waiting for \(what)")
        return false
    }

    static func median(_ xs: [Double]) -> Double {
        let s = xs.sorted()
        return s.isEmpty ? 0 : s[s.count / 2]
    }
}

/// The harness itself: an offscreen window really lays out and draws (layout
/// and draw counts, a non-blank snapshot in light and dark), a simulated live
/// resize reaches every view, nothing stalls, the app never activates, and
/// the crash-report check sees reports.
struct FoundationLabSelfTest: LabScenario {
    let name = "lab-selftest"

    final class LiveResizeProbe: NSView {
        var started = 0, ended = 0
        override func viewWillStartLiveResize() { super.viewWillStartLiveResize(); started += 1 }
        override func viewDidEndLiveResize() { super.viewDidEndLiveResize(); ended += 1 }
    }

    func run(_ lab: LabContext) async throws {
        lab.step("window")
        let w = lab.makeWindow(size: NSSize(width: 600, height: 400))
        let label = NSTextField(labelWithString: "Relay lab self-test")
        label.frame = NSRect(x: 20, y: 20, width: 300, height: 24)
        let probe = LabProbeView(frame: NSRect(x: 20, y: 60, width: 200, height: 120))
        probe.autoresizingMask = [.width, .height]
        let nested = LiveResizeProbe(frame: NSRect(x: 5, y: 5, width: 40, height: 40))
        probe.addSubview(nested)
        w.contentView?.addSubview(label)
        w.contentView?.addSubview(probe)
        w.showOffscreen()
        await lab.pump(0.3)
        lab.expect(w.isVisible, "offscreen window isn't ordered in")
        lab.expect(!NSApp.isActive, "lab app became active (would steal the user's focus)")
        lab.expect(probe.layoutCount > 0, "offscreen window never laid out its views")
        lab.expect(probe.drawCount > 0, "offscreen window never drew its views")
        lab.snapshot(w, "window")

        lab.step("live-resize")
        let layouts = probe.layoutCount, draws = probe.drawCount
        await lab.liveResize(w, through: LabLiveResize.drag(from: w.frame.size, min: NSSize(width: 420, height: 300),
                                                             max: NSSize(width: 900, height: 640), steps: 24))
        await lab.pump(0.2)
        lab.expect(probe.layoutCount > layouts, "resizing didn't lay the probe out again")
        lab.expect(probe.drawCount > draws, "resizing didn't redraw the probe")
        lab.expect(nested.started == 1 && nested.ended == 1,
                   "live-resize callbacks reached a nested view \(nested.started)/\(nested.ended) times (want 1/1)")
        lab.metric("probe layouts during 24-step resize", Double(probe.layoutCount - layouts), "")
        lab.step("appearance")
        await lab.snapshotAppearances(w, "appearance")
        lab.step("snapshot-cost")
        await lab.pump(0.2)
        let t0 = ProcessInfo.processInfo.systemUptime
        lab.snapshot(w, "timed")
        lab.metric("one snapshot on main", (ProcessInfo.processInfo.systemUptime - t0) * 1000)

        lab.step("synthetic")
        // Heavy setup runs off main, like everything heavy in the app.
        let convs = await Task.detached { Synthetic.conversations(count: 1600) }.value
        lab.expect(convs.count == 1600, "synthetic conversations")
        let msgs = await Task.detached { Synthetic.messages(for: convs[4], count: 2000) }.value
        lab.expect(msgs.count == 2000, "synthetic messages")
        let fuzz = await Task.detached { Synthetic.fuzz(bigThread: 500) }.value
        lab.expect(fuzz.map(\.conversation.id) == Synthetic.FuzzID.all, "fuzz conversations")
        let c8 = fuzz.first { $0.conversation.id == Synthetic.FuzzID.c8 }
        lab.expect(c8?.conversation.participants.count == 15 && c8?.messages.count == 13
                   && c8?.messages.filter { !$0.reactions.isEmpty }.count == 4
                   && c8?.messages.contains { $0.text.count == 885 } == true, "c8 shape")

        lab.step("crash-check")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lab-crash-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date()
        try Data("{}".utf8).write(to: dir.appendingPathComponent("RelayLabRunner-2026-11-13-000000.ips"))
        try Data("{}".utf8).write(to: dir.appendingPathComponent("Safari-2026-11-13-000000.ips"))
        let found = LabCrashReports.find(since: start, in: [dir])
        lab.expect(found.map(\.lastPathComponent) == ["RelayLabRunner-2026-11-13-000000.ips"], "crash-report check found \(found)")
        lab.expect(LabCrashReports.find(since: start.addingTimeInterval(60), in: [dir]).isEmpty, "crash-report check ignores old reports")
        await lab.waitForIdle(timeout: 5, "after self-test")
    }
}

/// Proves the monitor sees a deliberate 300 ms block (the scenario is
/// expected to FAIL; run it by name only, never in --all).
struct FoundationCatchesStall: LabScenario {
    let name = "lab-catches-stall"
    var inAll: Bool { false }
    func run(_ lab: LabContext) async throws {
        lab.step("block")
        await lab.pump(0.2)
        usleep(300_000)   // deliberate main-thread block
        await lab.pump(1.5)
    }
}

// MARK: - Feeds

/// Commit times per flood page (written off main, read on main).
final class FoundationPageClock: @unchecked Sendable {
    private let lock = NSLock()
    private var times: [Int: Double] = [:]
    func record(_ page: Int) {
        lock.lock()
        times[page] = ProcessInfo.processInfo.systemUptime
        lock.unlock()
    }
    var all: [Int: Double] {
        lock.lock()
        defer { lock.unlock() }
        return times
    }
}

/// 1,600 conversations / 35k messages; InboxFeed and a ThreadFeed live while
/// 30 sync pages × 1,000 messages land. Main must stay free, the final
/// snapshots must match the store, and commit→main latency is measured.
struct FoundationSyncFlood: LabScenario {
    let name = "feed-sync-flood"
    var timeout: Double { 240 }

    func run(_ lab: LabContext) async throws {
        lab.step("seed")
        let labStore = try await LabStore.make(.full)
        lab.metric("seed: conversations", Double(labStore.conversationIds.count), "")
        lab.metric("seed: messages", Double(labStore.seededMessages), "")
        lab.metric("seed transaction", labStore.seedSeconds * 1000)

        lab.step("open-feeds")
        let inbox = InboxFeed(store: labStore.store)
        guard let focus = labStore.conversationIds.first(where: { !$0.hasPrefix("x-") }) else {
            lab.expect(false, "no regular conversation to open")
            return
        }
        let thread = ThreadFeed(store: labStore.store, conversationId: focus)
        await FoundationScenarios.until(lab, 20, "first inbox snapshot") { inbox.current.generation >= 1 }
        await FoundationScenarios.until(lab, 20, "first thread snapshot") { thread.current != nil }
        let initial = inbox.stats
        lab.expect(inbox.current.inbox.count + inbox.current.archive.count == labStore.conversationIds.count,
                   "inbox+archive rows \(inbox.current.inbox.count)+\(inbox.current.archive.count) ≠ \(labStore.conversationIds.count)")
        lab.metric("inbox build, first (1,600 conv / 35k msgs, off main)", initial.lastBuildMs)
        lab.metric("inbox delivery on main, first", initial.lastDeliveryMs)

        // Delivered flood page per inbox snapshot (the focus row's snippet says "flood N").
        var deliveredPage: [(page: Int, at: Double)] = []
        var threadReasons: [ThreadUpdateReason] = []
        let inboxSub = inbox.subscribe { s in
            let at = ProcessInfo.processInfo.systemUptime
            if let row = s.inbox.first(where: { $0.id == focus }) ?? s.archive.first(where: { $0.id == focus }),
               let n = Self.floodNumber(row.conversation.snippet) {
                deliveredPage.append((n - 1, at))
            }
        }
        let threadSub = thread.subscribe { s in threadReasons.append(s.reason) }
        defer { inboxSub.cancel(); threadSub.cancel() }

        lab.step("flood")
        let clock = FoundationPageClock()
        let before = inbox.stats
        let flood = try await labStore.applySyncPages(count: 30, size: 1_000, focus: [focus]) { clock.record($0) }
        lab.metric("flood: 30 pages × 1,000 messages", flood.seconds * 1000)
        lab.metric("flood: page commit avg", flood.averagePageMs)
        lab.metric("flood: page commit max", flood.maxPageMs)

        lab.step("converge")
        let store = labStore.store
        let limit = thread.limit
        let expected = try await Task.detached {
            try store.writer.read { db in
                (inbox: try LocalStore.fetchConversations(db), archive: try LocalStore.fetchConversations(db, archived: true),
                 unread: try LocalStore.unreadCount(db), thread: try LocalStore.fetchThread(db, conversationId: focus, limit: limit))
            }
        }.value
        let inboxOK = await FoundationScenarios.until(lab, 10, "inbox to match the store") {
            inbox.current.inbox.count == expected.inbox.count && inbox.current.inbox.map(\.conversation) == expected.inbox
        }
        if inboxOK {
            lab.expect(inbox.current.archive.map(\.conversation) == expected.archive, "archive rows differ from the store")
            lab.expect(inbox.current.unreadCount == expected.unread, "unread \(inbox.current.unreadCount) ≠ \(expected.unread)")
        }
        let wantIds = expected.thread.messages.map(\.id)
        await FoundationScenarios.until(lab, 10, "thread to match the store") {
            (thread.current?.rows ?? []).compactMap { row -> String? in
                if case .timestamp = row.kind { return nil }
                return row.id
            } == wantIds
        }
        lab.expect(threadReasons.contains(.newer), "thread never got a .newer update (reasons: \(threadReasons))")

        let s = inbox.stats
        let builds = s.builds - before.builds, deliveries = s.deliveries - before.deliveries
        lab.expect(deliveries >= 1, "no inbox deliveries during the flood")
        lab.metric("inbox builds during flood", Double(builds), "")
        lab.metric("inbox deliveries during flood", Double(deliveries), "")
        lab.metric("inbox snapshots dropped (latest wins)", Double(s.dropped - before.dropped), "")
        lab.metric("inbox build avg (off main)", (s.totalBuildMs - before.totalBuildMs) / Double(max(1, builds)))
        lab.metric("inbox build max (off main)", s.maxBuildMs)
        lab.metric("inbox delivery on main avg", (s.totalDeliveryMs - before.totalDeliveryMs) / Double(max(1, deliveries)))
        lab.metric("inbox delivery on main max", s.maxDeliveryMs)
        let t = thread.stats
        lab.metric("thread builds", Double(t.builds), "")
        lab.metric("thread deliveries", Double(t.deliveries), "")
        lab.metric("thread build max (off main)", t.maxBuildMs)
        lab.metric("thread delivery on main max", t.maxDeliveryMs)

        // Commit → main latency: for each page, the first delivery showing it (or a later page).
        let commits = clock.all
        var latencies: [Double] = []
        for (page, at) in commits {
            if let d = deliveredPage.first(where: { $0.page >= page && $0.at >= at }) {
                latencies.append((d.at - at) * 1000)
            }
        }
        lab.expect(!latencies.isEmpty, "couldn't match any delivery to a page commit")
        lab.metric("commit → main latency p50", FoundationScenarios.median(latencies))
        lab.metric("commit → main latency max", latencies.max() ?? 0)
        await lab.waitForIdle(timeout: 5, "after the flood")
    }

    private static func floodNumber(_ snippet: String) -> Int? {
        guard snippet.hasPrefix("flood ") else { return nil }
        return Int(snippet.dropFirst(6).prefix { $0.isNumber })
    }
}

/// An engine stand-in for status churn (no network).
@MainActor
final class FoundationFakeEngine: SessionSource, TypingSource {
    private var handlers: [Int: @MainActor (FeedSourceChange) -> Void] = [:]
    private var nextId = 0
    var link: SyncEngine.Link = .connecting { didSet { fire(.session) } }
    var hubStatus: HubStatus? { didSet { fire(.session) } }
    var syncError: String? { didSet { fire(.session) } }
    var lastSyncedAt: Date? { didSet { fire(.session) } }
    var typing: [String: [String: Date]] = [:] { didSet { fire(.typing) } }

    func observeChanges(_ onChange: @escaping @MainActor (FeedSourceChange) -> Void) -> FeedSubscription {
        nextId += 1
        let id = nextId
        handlers[id] = onChange
        return FeedSubscription { [weak self] in
            Task { @MainActor in self?.handlers[id] = nil }
        }
    }

    private func fire(_ change: FeedSourceChange) {
        for h in handlers.values { h(change) }
    }
}

/// Hub status at 50 Hz for 10 s (backfill progress, link flaps, typing):
/// SessionFeed delivers at most 4 Hz and ends on the latest state; typing
/// subscribers hear only about their own conversation.
struct FoundationStatusChurn: LabScenario {
    let name = "feed-status-churn"

    func run(_ lab: LabContext) async throws {
        lab.step("churn")
        let engine = FoundationFakeEngine()
        let session = SessionFeed(source: engine)
        let typing = TypingFeed(source: engine)
        var deliveries: [Double] = []
        var typingA = 0, typingB = 0
        let s1 = session.subscribe { _ in deliveries.append(ProcessInfo.processInfo.systemUptime) }
        let s2 = typing.subscribe(conversationId: "a") { _ in typingA += 1 }
        let s3 = typing.subscribe(conversationId: "b") { _ in typingB += 1 }
        defer { s1.cancel(); s2.cancel(); s3.cancel() }

        let start = ProcessInfo.processInfo.systemUptime
        var inputs = 0
        var aChanges = 0
        while ProcessInfo.processInfo.systemUptime - start < 10 {
            inputs += 1
            engine.hubStatus = HubStatus(state: "connected", backfill: HubStatus.Backfill(
                running: true, conversationsTotal: 1_600, conversationsDone: inputs % 1_600, messages: inputs * 37), seq: Int64(inputs))
            if inputs % 25 == 0 { engine.link = inputs % 50 == 0 ? .live : .unreachable("flap \(inputs)") }
            if inputs % 10 == 0 { engine.syncError = inputs % 20 == 0 ? nil : "Sync failed: transient \(inputs)" }
            if inputs % 5 == 0 {
                // Conversation a toggles; b keeps the same typist (its set never changes after the first).
                let later = Date().addingTimeInterval(30)
                engine.typing = inputs % 10 == 0 ? ["b": ["p9": later]] : ["a": ["p1": later], "b": ["p9": later]]
                aChanges += 1
            }
            await lab.pump(0.02)
        }
        let seconds = ProcessInfo.processInfo.systemUptime - start
        let last = HubStatus(state: "connected", backfill: HubStatus.Backfill(running: false, conversationsTotal: 1_600,
                                                                             conversationsDone: 1_600, messages: 99), seq: 99_999)
        engine.link = .live
        engine.syncError = nil
        engine.hubStatus = last
        await lab.pump(0.6)

        lab.metric("status updates in", Double(inputs), "")
        lab.metric("input rate", Double(inputs) / seconds, "Hz")
        lab.metric("session deliveries", Double(deliveries.count), "")
        if let first = deliveries.first, let lastAt = deliveries.last, deliveries.count > 1 {
            lab.metric("delivery rate", Double(deliveries.count - 1) / (lastAt - first), "Hz")
        }
        let gaps = zip(deliveries, deliveries.dropFirst()).map { ($1 - $0) * 1000 }
        lab.metric("min gap between deliveries", gaps.min() ?? 0)
        lab.expect(Double(inputs) / seconds > 35, String(format: "churn only reached %.0f Hz", Double(inputs) / seconds))
        lab.expect((gaps.min() ?? 1_000) >= SessionFeed.minInterval * 1000 - 10, "deliveries closer than 250 ms: \(gaps.min() ?? 0) ms")
        lab.expect(Double(deliveries.count) <= seconds * 4 + 3, "\(deliveries.count) deliveries in \(seconds) s (> 4 Hz)")
        lab.expect(session.current.hub == last && session.current.link == .live && session.current.syncError == nil,
                   "final snapshot isn't the latest state")
        lab.expect(typingB <= 1, "conversation b was notified \(typingB) times though its set never changed after the first")
        lab.expect(typingA >= aChanges - 1, "conversation a notified \(typingA) times for \(aChanges) changes")
        await lab.waitForIdle(timeout: 5, "after churn")
    }
}

/// A 10,000-message conversation: open, loadEarlier ×5, then ensureLoaded
/// of a message near the top (window ≈ 10k rows). All building off main.
struct FoundationThreadPaging: LabScenario {
    let name = "feed-thread-paging"
    var timeout: Double { 180 }

    func run(_ lab: LabContext) async throws {
        lab.step("seed")
        let labStore = try await LabStore.make(LabStore.Config(conversations: 60, messages: 12_000, fuzz: true, bigThread: 10_000))
        let cid = Synthetic.FuzzID.big
        let store = labStore.store
        let all = try await Task.detached {
            try store.writer.read { db in try LocalStore.fetchThread(db, conversationId: cid, limit: 20_000) }.messages.map(\.id)
        }.value
        lab.expect(all.count == 10_000, "big thread has \(all.count) messages")

        lab.step("open")
        let feed = ThreadFeed(store: store, conversationId: cid)
        await FoundationScenarios.until(lab, 10, "first snapshot") { feed.current != nil }
        lab.metric("open: build (300 msgs, off main)", feed.stats.lastBuildMs)
        func ids() -> [String] {
            (feed.current?.rows ?? []).compactMap { row in
                if case .timestamp = row.kind { return nil }
                return row.id
            }
        }
        lab.expect(ids() == Array(all.suffix(300)), "initial window isn't the newest 300")
        lab.expect(feed.current?.reason == .initial && feed.current?.hasEarlier == true, "initial snapshot flags")

        lab.step("load-earlier")
        for page in 2...6 {
            let generation = feed.current?.generation ?? 0
            feed.loadEarlier()
            await FoundationScenarios.until(lab, 10, "page \(page)") { (feed.current?.generation ?? 0) > generation }
            lab.expect(feed.current?.reason == .older, "page \(page) reason \(String(describing: feed.current?.reason))")
            lab.expect(ids() == Array(all.suffix(page * 300)), "page \(page) window is wrong (\(ids().count) messages)")
        }
        lab.metric("loadEarlier: build at 1,800 msgs (off main)", feed.stats.lastBuildMs)

        lab.step("ensure-loaded")
        guard all.count > 150 else { return }
        let target = all[150]
        let generation = feed.current?.generation ?? 0
        feed.ensureLoaded(messageId: target)
        await FoundationScenarios.until(lab, 20, "deep hit loaded") { (feed.current?.generation ?? 0) > generation && ids().contains(target) }
        lab.expect(feed.current?.reason == .older, "ensureLoaded reason \(String(describing: feed.current?.reason))")
        lab.expect(feed.limit == 10_000 - 150 + 50, "window \(feed.limit), want messages since the hit + 50")
        lab.metric("ensureLoaded: build at \(ids().count) msgs (off main)", feed.stats.lastBuildMs)
        lab.metric("ensureLoaded: rows delivered", Double(feed.current?.rows.count ?? 0), "")
        lab.metric("thread delivery on main max", feed.stats.maxDeliveryMs)
        lab.metric("thread build max (off main)", feed.stats.maxBuildMs)

        lab.step("new-message-at-depth")
        let before = feed.current?.generation ?? 0
        _ = try await labStore.applySyncPages(count: 1, size: 10, focus: [cid])
        await FoundationScenarios.until(lab, 10, "new message in a 10k window") { (feed.current?.generation ?? 0) > before }
        lab.metric("rebuild at depth after a sync page (off main)", feed.stats.lastBuildMs)
        await lab.waitForIdle(timeout: 5, "after paging")
    }
}

// MARK: - Images

/// One avatar row: image layer + name, laid out by frame, async image loads token-checked.
final class FoundationAvatarCell: NSView {
    static let id = NSUserInterfaceItemIdentifier("FoundationAvatarCell")
    let imageLayer = CALayer()
    let label = NSTextField(labelWithString: "")
    var token = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.id
        wantsLayer = true
        layer?.addSublayer(imageLayer)
        imageLayer.contentsGravity = .resizeAspect
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        imageLayer.frame = CGRect(x: 12, y: (bounds.height - 40) / 2, width: 40, height: 40)
        imageLayer.contentsScale = window?.backingScaleFactor ?? 2
        label.frame = NSRect(x: 62, y: (bounds.height - 18) / 2, width: max(0, bounds.width - 74), height: 18)
    }
}

@MainActor
final class FoundationAvatarList: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let keys: [AvatarKey]
    let names: [String]
    let pipeline: CommonImagePipeline
    var viewsMade = 0
    var configured = 0
    var asyncSets = 0
    var staleDropped = 0
    var scale: CGFloat = 2
    private var nextToken = 0

    init(keys: [AvatarKey], names: [String], pipeline: CommonImagePipeline) {
        self.keys = keys
        self.names = names
        self.pipeline = pipeline
    }

    func numberOfRows(in tableView: NSTableView) -> Int { keys.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard keys.indices.contains(row) else { return nil }
        let cell: FoundationAvatarCell
        if let reused = tableView.makeView(withIdentifier: FoundationAvatarCell.id, owner: nil) as? FoundationAvatarCell {
            cell = reused
        } else {
            cell = FoundationAvatarCell(frame: NSRect(x: 0, y: 0, width: 300, height: 52))
            viewsMade += 1
        }
        configured += 1
        nextToken += 1
        let token = nextToken
        cell.token = token
        cell.label.stringValue = names.indices.contains(row) ? names[row] : ""
        let key = keys[row]
        if let img = pipeline.cachedAvatar(key, diameter: 40, scale: scale) {
            cell.imageLayer.contents = img
        } else {
            cell.imageLayer.contents = nil
            let pipeline = self.pipeline, scale = self.scale
            Task { @MainActor [weak cell, weak self] in
                let img = await pipeline.avatar(key, diameter: 40, scale: scale)
                guard let cell, cell.token == token else {
                    self?.staleDropped += 1
                    return
                }
                cell.imageLayer.contents = img
                self?.asyncSets += 1
            }
        }
        return cell
    }
}

/// 2,000 avatar rows scrolled top to bottom and back at 60 Hz while photos
/// (some missing, some failing) load through CommonImagePipeline.
struct FoundationImages: LabScenario {
    let name = "common-images"
    var timeout: Double { 120 }

    func run(_ lab: LabContext) async throws {
        lab.step("setup")
        let convs = await Task.detached { Synthetic.conversations(count: 2_000, seed: 9) }.value
        let keys = convs.map(AvatarKey.conversation)
        let names = convs.map(\.displayName)
        let photos: [Data] = await Task.detached {
            Synthetic.conversations(count: 6, seed: 3).compactMap { c -> Data? in
                let rgb = CommonAvatarRenderer.rgb(hex: c.avatarColor) ?? CommonAvatarRenderer.fallbackRGB
                return FoundationImages.png(side: 160, r: rgb.r, g: rgb.g, b: rgb.b)
            }
        }.value
        let source = CommonClosureMediaSource(avatar: { id in
            let n = Int(id.drop { !$0.isNumber }) ?? 0
            try await Task.sleep(nanoseconds: UInt64(2 + n % 15) * 1_000_000)   // disk/hub latency
            if n % 97 == 0 { throw CommonMediaError("hub unreachable (simulated)") }
            if n % 3 == 1 || photos.isEmpty { return nil }                        // no photo: initials
            return photos[n % photos.count]
        }, attachment: { _, _, _ in nil })
        let pipeline = try CommonImagePipeline(source: source)
        let list = FoundationAvatarList(keys: keys, names: names, pipeline: pipeline)

        let w = lab.makeWindow(size: NSSize(width: 360, height: 640), title: "Avatars")
        list.scale = w.backingScaleFactor
        let scroll = NSScrollView(frame: w.contentLayoutRect)
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        let table = NSTableView(frame: scroll.bounds)
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("c"))
        column.width = 340
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 52
        table.usesAutomaticRowHeights = false
        table.dataSource = list
        table.delegate = list
        scroll.documentView = table
        w.contentView?.addSubview(scroll)
        w.showOffscreen()
        await lab.pump(0.5)
        lab.snapshot(w, "top-loading")

        lab.step("scroll-down")
        let clip = scroll.contentView
        let maxY = max(0, table.frame.height - clip.bounds.height)
        let steps = 300
        for i in 1...steps {
            clip.scroll(to: NSPoint(x: 0, y: maxY * CGFloat(i) / CGFloat(steps)))
            scroll.reflectScrolledClipView(clip)
            await lab.pump(1.0 / 60)
        }
        lab.step("scroll-up")
        for i in stride(from: steps, through: 0, by: -6) {
            clip.scroll(to: NSPoint(x: 0, y: maxY * CGFloat(i) / CGFloat(steps)))
            scroll.reflectScrolledClipView(clip)
            await lab.pump(1.0 / 60)
        }
        lab.step("settle")
        await FoundationScenarios.until(lab, 10, "visible avatars to load") {
            let rows = table.rows(in: clip.documentVisibleRect)
            return (rows.location..<(rows.location + rows.length)).allSatisfy { r in
                (table.view(atColumn: 0, row: r, makeIfNecessary: false) as? FoundationAvatarCell)?.imageLayer.contents != nil
            }
        }
        await lab.snapshotAppearances(w, "top-loaded")

        let st = pipeline.stats
        let requests = st.avatarRequests + st.cachedHits
        lab.expect(requests >= 2_000, "only \(requests) avatar requests (want ≥ 2,000)")
        lab.expect(list.configured >= 2_000, "only \(list.configured) rows configured while scrolling")
        lab.expect(st.avatarRenders <= Set(keys).count, "rendered \(st.avatarRenders) for \(Set(keys).count) distinct avatars")
        lab.expect(list.viewsMade < 60, "\(list.viewsMade) cell views made: cells aren't reused")
        lab.expect(st.photoFailures > 0, "the simulated hub failures never happened")
        lab.metric("rows configured", Double(list.configured), "")
        lab.metric("avatar requests (async + cached)", Double(requests), "")
        lab.metric("memory hits (cached… + avatar)", Double(st.cachedHits + st.avatarHits), "")
        lab.metric("in-flight joins", Double(st.avatarJoins), "")
        lab.metric("renders off main", Double(st.avatarRenders), "")
        lab.metric("photo failures (initials, retried later)", Double(st.photoFailures), "")
        lab.metric("stale loads dropped by token", Double(list.staleDropped), "")
        lab.metric("cell views made", Double(list.viewsMade), "")
        await lab.waitForIdle(timeout: 5, "after scrolling")
    }

    nonisolated static func png(side: Int, r: CGFloat, g: CGFloat, b: CGFloat) -> Data? {
        guard let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(red: r * 0.6, green: g * 0.6, blue: b * 0.6, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
        ctx.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: side / 4, y: side / 2, width: side / 2, height: side * 2 / 5))
        ctx.fill(CGRect(x: side / 6, y: 0, width: side * 2 / 3, height: side * 2 / 5))
        guard let image = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }
}
