import AppKit
import CoreText
import RelayCore
import RelayLab
import RelayUI

/// Fakes for thread scenarios: a feed that builds snapshots off main from
/// Synthetic messages + ThreadLayout.items, typing, media, actions, presenter.
@MainActor
enum ThreadFakes {
    /// Live counts for leak checks (thread-switch). Thread-safe: deinit and
    /// subscription cancels may run anywhere.
    final class Counters: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: Int] = [:]
        func add(_ key: String, _ n: Int) {
            lock.lock()
            values[key, default: 0] += n
            lock.unlock()
        }
        func value(_ key: String) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return values[key] ?? 0
        }
    }

    nonisolated static let counters = Counters()
    static var liveFeeds: Int { counters.value("feeds") }
    static var liveFeedSubscriptions: Int { counters.value("feedSubs") }
    static var liveTypingSubscriptions: Int { counters.value("typingSubs") }

    // MARK: Feed

    final class Feed: ThreadFeeding {
        let conversationId: String
        private(set) var current: ThreadSnapshot?
        private(set) var conversation: Conversation
        private(set) var all: [Message]
        private(set) var limit: Int
        private var handlers: [Int: @MainActor @Sendable (ThreadSnapshot) -> Void] = [:]
        private var nextHandler = 0
        private var generation: UInt64 = 0
        private var building = false
        private var dirty = false
        private var pendingReason: ThreadUpdateReason = .initial
        private(set) var loadEarlierCalls = 0
        private(set) var ensureLoadedCalls: [String] = []
        private(set) var delivered = 0
        var error: String?

        init(conversation: Conversation, messages: [Message], limit: Int = 300) {
            conversationId = conversation.id
            self.conversation = conversation
            all = messages
            self.limit = limit
            ThreadFakes.counters.add("feeds", 1)
            rebuild(.initial)
        }

        deinit {
            ThreadFakes.counters.add("feeds", -1)
        }

        var hasEarlier: Bool { all.count > limit }

        func subscribe(_ onChange: @escaping @MainActor @Sendable (ThreadSnapshot) -> Void) -> FeedSubscription {
            let id = nextHandler
            nextHandler += 1
            handlers[id] = onChange
            ThreadFakes.counters.add("feedSubs", 1)
            return FeedSubscription { [weak self] in
                ThreadFakes.counters.add("feedSubs", -1)
                ThreadFakes.onMain { self?.handlers[id] = nil }
            }
        }

        func loadEarlier() {
            loadEarlierCalls += 1
            guard hasEarlier else { return }
            limit += 300
            rebuild(.older)
        }

        func ensureLoaded(messageId: String) {
            ensureLoadedCalls.append(messageId)
            guard let i = all.lastIndex(where: { $0.id == messageId }) else { return }
            let needed = all.count - i
            if needed + 20 > limit {
                limit = needed + 50
                rebuild(.older)
            }
        }

        func append(_ messages: [Message]) {
            all.append(contentsOf: messages)
            rebuild(.newer)
        }

        func update(_ message: Message) {
            guard let i = all.lastIndex(where: { $0.id == message.id }) else { return }
            all[i] = message
            rebuild(.edit)
        }

        func setConversation(_ c: Conversation) {
            conversation = c
            rebuild(.edit)
        }

        func setError(_ e: String?) {
            error = e
            rebuild(.edit)
        }

        private func rebuild(_ reason: ThreadUpdateReason) {
            if building {
                pendingReason = pendingReason == reason ? reason : .edit
                dirty = true
                return
            }
            building = true
            generation += 1
            let gen = generation
            let msgs = all
            let lim = limit
            let conv = conversation
            let err = error
            Task.detached(priority: .userInitiated) { [weak self] in
                let snap = ThreadFakes.buildSnapshot(conv, msgs, limit: lim, generation: gen, reason: reason, error: err)
                await MainActor.run { [weak self] in self?.deliver(snap) }
            }
        }

        private func deliver(_ s: ThreadSnapshot) {
            building = false
            current = s
            delivered += 1
            for key in handlers.keys.sorted() { handlers[key]?(s) }
            if dirty {
                dirty = false
                let r = pendingReason
                pendingReason = .initial
                rebuild(r)
            }
        }
    }

    nonisolated static func buildSnapshot(_ conv: Conversation, _ msgs: [Message], limit: Int, generation: UInt64,
                                          reason: ThreadUpdateReason, error: String?) -> ThreadSnapshot {
        let window = Array(msgs.suffix(limit))
        let wanted = Set(window.compactMap { $0.replyToId.isEmpty ? nil : $0.replyToId })
        var replied: [String: Message] = [:]
        if !wanted.isEmpty {
            for m in msgs where wanted.contains(m.id) { replied[m.id] = m }
        }
        let rows: [ThreadRow] = ThreadLayout.items(for: window, isGroup: conv.isGroup).map { item in
            switch item {
            case .timestamp(let id, let date): return ThreadRow(id: id, kind: .timestamp(date))
            case .info(let m): return ThreadRow(id: m.id, kind: .info(m))
            case .bubble(let m, let f):
                return ThreadRow(id: m.id, kind: .bubble(m, f, repliedTo: m.replyToId.isEmpty ? nil : replied[m.replyToId]))
            }
        }
        return ThreadSnapshot(conversationId: conv.id, generation: generation, conversation: conv, rows: rows,
                              hasEarlier: msgs.count > limit, reason: reason, error: error)
    }

    /// Runs `body` on the main actor: now when already there, else asynchronously.
    nonisolated static func onMain(_ body: @escaping @MainActor @Sendable () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { body() }
        } else {
            Task { @MainActor in body() }
        }
    }

    // MARK: Typing

    final class Typing: TypingFeeding {
        private var typing: [String: [String]] = [:]
        private var handlers: [String: [Int: @MainActor @Sendable ([String]) -> Void]] = [:]
        private var nextHandler = 0

        func typingParticipants(in conversationId: String) -> [String] { typing[conversationId] ?? [] }

        func subscribe(conversationId: String, _ onChange: @escaping @MainActor @Sendable ([String]) -> Void) -> FeedSubscription {
            let id = nextHandler
            nextHandler += 1
            handlers[conversationId, default: [:]][id] = onChange
            ThreadFakes.counters.add("typingSubs", 1)
            return FeedSubscription { [weak self] in
                ThreadFakes.counters.add("typingSubs", -1)
                ThreadFakes.onMain { self?.handlers[conversationId]?[id] = nil }
            }
        }

        func set(_ ids: [String], in conversationId: String) {
            guard typing[conversationId] ?? [] != ids else { return }
            typing[conversationId] = ids
            for (_, h) in (handlers[conversationId] ?? [:]).sorted(by: { $0.key < $1.key }) { h(ids) }
        }
    }

    // MARK: Media

    struct MediaFailure: LocalizedError {
        var errorDescription: String?
    }

    /// Coloured images after a delay; photos of every 4th message (by id hash) fail.
    final class Media: MediaProviding {
        var delay: Double = 0.06
        private var avatars: [String: CGImage] = [:]
        private var thumbs: [String: CGImage] = [:]
        private let fallback: CGImage
        private(set) var thumbnailRequests = 0
        private(set) var avatarRequests = 0

        init?() {
            guard let img = ThreadFakes.drawImage(width: 4, height: 4, hue: 0.6) else { return nil }
            fallback = img
        }

        private func avatarKey(_ key: AvatarKey, _ diameter: CGFloat, _ scale: CGFloat) -> String {
            "\(key.participantId)|\(key.initials)|\(key.colorHex)|\(Int(diameter * scale))"
        }

        func cachedAvatar(_ key: AvatarKey, diameter: CGFloat, scale: CGFloat) -> CGImage? {
            avatars[avatarKey(key, diameter, scale)]
        }

        func avatar(_ key: AvatarKey, diameter: CGFloat, scale: CGFloat) async -> CGImage {
            avatarRequests += 1
            let k = avatarKey(key, diameter, scale)
            if let c = avatars[k] { return c }
            let px = Int(diameter * scale)
            let hue = ThreadFakes.hue(key.participantId + key.colorHex)
            let initials = key.initials
            let img = await Task.detached { ThreadFakes.drawAvatar(px: px, hue: hue, initials: initials) }.value
            let out = img ?? fallback
            avatars[k] = out
            return out
        }

        private func thumbKey(_ m: Message, _ a: Attachment, _ px: Int) -> String { "\(m.id)/\(a.index)/\(px)" }

        func cachedThumbnail(_ message: Message, _ attachment: Attachment, maxPixel: Int) -> CGImage? {
            thumbs[thumbKey(message, attachment, maxPixel)]
        }

        func thumbnail(_ message: Message, _ attachment: Attachment, maxPixel: Int) async throws -> CGImage? {
            thumbnailRequests += 1
            try await Task.sleep(nanoseconds: UInt64(delay * 1e9))
            if ThreadFakes.fnv(message.id) % 4 == 0 {
                throw MediaFailure(errorDescription: "Couldn't load the photo: the hub returned 502 (synthetic)")
            }
            if attachment.kind != "image" && !attachment.hasThumbnail { return nil }
            let k = thumbKey(message, attachment, maxPixel)
            if let c = thumbs[k] { return c }
            var aspect = attachment.width > 0 && attachment.height > 0 ? Double(attachment.width) / Double(attachment.height) : 4.0 / 3.0
            aspect = min(40, max(1.0 / 40, aspect))
            let side = Double(min(1200, max(16, maxPixel)))
            let w = aspect >= 1 ? side : side * aspect
            let h = aspect >= 1 ? side / aspect : side
            let hue = ThreadFakes.hue(message.id)
            let img = await Task.detached { ThreadFakes.drawImage(width: max(1, Int(w)), height: max(1, Int(h)), hue: hue) }.value
            guard let img else { throw MediaFailure(errorDescription: "Couldn't decode the photo (synthetic)") }
            thumbs[k] = img
            return img
        }
    }

    nonisolated static func fnv(_ s: String) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
        return h
    }

    nonisolated static func hue(_ s: String) -> CGFloat { CGFloat(fnv(s) % 360) / 360 }

    nonisolated static func drawImage(width: Int, height: Int, hue: CGFloat) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // Flat colours: snapshots of thumbnails stay cheap to PNG-encode.
        ctx.setFillColor(NSColor(hue: hue, saturation: 0.5, brightness: 0.85, alpha: 1).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(NSColor(hue: hue, saturation: 0.65, brightness: 0.6, alpha: 1).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height / 3))
        ctx.setFillColor(NSColor.white.withAlphaComponent(0.35).cgColor)
        let r = CGFloat(min(width, height)) * 0.22
        ctx.fillEllipse(in: CGRect(x: CGFloat(width) * 0.62, y: CGFloat(height) * 0.58, width: r, height: r))
        return ctx.makeImage()
    }

    nonisolated static func drawAvatar(px: Int, hue: CGFloat, initials: String) -> CGImage? {
        guard px > 0, let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(NSColor(hue: hue, saturation: 0.45, brightness: 0.8, alpha: 1).cgColor)
        ctx.fillEllipse(in: CGRect(x: 0, y: 0, width: px, height: px))
        if !initials.isEmpty {
            let font = CTFontCreateWithName("Helvetica-Bold" as CFString, CGFloat(px) * 0.4, nil)
            let attr = NSAttributedString(string: initials, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): NSColor.white.cgColor,
            ])
            let line = CTLineCreateWithAttributedString(attr)
            let b = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
            ctx.textPosition = CGPoint(x: (CGFloat(px) - b.width) / 2 - b.minX, y: (CGFloat(px) - b.height) / 2 - b.minY)
            CTLineDraw(line, ctx)
        }
        return ctx.makeImage()
    }

    // MARK: Actions

    final class Actions: RelayActions {
        private(set) var log: [String] = []

        func count(_ prefix: String) -> Int { log.filter { $0.hasPrefix(prefix) }.count }
        func clear() { log.removeAll() }

        func select(conversationId: String?) { log.append("select(\(conversationId ?? "nil"))") }
        func startNewMessage() { log.append("startNewMessage") }
        func cancelNewMessage() { log.append("cancelNewMessage") }
        func open(searchHit: LocalStore.SearchHit) { log.append("open(searchHit)") }
        func toggleUnread(_ c: Conversation) { log.append("toggleUnread(\(c.id))") }
        func togglePin(_ c: Conversation) { log.append("togglePin(\(c.id))") }
        func toggleMute(_ c: Conversation) { log.append("toggleMute(\(c.id))") }
        func toggleArchive(_ c: Conversation) { log.append("toggleArchive(\(c.id))") }
        func delete(_ c: Conversation) { log.append("delete(\(c.id))") }
        func block(_ c: Conversation) { log.append("block(\(c.id))") }
        func markReadIfNeeded(conversationId: String) { log.append("markRead(\(conversationId))") }
        func addToContacts(number: String, suggestedName: String) { log.append("addToContacts(\(number))") }
        func react(to message: Message, emoji: String) { log.append("react(\(message.id),\(emoji))") }
        func reply(to message: Message) { log.append("reply(\(message.id))") }
        func retry(_ message: Message) { log.append("retry(\(message.id))") }
        func deleteMessage(_ message: Message) { log.append("deleteMessage(\(message.id))") }
        func saveAttachment(_ message: Message, _ attachment: Attachment) { log.append("saveAttachment(\(message.id),\(attachment.index))") }
        func copyAttachment(_ message: Message, _ attachment: Attachment) { log.append("copyAttachment(\(message.id),\(attachment.index))") }
        func openAttachment(_ message: Message, _ attachment: Attachment) { log.append("openAttachment(\(message.id),\(attachment.index))") }
        func copyText(_ text: String) { log.append("copyText(\(text.prefix(40)))") }
        func send(text: String, conversationId: String, replyToId: String?) async -> Bool {
            log.append("send(\(conversationId))")
            return true
        }
        func sendFiles(_ urls: [URL], conversationId: String, caption: String?) { log.append("sendFiles(\(urls.count))") }
        func sendNew(to recipients: [Person], groupName: String, text: String, files: [URL]) async -> Bool {
            log.append("sendNew")
            return true
        }
        func typingPing(conversationId: String) { log.append("typingPing(\(conversationId))") }
        func stageFiles(_ urls: [URL], conversationId: String) { log.append("stageFiles(\(urls.count),\(conversationId))") }
        func openSettings() { log.append("openSettings") }
        func openPairing() { log.append("openPairing") }
        func reclaim() { log.append("reclaim") }
        func resync() { log.append("resync") }
    }

    // MARK: Presenter (records; never shows a popover in the lab)

    final class Presenter: RelayPresenting {
        private(set) var log: [String] = []
        private(set) var lastPick: (@MainActor (String) -> Void)?

        func showReactionPicker(current: String?, relativeTo rect: NSRect, of view: NSView,
                                preferredEdge: NSRectEdge, onPick: @escaping @MainActor (String) -> Void) {
            log.append("picker(\(current ?? "-"))")
            lastPick = onPick
        }

        func showReactionDetails(_ reactions: [Reaction], in conversation: Conversation, relativeTo rect: NSRect, of view: NSView) {
            log.append("details(\(reactions.count))")
        }

        func showConversationInfo(_ conversation: Conversation, relativeTo rect: NSRect, of view: NSView) {
            log.append("info(\(conversation.id))")
        }
    }

    // MARK: Data

    /// A conversation with `people` other participants (group when > 1).
    nonisolated static func conversation(id: String, people: Int, rcs: Bool = true, name: String = "",
                                         readOnly: Bool = false, seed: UInt64 = 9) -> Conversation {
        var rng = SplitMix64(seed: seed ^ fnv(id))
        var parts = [Synthetic.me]
        for k in 0..<people {
            var p = Synthetic.participant(Int(fnv(id) % 500) + k, rng: &rng)
            if p.name.isEmpty && k % 2 == 0 { p.name = "Person \(k + 1) Sample" }
            parts.append(p)
        }
        return Conversation(id: id, seq: 1, name: name, isGroup: people > 1, protocol: rcs ? "rcs" : "sms",
                            readOnly: readOnly, lastTs: Int64(Date().timeIntervalSince1970 * 1_000_000),
                            avatarColor: "#64b5f6", participants: parts)
    }

    /// One new message for `c` after `after` (alternating senders, some long).
    nonisolated static func newMessage(_ c: Conversation, n: Int, after ts: Int64, rng: inout SplitMix64) -> Message {
        let others = c.otherParticipants
        let fromMe = n % 3 == 1
        let sender = fromMe ? Synthetic.me : (others.isEmpty ? Synthetic.me : others[n % others.count])
        var text = Synthetic.sentence(&rng)
        if n % 17 == 5 { text = String(repeating: "A longer appended message that wraps. ", count: 6) }
        return Message(id: "\(c.id)-new\(n)", seq: Int64(100_000 + n), conversationId: c.id, senderId: sender.id,
                       senderName: fromMe ? "" : sender.name, fromMe: fromMe, ts: ts + 20_000_000,
                       status: fromMe ? "delivered" : "received", protocol: c.protocol, text: text)
    }
}

