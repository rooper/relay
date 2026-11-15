import AppKit
import CoreText
import Darwin
import ImageIO
import RelayCore
import RelayLab
import RelayUI

/// Fakes for the sidebar's contracts. Synthetic data only.
enum ListFakes {
    // MARK: Data (built off main)

    struct FakeError: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    /// Synthetic conversations with a few archived (every 17th), as the inbox feed would see them.
    static func conversations(count: Int, seed: UInt64 = 1, now: Date = Date()) -> [Conversation] {
        var convs = Synthetic.conversations(count: count, seed: seed, now: now)
        for i in convs.indices where i % 17 == 9 { convs[i].status = "archived" }
        return convs
    }

    /// ConversationRows the way the inbox feed prepares them (title, prefixed snippet, list time).
    static func rows(_ convs: [Conversation], now: Date = Date()) -> [ConversationRow] {
        let time = DateFormatter()
        time.timeStyle = .short
        time.dateStyle = .none
        let weekday = DateFormatter()
        weekday.setLocalizedDateFormatFromTemplate("EEEE")
        let short = DateFormatter()
        short.dateStyle = .short
        short.timeStyle = .none
        let cal = Calendar.current
        func label(_ ts: Int64) -> String {
            guard ts > 0 else { return "" }
            let d = Date(timeIntervalSince1970: TimeInterval(ts) / 1_000_000)
            if cal.isDateInToday(d) { return time.string(from: d) }
            if cal.isDateInYesterday(d) { return "Yesterday" }
            if let days = cal.dateComponents([.day], from: cal.startOfDay(for: d), to: cal.startOfDay(for: now)).day, days < 7 {
                return weekday.string(from: d)
            }
            return short.string(from: d)
        }
        return convs.map { row($0, label: label($0.lastTs)) }
    }

    static func row(_ c: Conversation, label: String) -> ConversationRow {
        var s = c.preview
        if s.isEmpty {
            s = " "
        } else if c.snippetFromMe {
            s = "You: " + s
        } else if c.isGroup && !c.snippetSender.isEmpty {
            s = "\(c.snippetSender): " + s
        }
        return ConversationRow(conversation: c, title: c.displayName, snippet: s, timeLabel: label)
    }

    /// Inbox/archive split, pinned first then newest first (the feed's order).
    static func snapshot(generation: UInt64, rows: [ConversationRow], error: String? = nil) -> InboxSnapshot {
        func ordered(_ r: [ConversationRow]) -> [ConversationRow] {
            r.filter(\.conversation.pinned) + r.filter { !$0.conversation.pinned }
        }
        let inbox = ordered(rows.filter { $0.conversation.isVisibleInInbox })
        let archive = ordered(rows.filter { $0.conversation.isArchived })
        let unread = inbox.filter { $0.conversation.unread && !$0.conversation.muted }.count
        return InboxSnapshot(generation: generation, inbox: inbox, archive: archive, unreadCount: unread, error: error)
    }

    // MARK: Feeds

    @MainActor
    final class Inbox: InboxFeeding {
        private(set) var current: InboxSnapshot
        private var handlers: [Int: @MainActor @Sendable (InboxSnapshot) -> Void] = [:]
        private var nextId = 0
        private(set) var pushes = 0

        init(_ initial: InboxSnapshot = .empty) { current = initial }

        func subscribe(_ onChange: @escaping @MainActor @Sendable (InboxSnapshot) -> Void) -> FeedSubscription {
            nextId += 1
            let id = nextId
            handlers[id] = onChange
            return FeedSubscription { [weak self] in
                Task { @MainActor in self?.handlers[id] = nil }
            }
        }

        func push(_ s: InboxSnapshot) {
            current = s
            pushes += 1
            for h in handlers.values { h(s) }
        }
    }

    @MainActor
    final class Session: SessionFeeding {
        private(set) var current: SessionSnapshot
        private var handlers: [Int: @MainActor @Sendable (SessionSnapshot) -> Void] = [:]
        private var nextId = 0

        init(_ initial: SessionSnapshot = Session.connected) { current = initial }

