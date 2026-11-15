import AppKit
import RelayCore
import RelayLab
import RelayUI
import SwiftUI

/// The app-level scenarios (run by scripts/gate.sh). They run in this
/// order with `RELAY_LAB=all`; app-launch-cold builds the shared store
/// (`lab-main.sqlite`) the later ones reuse (each syncs first if needed).
@MainActor
enum AppScenarios {
    static var all: [any LabScenario] {
        [AppLaunchCold(), AppRestoreLast(), AppSelectSweep(), AppSyncFlood(), AppResize(), AppSearch(),
         AppNewMessage(), AppActions(), AppMenus(), AppNotifications(), AppContacts(), AppSettings(), AppNoConfig()]
    }
}

/// Fresh dev dir store: the whole initial sync from the seeded hub (1,600+
/// conversations, ~43k messages) while the inbox and a 10k-message thread are on screen.
struct AppLaunchCold: LabScenario {
    let name = "app-launch-cold"
    var timeout: Double { 360 }

    func run(_ lab: LabContext) async throws {
        lab.step("launch")
        AppLabSession.removeStore("main")
        AppLabSession.resetDefaults()
        await ThreadViewController.prewarm()
        let t0 = ProcessInfo.processInfo.systemUptime
        let s = try await AppLabSession.open(lab)
        defer { s.close() }
        lab.expect(s.app.storeError == nil, "store didn't open: \(s.app.storeError ?? "")")
        lab.expect(s.app.configError == nil, "dev config: \(s.app.configError?.message ?? "")")
        lab.expect(s.content?.mode == .placeholder, "a fresh launch should show the placeholder, got \(String(describing: s.content?.mode))")
        lab.expect(s.window.title == "Relay", "title \(s.window.title)")

        lab.step("open-thread-while-syncing")
        await lab.pump(0.5)
        s.click(Synthetic.FuzzID.big)
        lab.expect(s.content?.mode == .conversation(Synthetic.FuzzID.big), "the 10k thread didn't open")

        lab.step("sync")
        let synced = await s.waitForSync(lab, timeout: 300)
        let secs = ProcessInfo.processInfo.systemUptime - t0
        lab.metric("initial sync (launch → inbox complete)", secs, "s")
        guard synced else { return }
        lab.expect(s.app.engine?.syncError == nil, "sync error: \(s.app.engine?.syncError ?? "")")
        let store = s.app.store
        let counts = await Task.detached { () -> (Int, Int) in
            let m = (try? store?.writer.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message") ?? 0 }) ?? 0
            let c = (try? store?.writer.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM conversation") ?? 0 }) ?? 0
            return (m, c)
        }.value
        lab.metric("messages synced", Double(counts.0), "")
        lab.metric("conversations synced", Double(counts.1), "")
        lab.expect(counts.0 >= 35_000, "only \(counts.0) messages synced (want 35k+)")
        lab.expect(counts.1 >= 1_600, "only \(counts.1) conversations synced")
        let d = s.sidebar?.debugState
        lab.expect((d?.visibleConversations ?? 0) >= 1_500, "sidebar shows \(d?.visibleConversations ?? 0) conversations")
        await s.waitForThread(lab, Synthetic.FuzzID.big, timeout: 20)
        lab.expect((s.pane?.thread.debugState.itemCount ?? 0) >= 300, "the 10k thread shows \(s.pane?.thread.debugState.itemCount ?? 0) rows")
        lab.expect(s.window.title == "Big Thread", "title while the big thread is open: \(s.window.title)")
        lab.expect(s.app.badgeLabel != nil, "no Dock badge with unread conversations")

        lab.step("inbox-thread")
        s.click("c1")
        await s.waitForThread(lab, "c1")
        await lab.waitForIdle(timeout: 10, "after the cold sync")
        await lab.snapshotAppearances(s.window, "inbox-thread", settle: 0.4)
        s.click("c3")
        await s.waitForThread(lab, "c3")
        await lab.pump(0.3)
        await lab.snapshotAppearances(s.window, "group-thread", settle: 0.4)
        await lab.waitForIdle(timeout: 5, "after the snapshots")
    }
}

/// Quit with a conversation open → it's open again at launch; quit with
/// nothing selected → the placeholder.
struct AppRestoreLast: LabScenario {
    let name = "app-restore-last"
    var timeout: Double { 300 }

    func run(_ lab: LabContext) async throws {
        lab.step("first-launch")
        let a = try await AppLabSession.open(lab)
        await a.waitForSync(lab)
        a.click("c3")
        await a.waitForThread(lab, "c3")
        a.close()
        await lab.pump(0.3)

        lab.step("relaunch")
        let b = try await AppLabSession.open(lab)
        lab.expect(b.app.selectedConversationId == "c3", "relaunch selected \(b.app.selectedConversationId ?? "nothing"), want c3")
        lab.expect(b.content?.mode == .conversation("c3"), "relaunch content \(String(describing: b.content?.mode))")
        await b.waitForSidebar(lab)
        lab.expect(b.sidebar?.selectedConversationId == "c3", "sidebar selection after relaunch: \(b.sidebar?.selectedConversationId ?? "none")")
        await b.waitForThread(lab, "c3")
        await AppLabSession.until(lab, 5, "the window title") { b.window.title == "Friday BBQ" }
        lab.expect(b.window.subtitle.contains("people"), "group subtitle: \(b.window.subtitle)")

        lab.step("deselect")
        b.app.setSelection(nil, updateSidebar: true)
        lab.expect(b.content?.mode == .placeholder, "deselect didn't show the placeholder")
        b.close()
        await lab.pump(0.3)

        lab.step("relaunch-empty")
        let c = try await AppLabSession.open(lab)
        defer { c.close() }
        lab.expect(c.app.selectedConversationId == nil, "relaunch after deselect selected \(c.app.selectedConversationId ?? "")")
        lab.expect(c.content?.mode == .placeholder, "relaunch after deselect: \(String(describing: c.content?.mode))")
        lab.expect(c.content?.placeholder?.text == "Select a conversation", "placeholder text: \(c.content?.placeholder?.text ?? "")")
        await c.waitForSidebar(lab)
        await lab.waitForIdle(timeout: 5, "placeholder")
        await lab.snapshotAppearances(c.window, "placeholder", settle: 0.3)
    }
}

/// Clicks through 100 conversations, including the fuzz set, c8 and the 10k thread.
struct AppSelectSweep: LabScenario {
    let name = "app-select-sweep"
    var timeout: Double { 300 }

    func run(_ lab: LabContext) async throws {
        let s = try await AppLabSession.open(lab)
        defer { s.close() }
        await s.waitForSync(lab)
        lab.step("sweep")
        var ids = Synthetic.FuzzID.all + (1...8).map { "c\($0)" }
        for r in s.app.inboxFeed.current.inbox where ids.count < 100 && !ids.contains(r.id) { ids.append(r.id) }
        lab.expect(ids.count == 100, "only \(ids.count) conversations to sweep")
        for (k, id) in ids.enumerated() {
            s.click(id)
            if k % 10 == 9 {
                await s.waitForThread(lab, id, timeout: 10)
            } else {
                await lab.pump(k % 3 == 0 ? 0.06 : 0.015)
            }
        }
        let last = ids.last ?? ""
        lab.expect(s.content?.mode == .conversation(last), "after the sweep the content shows \(String(describing: s.content?.mode))")
        lab.expect(s.sidebar?.selectedConversationId == last, "sidebar selection after the sweep: \(s.sidebar?.selectedConversationId ?? "none")")
        await s.waitForThread(lab, last)
        await lab.waitForIdle(timeout: 8, "after the sweep")
        let rss = CPUMeter.residentMB()
        lab.metric("RSS after the sweep", rss, "MB")
        lab.expect(rss < 1_500, String(format: "RSS %.0f MB after the sweep (ceiling 1,500 MB)", rss))
    }
}

/// 30 pages × 1,000 messages written to the app's own store (as SyncEngine
/// would) while a thread is open and the sidebar is showing.
struct AppSyncFlood: LabScenario {
    let name = "app-sync-flood"
    var timeout: Double { 420 }

    func run(_ lab: LabContext) async throws {
        lab.step("prepare")
        // Its own store: flood rows would otherwise shadow the hub's later updates.
        AppLabSession.removeStore("flood")
        let s = try await AppLabSession.open(lab, store: "flood")
        defer {
            s.close()
            AppLabSession.removeStore("flood")
        }
        await s.waitForSync(lab, timeout: 300)
        s.click("c1")
        await s.waitForThread(lab, "c1")
        guard let store = s.app.store else { return lab.expect(false, "no store") }
        let convs = s.app.inboxFeed.current.inbox.map(\.conversation)
        let before = s.pane?.thread.debugState.itemCount ?? 0
        let gen0 = s.sidebar?.debugState.appliedGeneration ?? 0

        lab.step("flood")
        let t0 = ProcessInfo.processInfo.systemUptime
        let result = try await AppFlood.run(store: store, conversations: convs, focus: "c1", pages: 30, size: 1_000)
        lab.metric("flood pages written", Double(result.pages), "")
        lab.metric("max page commit", result.maxPageMs)
        await AppLabSession.until(lab, 30, "the thread to show the flood") {
            (s.pane?.thread.debugState.itemCount ?? 0) > before && s.pane?.thread.debugState.layoutPending == false
        }
        await s.waitForSidebar(lab, timeout: 20)
        lab.metric("flood → settled", ProcessInfo.processInfo.systemUptime - t0, "s")
        let d = s.pane?.thread.debugState
        lab.expect(d?.isAtBottom == true, "the open thread didn't stay at the bottom during the flood")
        lab.expect((s.sidebar?.debugState.appliedGeneration ?? 0) > gen0, "the sidebar never applied a flood snapshot")
        lab.expect(s.row("c1")?.snippet.contains("flood") == true, "c1's snippet isn't the newest flood message")
        await lab.waitForIdle(timeout: 10, "after the flood")
    }
}

/// Writes LabStore-style sync pages into a store off main.
enum AppFlood {
    struct Result: Sendable {
        var pages: Int
        var maxPageMs: Double
    }

    static func run(store: LocalStore, conversations: [Conversation], focus: String, pages: Int, size: Int) async throws -> Result {
        try await Task.detached(priority: .userInitiated) {
            var rng = SplitMix64(seed: 0xF100D)
            var byId = Dictionary(conversations.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let ids = conversations.map(\.id)
            var seq: Int64 = 900_000_000
            var ts = Int64(Date().timeIntervalSince1970 * 1_000_000)
            var maxMs = 0.0
            for p in 0..<pages {
                var touched: [String: Conversation] = [:]
                var msgs: [Message] = []
                msgs.reserveCapacity(size)
                for k in 0..<size {
                    let cid = k % 10 == 0 ? focus : (ids.randomElement(using: &rng) ?? focus)
                    guard var c = touched[cid] ?? byId[cid] else { continue }
                    seq += 1
                    ts += Int64.random(in: 1_000...40_000, using: &rng)
                    let others = c.otherParticipants
                    let fromMe = others.isEmpty || Int.random(in: 0..<4, using: &rng) == 0
                    let sender = fromMe ? Synthetic.me : others[Int.random(in: 0..<others.count, using: &rng)]
                    let text = "flood \(p) message \(k): " + Synthetic.sentence(&rng)
                    msgs.append(Message(id: "appflood\(p)-\(k)", seq: seq, conversationId: cid, senderId: sender.id,
                                        senderName: fromMe ? "" : sender.name, fromMe: fromMe, ts: ts,
                                        status: fromMe ? "delivered" : "received", protocol: c.protocol, text: text))
                    seq += 1
                    c.seq = seq
                    c.lastTs = ts
                    c.snippet = text
                    c.snippetFromMe = fromMe
                    c.snippetSender = fromMe ? "" : sender.displayName
                    touched[cid] = c
                }
                for (id, c) in touched { byId[id] = c }
                let a = ProcessInfo.processInfo.systemUptime
                // next: 0 keeps the sync cursor where the hub left it.
                try store.apply(SyncPage(conversations: Array(touched.values), messages: msgs, next: 0, more: p < pages - 1))
                maxMs = max(maxMs, (ProcessInfo.processInfo.systemUptime - a) * 1000)
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            return Result(pages: pages, maxPageMs: maxMs)
        }.value
    }
}

/// Live window resize (shrink to the minimum, grow, back) and divider drags,
/// with a long-text thread open.
struct AppResize: LabScenario {
    let name = "app-resize"
    var timeout: Double { 300 }

    func run(_ lab: LabContext) async throws {
        let s = try await AppLabSession.open(lab)
        defer { s.close() }
        await s.waitForSync(lab)
        s.click(Synthetic.FuzzID.texts)
        await s.waitForThread(lab, Synthetic.FuzzID.texts)
        lab.step("window")
        let start = s.window.frame.size
        await lab.liveResize(s.window, through: LabLiveResize.drag(from: start, min: NSSize(width: 780, height: 520),
                                                                    max: NSSize(width: 1500, height: 950), steps: 40))
        await AppLabSession.until(lab, 10, "the thread to re-lay out after the resize") {
            s.pane?.thread.debugState.layoutPending == false
        }
        lab.expect(abs(s.window.frame.width - start.width) < 1, "window didn't return to its size")

        lab.step("divider")
        let splitView = s.wc?.split.splitView
        LabLiveResize.willStart(s.window)
        let steps = Array(stride(from: 320, through: 470, by: 10)) + Array(stride(from: 470, through: 230, by: -10))
            + Array(stride(from: 230, through: 320, by: 10))
        for x in steps {
            splitView?.setPosition(CGFloat(x), ofDividerAt: 0)
            await lab.pump(1.0 / 60)
        }
        LabLiveResize.didEnd(s.window)
        await lab.pump(0.3)
        let sidebarW = s.sidebar?.view.frame.width ?? 0
        lab.expect(sidebarW >= 269 && sidebarW <= 441, "sidebar width \(sidebarW) outside 270–440")
        lab.metric("sidebar width after the drag", Double(sidebarW), "pt")
        splitView?.setPosition(200, ofDividerAt: 0)
        await lab.pump(0.2)
        let minW = s.sidebar?.view.frame.width ?? 0
        lab.expect(minW >= 269, "sidebar went below its minimum: \(minW)")
        splitView?.setPosition(700, ofDividerAt: 0)
        await lab.pump(0.2)
        let maxW = s.sidebar?.view.frame.width ?? 0
        lab.expect(maxW <= 441, "sidebar went past its maximum: \(maxW)")
        splitView?.setPosition(MainWindowController.sidebarIdeal, ofDividerAt: 0)
        await AppLabSession.until(lab, 10, "the thread to settle after the divider moves") {
            s.pane?.thread.debugState.layoutPending == false
        }
        await lab.waitForIdle(timeout: 8, "after resizing")
        await lab.snapshotAppearances(s.window, "long-texts", settle: 0.3)
    }
}

/// Ten queries typed character by character into the sidebar's search
/// field, then a message hit opened, scrolled to and flashed.
struct AppSearch: LabScenario {
    let name = "app-search"
    var timeout: Double { 300 }

    func run(_ lab: LabContext) async throws {
        let s = try await AppLabSession.open(lab)
        defer { s.close() }
        await s.waitForSync(lab)
        guard let sidebar = s.sidebar else { return lab.expect(false, "no sidebar") }
        lab.step("type")
        sidebar.focusSearch()
        guard let field = AppLabSession.find(NSSearchField.self, in: sidebar.view) else { return lab.expect(false, "no search field") }
        let queries = ["filler 12", "group message", "see you", "مرحبا", "日本語", "Avery", "555", "line 7", "BBQ", "zzzz-no-match"]
        for q in queries {
            sidebar.searchText = ""
            await lab.pump(0.05)
            await AppLabSession.type(q, into: field, lab, perChar: 0.03)
            await AppLabSession.until(lab, 10, "search results for \(q)") { sidebar.isSettled && sidebar.debugState.showingSearch }
            let d = sidebar.debugState
            lab.note("\(q): \(d.searchRows) rows \(d.searchTitles.prefix(3))")
            if q == "zzzz-no-match" {
                lab.expect(d.searchTitles.contains { $0.contains("Nothing matches") || $0.contains("No ") }, "no-match note missing: \(d.searchTitles)")
            } else {
                lab.expect(d.searchRows > 0, "no results for \(q)")
            }
        }
        lab.step("results-snapshot")
        sidebar.searchText = ""
        await AppLabSession.type("filler 1", into: field, lab, perChar: 0.02)
        await AppLabSession.until(lab, 10, "results") { sidebar.isSettled && sidebar.debugState.searchRows > 0 }
        s.click("c1")
        await s.waitForThread(lab, "c1")
        await lab.waitForIdle(timeout: 5, "search results")
        await lab.snapshotAppearances(s.window, "search", settle: 0.3)

        lab.step("open-hit")
        let results = try await s.app.search.search("filler 40 line 3")
        guard let hit = results.messages.first(where: { $0.conversation.id == "f0040" }) ?? results.messages.first else {
            return lab.expect(false, "no message hit for the open-hit check")
        }
        s.sidebar?.setSelection(hit.conversation.id)
        s.app.open(searchHit: hit)
        lab.expect(s.content?.mode == .conversation(hit.conversation.id), "the hit's conversation didn't open")
        await AppLabSession.until(lab, 10, "the hit to flash") {
            s.pane?.thread.debugState.flashingMessageId == hit.message.id
        }

        lab.step("clear")
        sidebar.searchText = ""
        await AppLabSession.until(lab, 5, "the list to come back") { !sidebar.debugState.showingSearch }
        await lab.waitForIdle(timeout: 8, "after searching")
    }
}

/// New Message: the To: field, a recipient who has a conversation (embedded
/// below), a failing send (the dev hub can't reach Google), cancel.
struct AppNewMessage: LabScenario {
    let name = "app-new-message"
    var timeout: Double { 300 }

    func run(_ lab: LabContext) async throws {
        let s = try await AppLabSession.open(lab)
        defer { s.close() }
        await s.waitForSync(lab)
        s.click("c2")
        await s.waitForThread(lab, "c2")

        lab.step("open")
        s.app.startNewMessage()
        lab.expect(s.content?.mode == .newMessage, "New Message didn't open")
        lab.expect(s.app.selectedConversationId == nil, "a conversation stayed selected while composing")
        lab.expect(s.sidebar?.isComposing == true, "the sidebar has no New Message row")
        lab.expect(s.window.title == "New Message", "title \(s.window.title)")
        guard let nm = s.content?.newMessage else { return lab.expect(false, "no New Message controller") }
        await lab.pump(0.3)

        lab.step("recipient")
        await AppLabSession.type("Avery", into: nm.recipientField, lab)
        await AppLabSession.until(lab, 10, "suggestions for Avery") { nm.suggestions.contains { $0.name == "Avery Test" } }
        if let avery = nm.suggestions.first(where: { $0.name == "Avery Test" }) { nm.addRecipient(avery) }
        await AppLabSession.until(lab, 10, "the existing conversation with Avery") { nm.matchedConversation?.id == "c1" }
        lab.expect(nm.embeddedController is ConversationPane, "the existing conversation isn't embedded")
        lab.expect(s.window.subtitle == "Existing conversation · RCS", "subtitle \(s.window.subtitle)")
        if let pane = nm.embeddedController as? ConversationPane {
            await AppLabSession.until(lab, 10, "the embedded thread") { pane.thread.debugState.appliedGeneration > 0 }
        }
        await lab.waitForIdle(timeout: 5, "new message")
        await lab.snapshotAppearances(s.window, "new-message", settle: 0.3)

        lab.step("send-new")
        nm.setRecipients([Person(name: "", number: "+15550142424", formattedNumber: "+1 555-014-2424")])
        await AppLabSession.until(lab, 5, "the composer for a new conversation") { nm.matchedConversation == nil && nm.embeddedController == nil }
        nm.composer.textView.insertText("hello from the lab", replacementRange: nm.composer.textView.selectedRange())
        await lab.pump(0.1)
        let ok = await s.app.sendNew(to: nm.recipients, groupName: "", text: "hello from the lab", files: [])
        lab.expect(!ok, "sendNew succeeded against a hub without Google")
        lab.expect(s.recorder.errors.contains { $0.hasPrefix("Couldn't start the conversation:") },
                   "no visible error for the failed send: \(s.recorder.errors)")
        lab.expect(s.content?.mode == .newMessage, "a failed send left New Message")

        lab.step("cancel")
        nm.cancelOperation(nil)
        lab.expect(s.content?.mode == .placeholder, "cancel didn't leave New Message: \(String(describing: s.content?.mode))")
        lab.expect(s.sidebar?.isComposing == false, "the New Message row stayed")
        await lab.waitForIdle(timeout: 5, "after cancel")
    }
}

/// Conversation actions against the dev hub: pin, mute and mark unread are
/// accepted (the hub keeps them locally); archive, delete, mark read and
/// reactions need Google, so they show at once, are undone, and an error appears.
struct AppActions: LabScenario {
    let name = "app-actions"
    var timeout: Double { 300 }

    func run(_ lab: LabContext) async throws {
        let s = try await AppLabSession.open(lab)
        defer { s.close() }
        await s.waitForSync(lab)
        let id = "f0011"
        guard let c0 = s.row(id)?.conversation else { return lab.expect(false, "no \(id)") }

        lab.step("pin")
        let pinTarget = !c0.pinned
        s.app.togglePin(c0)
        await AppLabSession.until(lab, 3, "the pin to show at once") { s.row(id)?.conversation.pinned == pinTarget }
        await lab.pump(2)
        lab.expect(s.row(id)?.conversation.pinned == pinTarget, "the hub's answer undid the pin")
        if let c = s.row(id)?.conversation { s.app.togglePin(c) }
        await AppLabSession.until(lab, 3, "unpin") { s.row(id)?.conversation.pinned == c0.pinned }

        lab.step("mute")
        if let c = s.row(id)?.conversation { s.app.toggleMute(c) }
        await AppLabSession.until(lab, 3, "mute") { s.row(id)?.conversation.muted == !c0.muted }
        await lab.pump(1.5)
        lab.expect(s.row(id)?.conversation.muted == !c0.muted, "the hub's answer undid the mute")
        if let c = s.row(id)?.conversation { s.app.toggleMute(c) }
        await AppLabSession.until(lab, 3, "unmute") { s.row(id)?.conversation.muted == c0.muted }
        lab.expect(s.recorder.errors.isEmpty, "unexpected errors: \(s.recorder.errors)")

        lab.step("archive-undone")
        s.click(id)
        await s.waitForThread(lab, id)
        let neighbour = AppActions.neighbour(of: id, in: s.app.visibleConversations)
        if let c = s.row(id)?.conversation { s.app.toggleArchive(c) }
        lab.expect(s.app.selectedConversationId == neighbour, "archiving the open conversation selected \(s.app.selectedConversationId ?? "nothing"), want \(neighbour ?? "nothing")")
        await AppLabSession.until(lab, 3, "the archive to show at once") { s.row(id)?.conversation.isArchived == true }
        await AppLabSession.until(lab, 20, "the refused archive to be undone") {
            s.row(id)?.conversation.isArchived == false && !s.recorder.errors.isEmpty
        }
        lab.expect(s.recorder.errors.last?.hasPrefix("Couldn't archive:") == true, "archive error: \(s.recorder.errors)")

        lab.step("unread-read")
        s.recorder.reset()
        if let c = s.row(id)?.conversation, !c.unread { s.app.toggleUnread(c) }
        await AppLabSession.until(lab, 5, "mark unread") { s.row(id)?.conversation.unread == true }
        await lab.pump(1.5)
        lab.expect(s.row(id)?.conversation.unread == true, "the hub's answer undid mark unread")
        // Read on the phone already: the hub just drops its "marked unread".
        if let c = s.row(id)?.conversation { s.app.toggleUnread(c) }
        await AppLabSession.until(lab, 10, "mark read") { s.row(id)?.conversation.unread == false }
        // Unread on the phone: marking it read needs Google, so it fails visibly and stays unread.
        if let phoneUnread = s.app.inboxFeed.current.inbox.first(where: { $0.id.hasPrefix("f0") && $0.conversation.unread && !$0.conversation.markedUnread })?.conversation {
            s.app.toggleUnread(phoneUnread)
            await AppLabSession.until(lab, 20, "the mark-read error") { s.recorder.errors.contains { $0.hasPrefix("Couldn't mark as read:") } }
            lab.expect(s.row(phoneUnread.id)?.conversation.unread == true, "a refused mark-read cleared the unread dot")
        } else {
            lab.expect(false, "no phone-unread conversation for the mark-read error")
        }

        lab.step("delete")
        s.recorder.reset()
        s.recorder.confirmAnswer = false
        if let c = s.row(id)?.conversation { s.app.delete(c) }
        lab.expect(s.recorder.confirmations.last?.hasPrefix("Delete the conversation with") == true, "no delete confirmation: \(s.recorder.confirmations)")
        await lab.pump(0.5)
        lab.expect(s.row(id) != nil, "cancelled delete still deleted")
        s.recorder.confirmAnswer = true
        if let c = s.row(id)?.conversation { s.app.delete(c) }
        await AppLabSession.until(lab, 20, "the refused delete to be undone") {
            s.row(id) != nil && s.recorder.errors.contains { $0.hasPrefix("Couldn't delete the conversation:") }
        }
        s.recorder.confirmAnswer = false

        lab.step("react-undone")
        s.recorder.reset()
        s.click(id)
        await s.waitForThread(lab, id)
        let store = s.app.store
        let message = await Task.detached { () -> Message? in
            try? store?.writer.read { db in try LocalStore.fetchThread(db, conversationId: id, limit: 5).messages.last { !$0.fromMe } }
        }.value
        if let m = message {
            s.app.react(to: m, emoji: "👍")
            await AppLabSession.until(lab, 20, "the refused reaction's error") { s.recorder.errors.contains { $0.hasPrefix("Couldn't react:") } }
            let after = await Task.detached { () -> Message? in
                try? store?.writer.read { db in try LocalStore.fetchThread(db, conversationId: id, limit: 5).messages.first { $0.id == m.id } }
            }.value
            lab.expect(after?.reactions == m.reactions, "the refused reaction wasn't undone")
        } else {
            lab.expect(false, "no incoming message to react to")
        }

        // Drafts persist per conversation through the app's store.
        lab.step("draft")
        s.click("c1")
        await s.waitForThread(lab, "c1")
        if let tv = s.pane?.composer?.textView {
            s.window.makeFirstResponder(tv)
            tv.insertText("lab draft", replacementRange: tv.selectedRange())
        } else {
            lab.expect(false, "c1 has no composer")
        }
        await lab.pump(0.1)
        s.click(id)
        await s.waitForThread(lab, id)
        lab.expect(s.app.drafts.draft(for: "c1") == "lab draft", "the draft wasn't kept: \(s.app.drafts.draft(for: "c1") ?? "nil")")
        lab.expect(s.pane?.composer?.text.isEmpty == true, "another conversation's composer shows the draft")
        s.click("c1")
        await s.waitForThread(lab, "c1")
        lab.expect(s.pane?.composer?.text == "lab draft", "the draft didn't come back: \(s.pane?.composer?.text ?? "nil")")
        if let tv = s.pane?.composer?.textView {
            tv.selectAll(nil)
            tv.insertText("", replacementRange: tv.selectedRange())
        }
        await lab.pump(0.1)
        lab.expect((s.app.drafts.draft(for: "c1") ?? "").isEmpty, "a cleared draft stayed")

        // HangWatchdog's note becomes a sidebar banner with Show File.
        lab.step("hang-banner")
        s.app.noteHang(seconds: 3.2, file: "hang-lab.txt")
        await AppLabSession.until(lab, 2, "the hang banner") {
            s.sidebar?.debugState.bannerTitles.contains("Relay froze for 3 seconds") == true
        }
        await lab.waitForIdle(timeout: 8, "after the actions")
    }

    static func neighbour(of id: String, in list: [Conversation]) -> String? {
        guard let i = list.firstIndex(where: { $0.id == id }) else { return nil }
        if i + 1 < list.count { return list[i + 1].id }
        return i > 0 ? list[i - 1].id : nil
    }
}

/// Every menu built and validated for several selections (never shown),
/// plus key equivalents sent through the menu bar.
struct AppMenus: LabScenario {
    let name = "app-menus"
    var timeout: Double { 300 }

    func run(_ lab: LabContext) async throws {
        let s = try await AppLabSession.open(lab)
        defer { s.close() }
        await s.waitForSync(lab)
        func item(_ title: String) -> (enabled: Bool, key: String, mods: NSEvent.ModifierFlags, state: NSControl.StateValue)? {
            s.menu.snapshot().first { $0.title == title }.map { ($0.enabled, $0.key, $0.mods, $0.state) }
        }
        func titles() -> [String] { s.menu.snapshot().filter { $0.menu == "Conversation" }.map(\.title) }

        lab.step("structure")
        let tops = s.menu.menu.items.compactMap { $0.submenu?.title }
        lab.expect(tops == ["Relay Dev", "File", "Edit", "Conversation", "Window", "Help"] || tops == ["Relay", "File", "Edit", "Conversation", "Window", "Help"],
                   "menu bar: \(tops)")
        let expectKeys: [(String, String, NSEvent.ModifierFlags)] = [
            ("New Message", "n", .command), ("Close", "w", .command), ("Search Messages", "f", .command),
            ("Settings…", ",", .command), ("Mark as Unread", "u", [.command, .shift]), ("Archive", "a", [.command, .control]),
            ("React to Last Message", "t", .command), ("Show Details", "i", .command), ("Next Conversation", "\t", .control),
            ("Previous Conversation", "\u{19}", [.control, .shift]), ("Show Unread Only", "u", [.command, .option]),
            ("Show Archive", "0", [.command, .shift]),
        ]
        for (t, k, m) in expectKeys {
            guard let i = item(t) else { lab.expect(false, "missing menu item \(t)"); continue }
            lab.expect(i.key == k && i.mods == m, "\(t): key \(i.key.debugDescription) \(i.mods.rawValue)")
        }
        // Default titles (they change with the selection; the last scenario's may have been restored).
        s.app.setSelection(nil, updateSidebar: true)
        lab.expect(titles() == ["Mark as Unread", "Pin", "Hide Alerts", "Archive", "Delete Conversation…", "Block…", "Add to Contacts…",
                                "React to Last Message", "Show Details", "Next Conversation", "Previous Conversation",
                                "Show Unread Only", "Show Archive", "Pair Phone…", "Resync with Hub"],
                   "Conversation menu: \(titles())")

        lab.step("no-selection")
        s.app.setSelection(nil, updateSidebar: true)
        for t in ["Mark as Unread", "Pin", "Hide Alerts", "Archive", "Delete Conversation…", "Block…", "Add to Contacts…", "React to Last Message", "Show Details"] {
            lab.expect(item(t)?.enabled == false, "\(t) enabled with nothing selected")
        }
        for t in ["Next Conversation", "Previous Conversation", "Show Unread Only", "Show Archive", "Pair Phone…", "Resync with Hub", "New Message"] {
            lab.expect(item(t)?.enabled == true, "\(t) disabled")
        }

        lab.step("pinned-1to1")
        s.click("c1")
        await s.waitForThread(lab, "c1")
        let c1 = s.row("c1")?.conversation
        lab.expect(item(c1?.pinned == true ? "Unpin" : "Pin")?.enabled == true, "pin title for c1: \(titles())")
        lab.expect(item(c1?.unread == true ? "Mark as Read" : "Mark as Unread")?.enabled == true, "unread title for c1")
        lab.expect(item("Block…")?.enabled == true, "Block… disabled for a 1:1")
        lab.expect(item("Add to Contacts…")?.enabled == false, "Add to Contacts… enabled for a named person")

        lab.step("group-unread")
        s.click("c3")
        await s.waitForThread(lab, "c3")
        let c3 = s.row("c3")?.conversation
        lab.expect(item(c3?.unread == true ? "Mark as Read" : "Mark as Unread") != nil, "unread title for c3: \(titles())")
        lab.expect(item("Block…")?.enabled == false, "Block… enabled for a group")

        lab.step("unknown-number")
        s.click("c4")
        await s.waitForThread(lab, "c4")
        lab.expect(item("Add to Contacts…")?.enabled == true, "Add to Contacts… disabled for an unknown number")
        if let c4 = s.row("c4")?.conversation {
            let ctx = ConversationMenu.items(for: c4, actions: s.app.actions).map(\.title).filter { !$0.isEmpty }
            lab.expect(ctx.contains("Add to Contacts…") && ctx.contains { $0.hasPrefix("Copy ") }, "sidebar context menu for c4: \(ctx)")
        }
        if let c1 = s.row("c1")?.conversation {
            let ctx = ConversationMenu.items(for: c1, actions: s.app.actions).map(\.title)
            lab.expect(!ctx.contains("Add to Contacts…"), "sidebar context menu offers Add to Contacts… for a named person")
        }

        lab.step("archive-mode")
        s.app.setShowingArchive(true)
        lab.expect(item("Show Inbox") != nil, "archive toggle title: \(titles())")
        s.click("c5")
        await s.waitForThread(lab, "c5")
        lab.expect(item("Move to Inbox")?.enabled == true, "archived conversation's title: \(titles())")
        s.app.setShowingArchive(false)
        lab.expect(item("Show Archive") != nil, "inbox toggle title")

        lab.step("composing")
        s.app.startNewMessage()
        lab.expect(item("Pin")?.enabled == false && item("Mark as Unread")?.enabled == false, "conversation items enabled while composing")
        s.app.cancelNewMessage()

        lab.step("key-equivalents")
        s.click("c1")
        await s.waitForThread(lab, "c1")
        func key(_ chars: String, _ code: UInt16, _ mods: NSEvent.ModifierFlags) -> Bool {
            guard let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: s.window.windowNumber, context: nil, characters: chars,
                                           charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) else { return false }
            return s.menu.menu.performKeyEquivalent(with: e)
        }
        let order = s.app.visibleConversations.map(\.id)
        let i1 = order.firstIndex(of: "c1") ?? 0
        lab.expect(key("\t", 48, .control), "⌃Tab wasn't handled by the menu")
        await lab.pump(0.2)
        lab.expect(s.app.selectedConversationId == order[safe: (i1 + 1) % max(1, order.count)], "⌃Tab selected \(s.app.selectedConversationId ?? "nothing")")
        lab.expect(key("\u{19}", 48, [.control, .shift]), "⌃⇧Tab wasn't handled by the menu")
        await lab.pump(0.2)
        lab.expect(s.app.selectedConversationId == "c1", "⌃⇧Tab selected \(s.app.selectedConversationId ?? "nothing")")
        lab.expect(key("u", 32, [.command, .option]), "⌥⌘U wasn't handled")
        await lab.pump(0.2)
        lab.expect(s.app.unreadOnly, "⌥⌘U didn't turn on unread-only")
        lab.expect(item("Show Unread Only")?.state == .on, "Show Unread Only isn't checked")
        lab.expect(s.wc?.unreadFilterSymbol == "line.3.horizontal.decrease.circle.fill", "toolbar filter didn't fill")
        _ = key("u", 32, [.command, .option])
        await lab.pump(0.2)
        lab.expect(!s.app.unreadOnly, "⌥⌘U didn't turn unread-only off")
        lab.expect(key("0", 29, [.command, .shift]), "⇧⌘0 wasn't handled")
        await lab.pump(0.2)
        lab.expect(s.app.showingArchive, "⇧⌘0 didn't show the archive")
        _ = key("0", 29, [.command, .shift])
        await lab.pump(0.2)
        lab.expect(!s.app.showingArchive, "⇧⌘0 didn't go back to the inbox")
        lab.expect(key(",", 43, .command), "⌘, wasn't handled")
        await lab.pump(0.1)
        lab.expect(s.recorder.sheets.contains("Settings"), "⌘, didn't open Settings: \(s.recorder.sheets)")
        lab.expect(key("n", 45, .command), "⌘N wasn't handled")
        lab.expect(s.content?.mode == .newMessage, "⌘N didn't open New Message")
        s.app.cancelNewMessage()
        await lab.waitForIdle(timeout: 8, "after the menus")
    }
}

/// Banners are recorded (dev build): 1:1 "Sender: text" titles, group
/// "Group" / "Sender: text", nothing for muted or open-and-active
/// conversations, reactions only after the launch catch-up.
struct AppNotifications: LabScenario {
    let name = "app-notifications"
    var timeout: Double { 300 }

    func run(_ lab: LabContext) async throws {
        let s = try await AppLabSession.open(lab)
        defer { s.close() }
        await s.waitForSync(lab)
        lab.expect(s.app.notifier.recordOnly, "the dev build's notifier isn't record-only")
        let now = Int64(Date().timeIntervalSince1970 * 1_000_000)
        func msg(_ id: String, _ cid: String, sender: String, name: String, text: String) -> Message {
            Message(id: id, seq: 1, conversationId: cid, senderId: sender, senderName: name, fromMe: false, ts: now,
                    status: "received", protocol: "rcs", text: text)
        }
        guard let mutedId = s.app.inboxFeed.current.inbox.first(where: { $0.conversation.muted })?.id
                ?? s.app.inboxFeed.current.inbox.last?.id else { return lab.expect(false, "no conversations") }
        if let c = s.row(mutedId)?.conversation, !c.muted {
            s.app.toggleMute(c)
            await AppLabSession.until(lab, 3, "mute") { s.row(mutedId)?.conversation.muted == true }
        }

        lab.step("messages")
        s.click("c1")
        await s.waitForThread(lab, "c1")
        s.active.value = true
        s.app.handleInserted([
            msg("lab-n1", "c2", sender: "12", name: "Blake Sample", text: "running late"),
            msg("lab-n2", "c3", sender: "13", name: "Casey Demo", text: "bring chips"),
            msg("lab-n3", mutedId, sender: "x", name: "Muted Person", text: "should not show"),
            msg("lab-n4", "c1", sender: "11", name: "Avery Test", text: "open and active: no banner"),
            msg("lab-n5", "c3", sender: "13", name: "", text: "name from the participant"),
            Message(id: "lab-old", seq: 1, conversationId: "c2", senderId: "12", senderName: "Blake Sample", fromMe: false,
                    ts: now - 10 * 60 * 1_000_000, status: "received", protocol: "rcs", text: "too old"),
        ])
        await AppLabSession.until(lab, 5, "three banners") { s.recorder.notifications.count >= 3 }
        await lab.pump(0.3)
        let n = s.recorder.notifications
        lab.note("banners: \(n)")
        lab.expect(n.contains("Blake Sample: running late"), "1:1 banner: \(n)")
        lab.expect(n.contains("Friday BBQ: Casey Demo: bring chips"), "group banner (\"Group: Sender: text\"): \(n)")
        lab.expect(n.contains("Friday BBQ: Casey Demo: name from the participant"), "group banner with the participant's name: \(n)")
        lab.expect(!n.contains { $0.contains("should not show") }, "a muted conversation posted a banner")
        lab.expect(!n.contains { $0.contains("open and active") }, "the open conversation posted a banner while active")
        lab.expect(!n.contains { $0.contains("too old") }, "a message older than 5 minutes posted a banner")

        lab.step("inactive")
        s.recorder.reset()
        s.active.value = false
        s.app.handleInserted([msg("lab-n6", "c1", sender: "11", name: "Avery Test", text: "app in the background")])
        await AppLabSession.until(lab, 5, "the background banner") { s.recorder.notifications.contains("Avery Test: app in the background") }

        lab.step("reactions")
        s.recorder.reset()
        guard let c2 = s.row("c2")?.conversation else { return lab.expect(false, "no c2") }
        let mine = Message(id: "lab-r1", seq: 1, conversationId: "c2", senderId: "1", fromMe: true, ts: now,
                           status: "delivered", protocol: "sms", text: "see you at 8")
        let event = LocalStore.ReactionEvent(message: mine, emoji: "❤️", participantId: c2.otherParticipants.first?.id ?? "12")
        s.app.handleReactions([event])
        await lab.pump(0.2)
        lab.expect(s.recorder.notifications.isEmpty, "a reaction posted during the launch catch-up")
        s.app.launchedAt = Date().addingTimeInterval(-60)
        s.app.handleReactions([event])
        await lab.pump(0.2)
        lab.expect(s.recorder.notifications == ["Blake Sample: Blake Sample reacted ❤️ to “see you at 8”"],
                   "reaction banner: \(s.recorder.notifications)")
        if let c = s.row(mutedId)?.conversation, c.muted { s.app.toggleMute(c) }
        await lab.waitForIdle(timeout: 8, "after the notifications")
    }
}

/// Google Contacts (fake service, connected): "Add to Contacts…" from an
/// unnamed 1:1, save, and the name shows in the sidebar row and the title.
struct AppContacts: LabScenario {
    let name = "app-contacts"
    var timeout: Double { 300 }

    func run(_ lab: LabContext) async throws {
        let contacts = AppLabSession.fakeContacts(name: "contacts", signedIn: true) { fake in
            fake.addContact(given: "Morgan", family: "Fixture", number: "+15550177777")
        }
        let s = try await AppLabSession.open(lab, contacts: contacts)
        defer { s.close() }
        await s.waitForSync(lab)
        await AppLabSession.until(lab, 10, "the fake Google account to sync") { contacts.current.isConnected && contacts.current.count >= 1 }

        lab.step("people")
        await AppLabSession.until(lab, 10, "Google contacts in New Message people") {
            s.app.people.current.people.contains { $0.name == "Morgan Fixture" }
        }
        let found = await s.app.people.search("Morgan", excluding: [])
        lab.expect(found.contains { $0.name == "Morgan Fixture" }, "a Google contact isn't in New Message suggestions: \(found.map(\.name))")

        lab.step("unnamed")
        s.click("c4")
        await s.waitForThread(lab, "c4")
        guard let c4 = s.row("c4")?.conversation else { return lab.expect(false, "no c4") }
        lab.expect(ConversationMenu.canAddContact(c4), "c4 doesn't offer Add to Contacts…")
        let info = s.app.presenter.makeConversationInfo(c4)
        let infoWindow = lab.makeWindow(size: NSSize(width: 340, height: 300), title: "info")
        infoWindow.contentView?.addSubview(info.view)
        infoWindow.showOffscreen()
        await lab.pump(0.2)
        lab.expect(info.visibleAddContactButtons.count == 1, "details popover: \(info.visibleAddContactButtons.count) Add to Contacts buttons for c4")
        infoWindow.orderOut(nil)

        lab.step("sheet")
        guard let menuItem = s.menu.conversationMenu.items.first(where: { $0.title == "Add to Contacts…" }), let action = menuItem.action else {
            return lab.expect(false, "no Add to Contacts… menu item")
        }
        lab.expect(s.menu.refresh(menuItem), "Add to Contacts… is disabled for c4")
        NSApp.sendAction(action, to: menuItem.target, from: menuItem)
        guard let sheet = s.app.labSheet as? ContactsAddContactViewController else {
            return lab.expect(false, "Add to Contacts… presented \(s.recorder.sheets)")
        }
        let w = lab.makeWindow(size: NSSize(width: 460, height: 360), title: "Add to Contacts")
        await lab.pump(0.05)
        sheet.view.autoresizingMask = []
        w.contentView?.addSubview(sheet.view)
        w.showOffscreen()
        await lab.pump(0.2)
        let size = sheet.preferredContentSize
        let titlebar = w.frame.height - w.contentLayoutRect.height
        if size.width > 0 && size.height > 0 {
            w.resize(to: NSSize(width: size.width, height: size.height + titlebar))
            sheet.view.frame = NSRect(origin: .zero, size: size)
        }
        await AppLabSession.until(lab, 5, "the new-contact form") { sheet.mode == .newContact }
        guard let first = AppLabSession.find(NSTextField.self, in: sheet.view, where: { $0.placeholderString == "First name" && $0.isEditable }),
              let last = AppLabSession.find(NSTextField.self, in: sheet.view, where: { $0.placeholderString == "Last name" && $0.isEditable }) else {
            return lab.expect(false, "the sheet has no name fields")
        }
        await AppLabSession.type("Jordan", into: first, lab, perChar: 0.02)
        await AppLabSession.type("Lab", into: last, lab, perChar: 0.02)
        await lab.pump(0.2)
        await lab.snapshotAppearances(w, "add-contact-sheet", settle: 0.25)
        guard let save = AppLabSession.find(NSButton.self, in: sheet.view, where: { $0.title == "Save" }) else {
            return lab.expect(false, "no Save button")
        }
        save.performClick(nil)

        lab.step("name-shows")
        await AppLabSession.until(lab, 10, "the saved name in the sidebar row") { s.row("c4")?.title == "Jordan Lab" }
        await AppLabSession.until(lab, 10, "the saved name in the title") { s.window.title == "Jordan Lab" }
        lab.expect(s.row("c4").map { !ConversationMenu.canAddContact($0.conversation) } == true, "c4 still offers Add to Contacts…")
        w.orderOut(nil)
        await s.waitForSidebar(lab)
        await lab.waitForIdle(timeout: 8, "after saving the contact")
        await lab.snapshotAppearances(s.window, "contact-saved", settle: 0.3)
    }
}

/// No hub configured: the placeholder says so with Open Settings, and the
/// sidebar banner shows the configuration error.
struct AppNoConfig: LabScenario {
    let name = "app-no-config"

    func run(_ lab: LabContext) async throws {
        AppLabSession.removeStore("noconfig")
        AppLabSession.resetDefaults()
        let s = try await AppLabSession.open(lab, store: "noconfig", loadConfig: { .failure(.missing) })
        defer {
            s.close()
            AppLabSession.removeStore("noconfig")
        }
        lab.expect(s.app.engine == nil, "an engine started without a config")
        lab.expect(s.content?.placeholder?.text == ConfigError.missing.message, "placeholder: \(s.content?.placeholder?.text ?? "")")
        lab.expect(s.content?.placeholder?.buttonTitle == "Open Settings", "placeholder button: \(s.content?.placeholder?.buttonTitle ?? "")")
        await AppLabSession.until(lab, 5, "the configuration banner") { s.sidebar?.debugState.bannerTitles.contains("Hub not configured") == true }
        lab.expect(s.sidebar?.debugState.footerLink == "Not set up", "footer link: \(s.sidebar?.debugState.footerLink ?? "")")
        if let button = AppLabSession.find(NSButton.self, in: s.window.contentView ?? NSView(), where: { $0.title == "Open Settings" && !($0.superview is NSTableCellView) }) {
            button.performClick(nil)
        }
        lab.expect(s.recorder.sheets.contains("Settings"), "Open Settings didn't open Settings: \(s.recorder.sheets)")
        await lab.waitForIdle(timeout: 5, "no config")
        await lab.snapshotAppearances(s.window, "no-config", settle: 0.3)
    }
}

/// Settings (in a build without a Google OAuth client, Contacts says so) and
/// the Pairing sheet, hosted in offscreen windows for screenshots.
struct AppSettings: LabScenario {
    let name = "app-settings"
    var timeout: Double { 300 }

    func run(_ lab: LabContext) async throws {
        let contacts = AppLabSession.fakeContacts(name: "settings", signedIn: false, configured: false)
        let s = try await AppLabSession.open(lab, contacts: contacts)
        defer { s.close() }
        await s.waitForSync(lab)
        lab.expect(contacts.current.state == .notConfigured(GoogleOAuthConfig.notConfiguredMessage),
                   "Contacts state without an OAuth client: \(contacts.current.state)")

        lab.step("settings")
        let model = SettingsModel(app: s.app)
        let w = await Self.host(NSHostingController(rootView: SettingsView(model: model)), lab, title: "Settings")
        await AppLabSession.until(lab, 5, "Settings to read the local seq") { model.localSeq != nil }
        await lab.waitForIdle(timeout: 5, "settings")
        await lab.snapshotAppearances(w, "settings", settle: 0.3)
        w.orderOut(nil)

        lab.step("pairing")
        let p = await Self.host(PairingSheet.controller(model: s.app.pairing), lab, title: "Pair Phone")
        await lab.waitForIdle(timeout: 5, "pairing")
        await lab.snapshotAppearances(p, "pairing", settle: 0.3)
        p.orderOut(nil)
    }

    /// A SwiftUI controller's view at its fitting size in an offscreen window
    /// (as a plain subview: offscreen windows keep their own frame).
    static func host(_ vc: NSViewController, _ lab: LabContext, title: String) async -> OffscreenWindow {
        let w = lab.makeWindow(size: NSSize(width: 480, height: 400), title: title)
        let view = vc.view
        view.autoresizingMask = []
        w.contentView?.addSubview(view)
        w.showOffscreen()
        await lab.pump(0.2)
        let fit = view.fittingSize
        let size = NSSize(width: max(fit.width, 300), height: max(fit.height, 200))
        w.resize(to: NSSize(width: size.width, height: size.height + w.frame.height - w.contentLayoutRect.height))
        view.frame = NSRect(origin: .zero, size: size)
        await lab.pump(0.2)
        return w
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