/// Helpers shared by thread scenarios.
@MainActor
enum ThreadLab {
    struct Rig {
        let window: OffscreenWindow
        let controller: ThreadViewController
        let feed: ThreadFakes.Feed
        let typing: ThreadFakes.Typing
        let media: ThreadFakes.Media
        let actions: ThreadFakes.Actions
        let presenter: ThreadFakes.Presenter
    }

    /// Shows an offscreen window first, then (next run-loop turn) the thread in it,
    /// so the window server's cost of a new window isn't counted with the thread's first frame.
    static func makeRig(_ lab: LabContext, conversation: Conversation, messages: [Message], limit: Int = 300,
                        size: NSSize = NSSize(width: 760, height: 720), appearance: NSAppearance.Name = .aqua,
                        typing: ThreadFakes.Typing = ThreadFakes.Typing()) async throws -> Rig {
        guard let media = ThreadFakes.Media() else { throw LabFailure("couldn't create fake media") }
        let window = lab.makeWindow(size: size, title: conversation.displayName)
        window.appearance = NSAppearance(named: appearance)
        await settleFrames()
        window.showOffscreen()
        await settleFrames()
        let feed = ThreadFakes.Feed(conversation: conversation, messages: messages, limit: limit)
        let actions = ThreadFakes.Actions()
        let presenter = ThreadFakes.Presenter()
        let vc = ThreadViewController(feed: feed, typing: typing, media: media, actions: actions, presenter: presenter)
        install(vc, in: window)
        return Rig(window: window, controller: vc, feed: feed, typing: typing, media: media, actions: actions, presenter: presenter)
    }