        static let connected = SessionSnapshot(link: .live, hub: HubStatus(state: "connected"), syncError: nil,
                                               lastSyncedAt: Date(), configError: nil)

        func subscribe(_ onChange: @escaping @MainActor @Sendable (SessionSnapshot) -> Void) -> FeedSubscription {
            nextId += 1
            let id = nextId
            handlers[id] = onChange
            return FeedSubscription { [weak self] in
                Task { @MainActor in self?.handlers[id] = nil }
            }
        }

        func push(_ s: SessionSnapshot) {
            current = s
            for h in handlers.values { h(s) }
        }
    }

    @MainActor
    final class Drafts: DraftsProviding {
        private var text: [String: String] = [:]
        private var handlers: [Int: @MainActor (Set<String>) -> Void] = [:]
        private var nextId = 0

        func draft(for conversationId: String) -> String? { text[conversationId] }

        func setDraft(_ t: String, for conversationId: String) {
            text[conversationId] = t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : t
            for h in handlers.values { h([conversationId]) }
        }

        func subscribe(_ onChange: @escaping @MainActor (Set<String>) -> Void) -> FeedSubscription {
            nextId += 1
            let id = nextId
            handlers[id] = onChange
            return FeedSubscription { [weak self] in
                Task { @MainActor in self?.handlers[id] = nil }
            }
        }
    }

    /// Coloured circles with initials, rendered off main after a small delay.
    @MainActor
    final class Media: MediaProviding {
        private var cache: [String: CGImage] = [:]
        private let placeholder: CGImage
        let delay: Double
        private(set) var renders = 0

        init(delay: Double = 0.02) throws {
            guard let p = Media.render(AvatarKey(participantId: "", initials: "", colorHex: "", isGroup: false),
                                       diameter: 8, scale: 1) else { throw FakeError(message: "couldn't render an avatar") }
            placeholder = p
            self.delay = delay
        }

        private static func cacheKey(_ k: AvatarKey, _ d: CGFloat, _ s: CGFloat) -> String {
            "\(k.participantId)|\(k.initials)|\(k.colorHex)|\(k.isGroup)|\(d)|\(s)"
        }

        func cachedAvatar(_ key: AvatarKey, diameter: CGFloat, scale: CGFloat) -> CGImage? {
            cache[Self.cacheKey(key, diameter, scale)]
        }