    /// Puts the thread view below the title bar, resizing with the window.
    static func install(_ vc: ThreadViewController, in window: NSWindow) {
        guard let content = window.contentView else { return }
        let r = window.contentLayoutRect
        vc.view.frame = NSRect(x: 0, y: 0, width: r.width, height: r.height)
        vc.view.autoresizingMask = [.width, .height]
        content.addSubview(vc.view)
    }

    /// Waits until the thread has applied the feed's latest snapshot and nothing is queued.
    @discardableResult
    static func settle(_ rig: Rig, timeout: Double = 5) async -> Bool {
        let start = ProcessInfo.processInfo.systemUptime
        while ProcessInfo.processInfo.systemUptime - start < timeout {
            let s = rig.controller.debugState
            if !s.layoutPending, let cur = rig.feed.current, cur.generation == s.appliedGeneration {
                await settleFrames()
                return true
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }

    /// Fires a menu item's action the way a click would, without menu tracking
    /// (NSMenu.performActionForItem blocks ~50 ms for its highlight flash).
    static func perform(_ menu: NSMenu, at index: Int) {
        guard menu.items.indices.contains(index) else { return }
        let item = menu.items[index]
        if let action = item.action { NSApp.sendAction(action, to: item.target, from: item) }
    }

    /// Scrolls so the row's top sits `margin` below the top of the viewport.
    static func scroll(_ rig: Rig, toRow id: String, margin: CGFloat = 40) {
        guard let f = rig.controller.debugFrame(ofRowId: id) else { return }
        rig.controller.debugScroll(toY: rig.controller.debugState.scrollY + f.minY - margin)
    }

    /// What the app does at launch (thread prewarm, off main), plus a lab-only
    /// warm-up of the PNG encoder so the first `lab.snapshot` (which encodes on
    /// main) doesn't count ImageIO's plugin loading as a thread stall.
    static func prewarm() async {
        await ThreadViewController.prewarm()
        await Task.detached(priority: .userInitiated) {
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64, bitsPerSample: 8,
                                             samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
            _ = rep.representation(using: .png, properties: [:])
            if let cg = rep.cgImage { _ = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) }
        }.value
    }

    /// Lets AppKit run a couple of display cycles.
    static func settleFrames() async {
        try? await Task.sleep(nanoseconds: 40_000_000)
    }

    static func expectClean(_ lab: LabContext, _ rig: Rig, _ what: String) {
        let problems = rig.controller.debugAuditVisibleRows()
        lab.expect(problems.isEmpty, "\(what): \(problems.prefix(5).joined(separator: "; "))")
    }

    static func expectHeights(_ lab: LabContext, _ rig: Rig, _ what: String) async {
        let problems = await rig.controller.debugVerifyHeights()
        lab.expect(problems.isEmpty, "\(what): \(problems.prefix(5).joined(separator: "; "))")
    }

    /// Scrolls through the whole thread a viewport at a time, auditing every page.
    static func auditAllPages(_ lab: LabContext, _ rig: Rig, _ what: String) async {
        let s = rig.controller.debugState
        var y: CGFloat = 0
        var pages = 0
        while y < s.documentHeight && pages < 400 {
            rig.controller.debugScroll(toY: y)
            await settleFrames()
            expectClean(lab, rig, "\(what) page \(pages)")
            y += max(100, s.viewportHeight - 40)
            pages += 1
        }
    }
}