        func avatar(_ key: AvatarKey, diameter: CGFloat, scale: CGFloat) async -> CGImage {
            let k = Self.cacheKey(key, diameter, scale)
            if let c = cache[k] { return c }
            let delay = self.delay
            let img = await Task.detached(priority: .utility) { () -> CGImage? in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1e9))
                return Media.render(key, diameter: diameter, scale: scale)
            }.value
            renders += 1
            let out = img ?? placeholder
            cache[k] = out
            return out
        }

        func cachedThumbnail(_ message: Message, _ attachment: Attachment, maxPixel: Int) -> CGImage? { nil }
        func thumbnail(_ message: Message, _ attachment: Attachment, maxPixel: Int) async throws -> CGImage? { nil }

        nonisolated static func render(_ key: AvatarKey, diameter: CGFloat, scale: CGFloat) -> CGImage? {
            let px = max(1, Int(diameter * scale))
            guard let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            var rgb: (CGFloat, CGFloat, CGFloat) = (0.55, 0.58, 0.63)
            var hex = Substring(key.colorHex)
            if hex.hasPrefix("#") { hex = hex.dropFirst() }
            if hex.count == 6, let v = UInt32(hex, radix: 16) {
                rgb = (CGFloat((v >> 16) & 0xff) / 255, CGFloat((v >> 8) & 0xff) / 255, CGFloat(v & 0xff) / 255)
            }
            let rect = CGRect(x: 0, y: 0, width: px, height: px)
            let colors = [CGColor(srgbRed: rgb.0 * 0.92 + 0.08, green: rgb.1 * 0.92 + 0.08, blue: rgb.2 * 0.92 + 0.08, alpha: 1),
                          CGColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)] as CFArray
            ctx.addEllipse(in: rect)
            ctx.clip()
            if let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors, locations: [0, 1]) {
                ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: CGFloat(px)), end: .zero, options: [])
            }
            let text = key.initials.isEmpty ? (key.isGroup ? "👥" : "") : key.initials
            if !text.isEmpty {
                let font = CTFontCreateUIFontForLanguage(.system, CGFloat(px) * 0.4, nil)
                    ?? CTFontCreateWithName("Helvetica" as CFString, CGFloat(px) * 0.4, nil)
                let attrs: [NSAttributedString.Key: Any] = [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
                ]
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
                let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
                ctx.textPosition = CGPoint(x: (CGFloat(px) - bounds.width) / 2 - bounds.minX,
                                           y: (CGFloat(px) - bounds.height) / 2 - bounds.minY)
                CTLineDraw(line, ctx)
            }
            return ctx.makeImage()
        }
    }

    /// Message search over an in-memory LocalStore seeded with Synthetic data (off main).
    final class Search: SearchProviding {
        private let store: LocalStore
        private let conversations: [Conversation]
        private let now: Date

        private init(store: LocalStore, conversations: [Conversation], now: Date) {
            self.store = store
            self.conversations = conversations
            self.now = now
        }

        /// `messagesPer` messages for each of the first `seededConversations` conversations.
        static func make(conversations: [Conversation], seededConversations: Int = 300, messagesPer: Int = 30) async throws -> Search {
            try await Task.detached(priority: .userInitiated) {
                let store = try LocalStore(path: nil)
                let seeded = Array(conversations.prefix(seededConversations))
                var msgs: [Message] = []
                msgs.reserveCapacity(seeded.count * messagesPer)
                for c in seeded { msgs += Synthetic.messages(for: c, count: messagesPer) }
                _ = try store.apply(SyncPage(conversations: conversations, messages: msgs, next: 1, more: false))
                return Search(store: store, conversations: conversations, now: Date())
            }.value
        }

        func search(_ query: String) async throws -> SearchResults {
            try Task.checkCancellation()
            if query.lowercased().contains("fail") {
                throw FakeError(message: "the lab index refused the query")
            }
            guard !query.trimmingCharacters(in: .whitespaces).isEmpty else {
                return SearchResults(query: query, conversations: [], messages: [], capped: false)
            }
            let convs = PeopleIndex.conversations(matching: query, in: conversations)
            let hits = try store.search(query, limit: 200)
            try Task.checkCancellation()
            return SearchResults(query: query, conversations: ListFakes.rows(convs, now: now), messages: hits,
                                 capped: hits.count >= 200)
        }
    }

    /// Records every call.
    @MainActor
    final class Actions: RelayActions {
        private(set) var log: [String] = []
        private(set) var selected: [String?] = []

        func count(_ prefix: String) -> Int { log.filter { $0.hasPrefix(prefix) }.count }
        func clear() { log.removeAll(); selected.removeAll() }

        func select(conversationId: String?) { selected.append(conversationId); log.append("select \(conversationId ?? "nil")") }
        func startNewMessage() { log.append("startNewMessage") }
        func cancelNewMessage() { log.append("cancelNewMessage") }
        func open(searchHit: LocalStore.SearchHit) { log.append("open \(searchHit.id)") }
        func toggleUnread(_ c: Conversation) { log.append("toggleUnread \(c.id)") }
        func togglePin(_ c: Conversation) { log.append("togglePin \(c.id)") }
        func toggleMute(_ c: Conversation) { log.append("toggleMute \(c.id)") }
        func toggleArchive(_ c: Conversation) { log.append("toggleArchive \(c.id)") }
        func delete(_ c: Conversation) { log.append("delete \(c.id)") }
        func block(_ c: Conversation) { log.append("block \(c.id)") }
        func markReadIfNeeded(conversationId: String) { log.append("markRead \(conversationId)") }
        func addToContacts(number: String, suggestedName: String) { log.append("addToContacts \(number)") }
        func react(to message: Message, emoji: String) { log.append("react") }
        func reply(to message: Message) { log.append("reply") }
        func retry(_ message: Message) { log.append("retry") }
        func deleteMessage(_ message: Message) { log.append("deleteMessage") }
        func saveAttachment(_ message: Message, _ attachment: Attachment) { log.append("saveAttachment") }
        func copyAttachment(_ message: Message, _ attachment: Attachment) { log.append("copyAttachment") }
        func openAttachment(_ message: Message, _ attachment: Attachment) { log.append("openAttachment") }
        func copyText(_ text: String) { log.append("copyText \(text)") }
        func send(text: String, conversationId: String, replyToId: String?) async -> Bool { log.append("send"); return true }
        func sendFiles(_ urls: [URL], conversationId: String, caption: String?) { log.append("sendFiles") }
        func sendNew(to recipients: [Person], groupName: String, text: String, files: [URL]) async -> Bool { log.append("sendNew"); return true }
        func typingPing(conversationId: String) { log.append("typingPing") }
        func stageFiles(_ urls: [URL], conversationId: String) { log.append("stageFiles") }
        func openSettings() { log.append("openSettings") }
        func openPairing() { log.append("openPairing") }
        func reclaim() { log.append("reclaim") }
        func resync() { log.append("resync") }
    }

    // MARK: Harness

    /// The sidebar in an NSSplitViewController sidebar item (as the app will
    /// host it) inside an offscreen window, with every fake wired up.
    @MainActor
    final class Harness {
        let window: OffscreenWindow
        let split: NSSplitViewController
        let sidebar: SidebarViewController
        let inbox: Inbox
        let session: Session
        let drafts: Drafts
        let media: Media
        let actions: Actions
        let search: Search
        let conversations: [Conversation]
        private(set) var rows: [ConversationRow]
        private(set) var generation: UInt64 = 1

        /// Scenario name, the PNG file prefix (LabContext's convention: "<scenario>-<name>.png").
        private(set) var scenario = "list"

        private static var warmedUp = false

        /// AppKit loads assets the first time a process makes a search field,
        /// a push button, a sidebar split item or a source-list table (26, 10–20,
        /// up to 90 and ~9 ms). That's launch cost, not a sidebar freeze: pay it
        /// once per process, one piece per run-loop turn (like LabRunner.warmUp).
        static func warmUpOnce(_ lab: LabContext) async {
            guard !warmedUp else { return }
            warmedUp = true
            let steps: [@MainActor () -> Void] = [
                { _ = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: nil) },
                { let s = NSSearchField(); _ = s.intrinsicContentSize },
                { let b = NSButton(title: "Warm", target: nil, action: nil); b.controlSize = .small; _ = b.intrinsicContentSize },
                { let b = NSButton(); b.isBordered = false; b.title = "Warm"; _ = b.intrinsicContentSize },
            ]
            for step in steps {
                step()
                await lab.pump(0.05)
            }
            let split = NSSplitViewController()
            _ = split.view
            await lab.pump(0.05)
            let side = NSViewController()
            side.view = NSView()
            split.addSplitViewItem(NSSplitViewItem(sidebarWithViewController: side))
            await lab.pump(0.05)
            let w = OffscreenWindow(size: NSSize(width: 500, height: 300))
            w.contentViewController = split
            await lab.pump(0.05)
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
            let table = NSTableView()
            table.style = .sourceList
            table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("c")))
            scroll.documentView = table
            side.view.addSubview(scroll)
            w.showOffscreen()
            await lab.pump(0.2)
            w.orderOut(nil)
            w.close()
            await lab.pump(0.1)
            // A tiny sidebar: first cells, fonts and symbols with only a few rows to draw.
            let now = Date()
            let convs = ListFakes.conversations(count: 6, now: now)
            let tiny = ListFakes.snapshot(generation: 1, rows: ListFakes.rows(convs, now: now))
            guard let media = try? Media(delay: 0), let search = try? await Search.make(conversations: convs, seededConversations: 2, messagesPer: 3)
            else { return }
            let vc = SidebarViewController(inbox: Inbox(tiny), session: Session(), search: search, drafts: Drafts(),
                                           media: media, actions: Actions())
            _ = vc.view
            await lab.pump(0.05)
            vc.view.frame = NSRect(x: 0, y: 0, width: 320, height: 500)
            vc.view.layoutSubtreeIfNeeded()
            await lab.pump(0.05)
            let tw = OffscreenWindow(size: NSSize(width: 320, height: 500))
            tw.contentViewController = vc
            await lab.pump(0.05)
            tw.showOffscreen()
            await lab.pump(0.2)
            tw.orderOut(nil)
            tw.close()
            await lab.pump(0.1)
        }

        static func make(_ lab: LabContext, scenario: String, count: Int = 1600, size: NSSize = NSSize(width: 680, height: 720),
                         session: SessionSnapshot = Session.connected) async throws -> Harness {
            await warmUpOnce(lab)
            let now = Date()
            let (convs, rows) = await Task.detached(priority: .userInitiated) { () -> ([Conversation], [ConversationRow]) in
                let c = ListFakes.conversations(count: count, now: now)
                return (c, ListFakes.rows(c, now: now))
            }.value
            let snap = await Task.detached { ListFakes.snapshot(generation: 1, rows: rows) }.value
            let search = try await Search.make(conversations: convs)
            let h = try Harness(lab, size: size, conversations: convs, rows: rows, snapshot: snap, search: search, session: session)
            h.scenario = scenario
            // Window setup is lab cost, not the sidebar's: give each step its own run-loop turn.
            var spans: [String] = []
            func record(_ what: String) { spans.append(String(format: "%@ %.0f", what, lab.monitor.recentMaxMs(seconds: 0.1))) }
            await lab.pump(0.1)
            _ = h.sidebar.view
            await lab.pump(0.1)
            record("sidebarView")
            await h.settle(lab, "first snapshot")
            // Cells are made on the first layout; give that its own turn before the window install.
            h.sidebar.view.frame = NSRect(x: 0, y: 0, width: 320, height: size.height)
            h.sidebar.view.layoutSubtreeIfNeeded()
            await lab.pump(0.1)
            record("sidebarLayout")
            _ = h.split.view
            await lab.pump(0.1)
            record("splitView")
            h.window.contentViewController = h.split
            await lab.pump(0.1)
            record("contentVC")
            h.window.setFrame(NSRect(origin: OffscreenWindow.origin, size: size), display: false)
            h.split.splitView.setPosition(320, ofDividerAt: 0)
            await lab.pump(0.1)
            record("frame")
            h.window.showOffscreen()
            await lab.pump(0.1)
            record("show")
            await h.settle(lab, "first snapshot")
            await lab.pump(0.1)
            record("first-render")
            lab.note("setup spans (ms): " + spans.joined(separator: ", "))
            return h
        }

        private init(_ lab: LabContext, size: NSSize, conversations: [Conversation], rows: [ConversationRow],
                     snapshot: InboxSnapshot, search: Search, session: SessionSnapshot) throws {
            self.conversations = conversations
            self.rows = rows
            self.search = search
            inbox = Inbox(snapshot)
            self.session = Session(session)
            drafts = Drafts()
            media = try Media()
            actions = Actions()
            sidebar = SidebarViewController(inbox: inbox, session: self.session, search: search, drafts: drafts,
                                            media: media, actions: actions)
            sidebar.drawsSidebarMaterial = false
            split = NSSplitViewController()
            let sideItem = NSSplitViewItem(sidebarWithViewController: sidebar)
            sideItem.minimumThickness = 270
            sideItem.maximumThickness = 440
            sideItem.canCollapse = false
            let detail = NSViewController()
            detail.view = NSView(frame: NSRect(x: 0, y: 0, width: 500, height: 600))
            split.addSplitViewItem(sideItem)
            split.addSplitViewItem(NSSplitViewItem(viewController: detail))
            window = lab.makeWindow(size: size, title: "Relay Lab — Sidebar")
            window.titlebarAppearsTransparent = true
            window.appearance = NSAppearance(named: .aqua)   // "-light" PNGs regardless of the system setting
        }

        func table(_ id: String = "ListConversationTable") -> NSTableView? {
            Self.find(in: sidebar.view) { ($0 as? NSTableView)?.identifier?.rawValue == id } as? NSTableView
        }

        var searchField: NSSearchField? {
            Self.find(in: sidebar.view) { $0 is NSSearchField } as? NSSearchField
        }

        static func find(in view: NSView, _ match: (NSView) -> Bool) -> NSView? {
            if match(view) { return view }
            for s in view.subviews {
                if let v = find(in: s, match) { return v }
            }
            return nil
        }

        static func all(in view: NSView, _ match: (NSView) -> Bool) -> [NSView] {
            var out: [NSView] = match(view) ? [view] : []
            for s in view.subviews { out += all(in: s, match) }
            return out
        }

        /// Waits for the sidebar to apply everything it was given.
        @discardableResult
        func settle(_ lab: LabContext, timeout: Double = 3, _ what: String) async -> Bool {
            let start = ProcessInfo.processInfo.systemUptime
            while ProcessInfo.processInfo.systemUptime - start < timeout {
                if sidebar.isSettled { return true }
                await lab.pump(0.01)
            }
            lab.expect(false, "sidebar didn't settle within \(timeout) s (\(what))")
            return false
        }

        /// Replaces the rows and pushes the next snapshot (built off main).
        func push(rows new: [ConversationRow], error: String? = nil) async {
            rows = new
            generation += 1
            let g = generation
            let snap = await Task.detached { ListFakes.snapshot(generation: g, rows: new, error: error) }.value
            inbox.push(snap)
        }

        func setAppearance(_ dark: Bool) {
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        }

        /// A PNG of the window. The window-server capture takes 25–120 ms, so it
        /// runs off the main thread (CoreGraphics + ImageIO are thread-safe);
        /// LabContext.snapshot would block main for that long.
        func shot(_ lab: LabContext, _ name: String) async {
            await lab.pump(0.03)
            let id = UInt32(window.windowNumber)
            let url = lab.outDir.appendingPathComponent("\(scenario)-\(name).png")
            let t0 = ProcessInfo.processInfo.systemUptime
            let ok = await Task.detached(priority: .utility) { Harness.capture(windowId: id, to: url) }.value
            lab.expect(ok, "snapshot \(name): couldn't capture the window")
            lab.note(String(format: "snapshot %@: %.0f ms off main", name, (ProcessInfo.processInfo.systemUptime - t0) * 1000))
        }

        nonisolated static func capture(windowId: UInt32, to url: URL) -> Bool {
            typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
            // Looked up at run time: the symbol is deprecated in the SDK but works for our own windows.
            guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return false }
            let create = unsafeBitCast(sym, to: CreateImage.self)
            // .null bounds = the window's own bounds; 1<<3 = including this window; 1<<0 = ignore framing.
            guard let image = create(.null, 1 << 3, windowId, 1 << 0)?.takeRetainedValue(),
                  let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return false }
            CGImageDestinationAddImage(dest, image, nil)
            return CGImageDestinationFinalize(dest)
        }

        /// Light and dark PNGs of the current state.
        func snapshots(_ lab: LabContext, _ name: String) async {
            for dark in [false, true] {
                setAppearance(dark)
                await lab.pump(0.15)
                await shot(lab, "\(name)-\(dark ? "dark" : "light")")
            }
            setAppearance(false)
            await lab.pump(0.1)
        }

        /// A key event sent straight to the table (not through the window server).
        static func key(_ code: UInt16, _ chars: String, window: NSWindow) -> NSEvent? {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                             windowNumber: window.windowNumber, context: nil, characters: chars,
                             charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)
        }

        static func char(_ v: Int) -> String { UnicodeScalar(UInt32(v)).map { String(Character($0)) } ?? "" }
        static let downArrow = (UInt16(125), char(NSDownArrowFunctionKey))
        static let upArrow = (UInt16(126), char(NSUpArrowFunctionKey))
        static let deleteKey = (UInt16(51), char(NSDeleteCharacter))
    }
}
