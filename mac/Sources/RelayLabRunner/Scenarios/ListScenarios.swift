import AppKit
import RelayCore
import RelayLab
import RelayUI

/// Add scenarios to `all`.
@MainActor
enum ListScenarios {
    static var all: [any LabScenario] {
        [ListLoadScenario(), ListChurnScenario(), ListResizeScenario(), ListScrollScenario(),
         ListSelectSweepScenario(), ListSearchScenario(), ListModesScenario(), ListMenusScenario()]
    }
}

/// Helpers shared by the List scenarios.
@MainActor
enum ListLab {
    static func expectedRows(_ s: InboxSnapshot) -> Int {
        let pinned = s.inbox.filter(\.conversation.pinned).count
        return s.inbox.count - pinned + (pinned > 0 ? 1 : 0)
    }

    /// Calls viewWillStartLiveResize / viewDidEndLiveResize down the tree, as AppKit does during a drag.
    static func liveResize(_ view: NSView, start: Bool) {
        if start { view.viewWillStartLiveResize() } else { view.viewDidEndLiveResize() }
        for s in view.subviews { liveResize(s, start: start) }
    }

    static func visibleRows(_ table: NSTableView) -> Range<Int> {
        let r = table.rows(in: table.visibleRect)
        return r.location..<(r.location + r.length)
    }
}

// MARK: - list-load

/// 1,600 conversations in, first render, light and dark snapshots.
struct ListLoadScenario: LabScenario {
    let name = "list-load"

    func run(_ lab: LabContext) async throws {
        lab.step("setup")
        let h = try await ListFakes.Harness.make(lab, scenario: name)
        lab.step("first-render")
        await h.settle(lab, "first snapshot")
        let snap = h.inbox.current
        let st = h.sidebar.debugState
        lab.expect(st.visibleConversations == snap.inbox.count, "visible \(st.visibleConversations) ≠ inbox \(snap.inbox.count)")
        lab.expect(st.pinnedTiles == 4, "pinned tiles \(st.pinnedTiles), want 4")
        lab.expect(st.tableRows == ListLab.expectedRows(snap), "table rows \(st.tableRows), want \(ListLab.expectedRows(snap))")
        lab.expect(st.offMainPlans >= 1, "the 1,600-row plan wasn't built off main")
        lab.expect(st.emptyText == nil, "empty text shown with conversations: \(st.emptyText ?? "")")
        lab.expect(st.footerArchiveTitle == "Archived (\(snap.archive.count))", "footer says \(st.footerArchiveTitle)")
        lab.expect(st.footerLink == "Connected", "link dot says \(st.footerLink)")
        lab.note("inbox \(snap.inbox.count), archive \(snap.archive.count), rows \(st.tableRows)")

        lab.step("draft-and-selection")
        h.drafts.setDraft("Pick up the dry cleaning on the way home", for: "c5")
        h.drafts.setDraft("This draft belongs to the selected row", for: "c6")
        h.sidebar.setSelection("c6")
        await lab.pump(0.4)   // avatars render off main with a delay
        lab.expect(h.sidebar.debugState.selectedRowId == "c6", "selection didn't land on c6")
        lab.expect(h.media.renders > 0, "no avatars rendered")
        await h.snapshots(lab, "top")

        lab.step("emphasized")
        // The lab app is never active, so selection draws unemphasized; force
        // the key-window look to check white text on the accent highlight.
        if let table = h.table(), table.selectedRow >= 0 {
            table.rowView(atRow: table.selectedRow, makeIfNecessary: false)?.isEmphasized = true
            await lab.pump(0.1)
            await h.shot(lab, "emphasized-light")
            h.setAppearance(true)
            await lab.pump(0.15)
            table.rowView(atRow: table.selectedRow, makeIfNecessary: false)?.isEmphasized = true
            await lab.pump(0.1)
            await h.shot(lab, "emphasized-dark")
            h.setAppearance(false)
            await lab.pump(0.1)
        }

        lab.step("pinned-selected")
        h.sidebar.setSelection("c1")
        await lab.pump(0.1)
        let ps = h.sidebar.debugState
        lab.expect(ps.selectedRow == -1 && ps.selectedId == "c1", "pinned selection should leave the table unselected")
        await h.shot(lab, "pinned-selected-light")
        await lab.waitForIdle(timeout: 5, "after load")
    }
}

// MARK: - list-churn

/// Snapshots every 50 ms for 10 s: content changes, chats jumping to the
/// top, occasional big reorders, inserts and deletes.
struct ListChurnScenario: LabScenario {
    let name = "list-churn"
    var timeout: Double { 60 }

    /// Next rows: `tick`-seeded random edits (off main).
    nonisolated static func mutate(_ rows: [ConversationRow], tick: Int, protected: String) -> [ConversationRow] {
        var rng = SplitMix64(seed: UInt64(tick) &* 7919)
        var out = rows
        let nowUs = Int64(Date().timeIntervalSince1970 * 1_000_000)
        func randomIndex() -> Int { Int.random(in: 0..<out.count, using: &rng) }
        // Content-only edits.
        for _ in 0..<3 {
            let i = randomIndex()
            var c = out[i].conversation
            switch Int.random(in: 0..<3, using: &rng) {
            case 0: c.unread.toggle()
            case 1: c.snippet = Synthetic.sentence(&rng)
            default: c.muted.toggle()
            }
            out[i] = ListFakes.row(c, label: out[i].timeLabel)
        }
        func moveToTop(_ i: Int) {
            var c = out[i].conversation
            guard !c.pinned else { return }
            c.lastTs = nowUs
            c.snippet = Synthetic.sentence(&rng)
            out.remove(at: i)
            out.insert(ListFakes.row(c, label: "Now"), at: 0)
        }
        if tick % 2 == 0 { moveToTop(randomIndex()) }                       // a chat jumps to the top
        if tick % 25 == 0 { for _ in 0..<40 { moveToTop(randomIndex()) } }  // big reorder → reload
        if tick % 40 == 7 {                                                 // new chat + a deleted one
            let n = 100_000 + tick
            let c = Conversation(id: "new\(n)", seq: Int64(n), name: "New chat \(tick)", isGroup: true, protocol: "rcs",
                                 unread: true, lastTs: nowUs, snippet: "hello", participants: [Synthetic.me])
            out.insert(ListFakes.row(c, label: "Now"), at: 0)
            let victim = randomIndex()
            if out[victim].id != protected && !out[victim].conversation.pinned { out.remove(at: victim) }
        }
        return out
    }

    func run(_ lab: LabContext) async throws {
        lab.step("setup")
        let h = try await ListFakes.Harness.make(lab, scenario: name)
        await h.settle(lab, "first snapshot")
        guard let table = h.table() else { throw LabFailure("no conversation table") }
        h.sidebar.setSelection("c20")
        table.scrollRowToVisible(700)
        await lab.pump(0.2)
        let selectsBefore = h.actions.count("select")
        let before = h.sidebar.debugState

        lab.step("churn")
        let start = ProcessInfo.processInfo.systemUptime
        var tick = 0
        var checks = 0
        while ProcessInfo.processInfo.systemUptime - start < 10 {
            tick += 1
            let rows = h.rows
            let t = tick
            let next = await Task.detached(priority: .userInitiated) { ListChurnScenario.mutate(rows, tick: t, protected: "c20") }.value
            await h.push(rows: next)
            await lab.pump(0.05)
            if tick % 20 == 0, h.sidebar.isSettled {
                checks += 1
                let st = h.sidebar.debugState
                let want = ListLab.expectedRows(h.inbox.current)
                lab.expect(st.tableRows == want, "tick \(tick): table rows \(st.tableRows), want \(want)")
                lab.expect(st.selectedId == "c20" && st.selectedRowId == "c20",
                           "tick \(tick): selection lost (\(st.selectedRowId ?? "none"))")
                lab.expect(table.numberOfRows == st.tableRows, "tick \(tick): table and model disagree")
            }
        }
        lab.step("settle")
        await h.settle(lab, timeout: 3, "after churn")
        let st = h.sidebar.debugState
        let want = ListLab.expectedRows(h.inbox.current)
        lab.expect(st.tableRows == want, "after churn: table rows \(st.tableRows), want \(want)")
        lab.expect(st.selectedRowId == "c20", "after churn: selection lost (\(st.selectedRowId ?? "none"))")
        lab.expect(h.actions.count("select") == selectsBefore, "snapshots caused select() calls")
        lab.expect(st.contentOnlyUpdates > before.contentOnlyUpdates, "no in-place (content-only) updates")
        lab.expect(st.incrementalUpdates > before.incrementalUpdates, "no incremental table updates")
        lab.expect(st.reloads > before.reloads, "big reorders never reloaded")
        lab.expect(checks >= 3, "only \(checks) mid-churn checks ran (sidebar never settled between snapshots?)")
        lab.note("ticks \(tick), checks \(checks), content-only \(st.contentOnlyUpdates - before.contentOnlyUpdates), incremental \(st.incrementalUpdates - before.incrementalUpdates), reloads \(st.reloads - before.reloads), off-main plans \(st.offMainPlans - before.offMainPlans), cells reconfigured \(st.reconfiguredCells - before.reconfiguredCells)")
        await h.shot(lab, "after-light")
        await lab.waitForIdle(timeout: 5, "after churn")
    }
}

// MARK: - list-resize

/// 40 window frame steps and sidebar width changes, inside simulated live resizes.
struct ListResizeScenario: LabScenario {
    let name = "list-resize"

    func run(_ lab: LabContext) async throws {
        lab.step("setup")
        let h = try await ListFakes.Harness.make(lab, scenario: name)
        await h.settle(lab, "first snapshot")
        h.sidebar.setAppBannerItems([ListBannerItem(
            id: "hang", kind: .warning, title: "Relay froze for 6 seconds",
            detail: "What it was doing is saved in ~/Library/Logs/Relay Dev/hang-123.txt. Please send that file.",
            actionTitle: "Show File", action: {})])
        h.sidebar.setSelection("c30")
        await lab.pump(0.2)
        guard let table = h.table(), let content = h.window.contentView else { throw LabFailure("no table") }
        // Inset table styles pad the column inside the row; the padding must stay constant.
        let inset = table.bounds.width - (table.tableColumns.first?.width ?? 0)

        lab.step("steps")
        for i in 0..<40 {
            if i % 10 == 0 { ListLab.liveResize(content, start: true) }
            let w = 780 + CGFloat((i * 53) % 560)
            let ht = 500 + CGFloat((i * 37) % 420)
            h.window.setFrame(NSRect(origin: OffscreenWindow.origin, size: NSSize(width: w, height: ht)), display: true)
            h.split.splitView.setPosition(270 + CGFloat((i * 29) % 171), ofDividerAt: 0)
            h.window.displayIfNeeded()
            await lab.pump(0.016)
            if i % 10 == 9 {
                ListLab.liveResize(content, start: false)
                await lab.pump(0.05)
            }
        }
        lab.step("checks")
        await lab.pump(0.2)
        let col = table.tableColumns.first?.width ?? 0
        lab.expect(abs(table.bounds.width - col - inset) < 2, "column \(col) doesn't track table width \(table.bounds.width) (inset \(inset))")
        if let cell = table.view(atColumn: 0, row: table.rows(in: table.visibleRect).location + 2, makeIfNecessary: false) {
            lab.expect(abs(cell.frame.width - col) < 2, "cell width \(cell.frame.width) ≠ column \(col)")
        }
        lab.expect(h.sidebar.debugState.selectedRowId == "c30", "selection lost during resize")
        h.split.splitView.setPosition(270, ofDividerAt: 0)
        await lab.pump(0.2)
        await h.shot(lab, "narrow-light")
        h.split.splitView.setPosition(440, ofDividerAt: 0)
        await lab.pump(0.2)
        await h.snapshots(lab, "wide")
        await lab.waitForIdle(timeout: 5, "after resize")
    }
}

// MARK: - list-scroll

/// Programmatic scroll to the end of 1,600 rows and back, in steps.
struct ListScrollScenario: LabScenario {
    let name = "list-scroll"

    func run(_ lab: LabContext) async throws {
        lab.step("setup")
        let h = try await ListFakes.Harness.make(lab, scenario: name)
        await h.settle(lab, "first snapshot")
        guard let table = h.table(), let scroll = table.enclosingScrollView else { throw LabFailure("no table") }
        let clip = scroll.contentView
        let maxY = max(0, table.frame.height - clip.bounds.height + scroll.contentInsets.bottom)
        // Each step jumps ~15 rows: every visible cell is reconfigured (a fast fling).
        var stepMs: [Double] = []
        func step(to y: CGFloat) {
            let t0 = ProcessInfo.processInfo.systemUptime
            let target = clip.constrainBoundsRect(NSRect(origin: NSPoint(x: 0, y: y), size: clip.bounds.size))
            clip.scroll(to: target.origin)
            scroll.reflectScrolledClipView(clip)
            h.window.layoutIfNeeded()
            h.window.displayIfNeeded()
            stepMs.append((ProcessInfo.processInfo.systemUptime - t0) * 1000)
        }
        lab.step("down")
        let steps = 80
        for i in 1...steps {
            step(to: maxY * CGFloat(i) / CGFloat(steps))
            await lab.pump(0.016)
        }
        await lab.pump(0.3)
        let atEnd = ListLab.visibleRows(table)
        lab.expect(atEnd.upperBound == table.numberOfRows,
                   "didn't reach the last row (visible \(atEnd), rows \(table.numberOfRows), clip \(clip.bounds), table \(table.frame))")
        await h.shot(lab, "end-light")
        lab.step("up")
        for i in stride(from: steps - 1, through: 0, by: -1) {
            step(to: maxY * CGFloat(i) / CGFloat(steps))
            await lab.pump(0.016)
        }
        await lab.pump(0.2)
        let sorted = stepMs.sorted()
        let p95 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        lab.note(String(format: "scroll step (scroll + layout + display): mean %.1f ms, p95 %.1f ms, max %.1f ms",
                        stepMs.reduce(0, +) / Double(max(1, stepMs.count)), p95, sorted.last ?? 0))
        lab.expect((sorted.last ?? 0) < 33, String(format: "a scroll step took %.1f ms", sorted.last ?? 0))
        lab.expect(ListLab.visibleRows(table).lowerBound == 0, "didn't get back to the top")
        await lab.waitForIdle(timeout: 5, "after scroll")
    }
}

// MARK: - list-select-sweep

/// 200 down-arrow presses sent straight to the table, then Delete, up, ⌃Tab.
struct ListSelectSweepScenario: LabScenario {
    let name = "list-select-sweep"

    func run(_ lab: LabContext) async throws {
        lab.step("setup")
        let h = try await ListFakes.Harness.make(lab, scenario: name)
        await h.settle(lab, "first snapshot")
        guard let table = h.table() else { throw LabFailure("no table") }
        h.window.makeFirstResponder(table)
        h.actions.clear()
        let unpinned = h.inbox.current.inbox.filter { !$0.conversation.pinned }

        lab.step("down-200")
        let (code, chars) = ListFakes.Harness.downArrow
        for i in 0..<200 {
            guard let ev = ListFakes.Harness.key(code, chars, window: h.window) else { throw LabFailure("couldn't make a key event") }
            table.keyDown(with: ev)
            await lab.pump(0.008)
            if i % 50 == 49 {
                let sel = table.selectedRow
                lab.expect(ListLab.visibleRows(table).contains(sel), "row \(sel) not scrolled into view after \(i + 1) presses")
            }
        }
        await lab.pump(0.2)
        let selects = h.actions.selected.compactMap { $0 }
        lab.expect(selects.count == 200, "\(selects.count) select() calls for 200 presses")
        lab.expect(Set(selects).count == 200, "repeated selections in the sweep")
        lab.expect(selects.last == unpinned[199].id, "ended on \(selects.last ?? "nil"), want \(unpinned[199].id)")
        lab.expect(h.sidebar.selectedConversationId == unpinned[199].id, "sidebar selection disagrees")
        await h.shot(lab, "after-sweep-light")

        lab.step("delete-key")
        let (dcode, dchars) = ListFakes.Harness.deleteKey
        if let ev = ListFakes.Harness.key(dcode, dchars, window: h.window) { table.keyDown(with: ev) }
        lab.expect(h.actions.log.last == "delete \(unpinned[199].id)", "Delete key → \(h.actions.log.last ?? "nothing")")

        lab.step("up")
        let (ucode, uchars) = ListFakes.Harness.upArrow
        for _ in 0..<5 {
            if let ev = ListFakes.Harness.key(ucode, uchars, window: h.window) { table.keyDown(with: ev) }
            await lab.pump(0.01)
        }
        lab.expect(h.sidebar.selectedConversationId == unpinned[194].id, "up ×5 landed on \(h.sidebar.selectedConversationId ?? "nil")")

        lab.step("ctrl-tab")
        let visible = h.inbox.current.inbox
        guard let last = visible.last?.id, let first = visible.first?.id else { throw LabFailure("empty inbox") }
        h.sidebar.setSelection(last)
        await lab.pump(0.1)
        lab.expect(ListLab.visibleRows(table).contains(table.selectedRow), "setSelection didn't scroll the last row into view")
        h.sidebar.selectAdjacent(1)
        lab.expect(h.sidebar.selectedConversationId == first, "⌃Tab from the last didn't wrap to the first")
        h.sidebar.selectAdjacent(-1)
        lab.expect(h.sidebar.selectedConversationId == last, "⌃⇧Tab from the first didn't wrap to the last")
        lab.expect(h.actions.selected.suffix(2).compactMap { $0 } == [first, last], "selectAdjacent didn't call select()")
        await lab.waitForIdle(timeout: 5, "after sweep")
    }
}

// MARK: - list-search

/// 10 queries typed char by char into the search field's editor.
struct ListSearchScenario: LabScenario {
    let name = "list-search"
    var timeout: Double { 90 }

    func run(_ lab: LabContext) async throws {
        lab.step("setup")
        let h = try await ListFakes.Harness.make(lab, scenario: name)
        await h.settle(lab, "first snapshot")
        guard let field = h.searchField, let list = h.table() else { throw LabFailure("no search field") }
        h.sidebar.focusSearch()
        guard let editor = h.window.firstResponder as? NSTextView else { throw LabFailure("search field didn't take focus") }

        let queries = ["lunch", "see you", "running late", "park", "dinner tonight", "group", "ann", "zzzq", "fail", "photo"]
        for q in queries {
            lab.step("type-\(q)")
            editor.selectAll(nil)
            editor.deleteBackward(nil)
            for ch in q {
                editor.insertText(String(ch), replacementRange: NSRange(location: NSNotFound, length: 0))
                await lab.pump(0.03)
            }
            lab.expect(field.stringValue == q, "field shows “\(field.stringValue)”, typed “\(q)”")
            await h.settle(lab, timeout: 5, "search \(q)")
            let st = h.sidebar.debugState
            lab.expect(st.showingSearch, "\(q): results not shown")
            switch q {
            case "lunch", "park", "photo":
                lab.expect(st.searchTitles.contains("200+ messages"), "\(q): titles \(st.searchTitles)")
                lab.expect(st.searchRows >= 201, "\(q): only \(st.searchRows) rows")
            case "zzzq":
                lab.expect(st.searchTitles == ["Nothing matches “zzzq”"], "\(q): titles \(st.searchTitles)")
            case "fail":
                lab.expect(st.searchError?.hasPrefix("Search failed: ") == true, "\(q): error \(st.searchError ?? "none")")
            case "ann", "group":
                lab.expect(st.searchTitles.first == "Conversations", "\(q): titles \(st.searchTitles)")
            default:
                lab.expect(st.searchError == nil, "\(q): unexpected error \(st.searchError ?? "")")
            }
            if q == "lunch" {
                lab.step("open-hit")
                guard let results = h.table("ListSearchTable") else { throw LabFailure("no results table") }
                let selectable = (0..<results.numberOfRows).filter {
                    results.delegate?.tableView?(results, shouldSelectRow: $0) == true
                }
                guard selectable.count > 3 else { throw LabFailure("no selectable hits") }
                results.selectRowIndexes(IndexSet(integer: selectable[2]), byExtendingSelection: false)
                lab.expect(h.actions.log.last?.hasPrefix("open ") == true, "clicking a hit → \(h.actions.log.last ?? "nothing")")
                await lab.pump(0.3)
                lab.expect(results.selectedRow == selectable[2], "the opened hit lost its highlight")
                await h.snapshots(lab, "lunch")
            }
            if q == "ann" {
                guard let results = h.table("ListSearchTable") else { throw LabFailure("no results table") }
                results.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
                lab.expect(h.actions.log.last?.hasPrefix("select ") == true, "clicking a conversation hit → \(h.actions.log.last ?? "nothing")")
                await lab.pump(0.3)
                await h.shot(lab, "ann-light")
            }
            if q == "fail" { await h.shot(lab, "error-light") }
        }

        lab.step("esc")
        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        await lab.pump(0.1)
        let st = h.sidebar.debugState
        lab.expect(!st.showingSearch, "Esc didn't close the results")
        lab.expect(field.stringValue.isEmpty, "Esc didn't clear the field")
        lab.expect(h.window.firstResponder === list, "Esc didn't hand focus to the list")
        await lab.waitForIdle(timeout: 5, "after search")
    }
}

// MARK: - list-modes

/// Archive, unread-only, the composing row, empty states, banners, footer, pinned grid on/off.
struct ListModesScenario: LabScenario {
    let name = "list-modes"
    var timeout: Double { 90 }

    func run(_ lab: LabContext) async throws {
        lab.step("setup")
        let h = try await ListFakes.Harness.make(lab, scenario: name)
        await h.settle(lab, "first snapshot")
        var modes: [(Bool, Bool)] = []
        h.sidebar.onModeChange = { modes.append(($0, $1)) }
        let snap = h.inbox.current

        lab.step("archive")
        h.sidebar.showingArchive = true
        await h.settle(lab, "archive")
        var st = h.sidebar.debugState
        lab.expect(st.visibleConversations == snap.archive.count && st.tableRows == snap.archive.count,
                   "archive: \(st.tableRows) rows, want \(snap.archive.count)")
        lab.expect(st.pinnedTiles == 0, "archive shows the pinned grid")
        lab.expect(st.footerArchiveTitle == "Inbox", "archive footer says \(st.footerArchiveTitle)")
        lab.expect(modes.last.map { $0.0 && !$0.1 } == true, "onModeChange not called for archive")
        await h.snapshots(lab, "archive")
        h.sidebar.showingArchive = false

        lab.step("unread-only")
        h.sidebar.unreadOnly = true
        await h.settle(lab, "unread")
        st = h.sidebar.debugState
        let unread = snap.inbox.filter(\.conversation.unread).count
        lab.expect(st.tableRows == unread && st.pinnedTiles == 0, "unread-only: \(st.tableRows) rows / \(st.pinnedTiles) tiles, want \(unread) / 0")
        await h.shot(lab, "unread-light")
        h.sidebar.unreadOnly = false
        await h.settle(lab, "inbox")
        lab.expect(h.sidebar.debugState.pinnedTiles == 4, "pinned grid didn't come back")

        lab.step("composing")
        h.sidebar.setComposing(true)
        await h.settle(lab, "composing")
        st = h.sidebar.debugState
        lab.expect(st.tableRows == ListLab.expectedRows(snap) + 1, "composing row missing")
        guard let table = h.table() else { throw LabFailure("no table") }
        await lab.pump(0.1)
        let cancel = (table.view(atColumn: 0, row: 0, makeIfNecessary: false)).flatMap {
            ListFakes.Harness.find(in: $0) { ($0 as? NSButton)?.toolTip == "Cancel (Esc)" } as? NSButton
        }
        lab.expect(cancel != nil, "New Message row has no cancel button")
        cancel?.performClick(nil)
        lab.expect(h.actions.log.last == "cancelNewMessage", "cancel → \(h.actions.log.last ?? "nothing")")
        await h.snapshots(lab, "composing")
        h.sidebar.setComposing(false)
        await h.settle(lab, "not composing")

        lab.step("pinned-grid")
        let unpinned = h.rows.map { r -> ConversationRow in
            var c = r.conversation
            c.pinned = false
            return ListFakes.row(c, label: r.timeLabel)
        }
        await h.push(rows: unpinned)
        await h.settle(lab, "unpinned")
        st = h.sidebar.debugState
        lab.expect(st.pinnedTiles == 0 && st.tableRows == h.inbox.current.inbox.count, "grid shown with nothing pinned")
        let sevenPinned = h.rows.enumerated().map { i, r -> ConversationRow in
            var c = r.conversation
            c.pinned = i < 7 && c.isVisibleInInbox
            return ListFakes.row(c, label: r.timeLabel)
        }
        await h.push(rows: sevenPinned)
        await h.settle(lab, "seven pinned")
        st = h.sidebar.debugState
        lab.expect(st.pinnedTiles == 7, "pinned tiles \(st.pinnedTiles), want 7")
        h.sidebar.setSelection("c2")
        await lab.pump(0.3)
        await h.snapshots(lab, "pinned-7")

        lab.step("empty-states")
        await h.push(rows: [])
        await h.settle(lab, "empty")
        lab.expect(h.sidebar.debugState.emptyText == "No conversations yet", "empty: \(h.sidebar.debugState.emptyText ?? "nil")")
        h.sidebar.unreadOnly = true
        await h.settle(lab, "empty unread")
        lab.expect(h.sidebar.debugState.emptyText == "You're all caught up", "empty unread: \(h.sidebar.debugState.emptyText ?? "nil")")
        h.sidebar.showingArchive = true
        await h.settle(lab, "empty unread archive")
        lab.expect(h.sidebar.debugState.emptyText == "No unread archived conversations", "empty unread archive: \(h.sidebar.debugState.emptyText ?? "nil")")
        h.sidebar.unreadOnly = false
        await h.settle(lab, "empty archive")
        lab.expect(h.sidebar.debugState.emptyText == "No archived conversations", "empty archive: \(h.sidebar.debugState.emptyText ?? "nil")")
        h.sidebar.showingArchive = false
        h.session.push(SessionSnapshot(link: .connecting, hub: nil, syncError: nil, lastSyncedAt: nil,
                                       configError: "No hub URL or token. Open Settings to set up the hub."))
        await h.settle(lab, "config error")
        st = h.sidebar.debugState
        lab.expect(st.emptyText == "Set up the hub in Settings", "config: \(st.emptyText ?? "nil")")
        lab.expect(st.bannerTitles == ["Hub not configured"], "config banner: \(st.bannerTitles)")
        Self.click("Open Settings", in: h)
        lab.expect(h.actions.log.last == "openSettings", "Open Settings → \(h.actions.log.last ?? "nothing")")
        await h.snapshots(lab, "config")

        lab.step("banners")
        h.sidebar.setAppBannerItems([
            ListBannerItem(id: "hang", kind: .warning, title: "Relay froze for 6 seconds",
                           detail: "What it was doing is saved in ~/Library/Logs/Relay Dev/hang-123.txt. Please send that file.",
                           actionTitle: "Show File", action: {}),
            ListBannerItem(id: "store", kind: .error, title: "Local database unavailable", detail: "disk I/O error"),
        ])
        h.session.push(SessionSnapshot(link: .unreachable("The request timed out."), hub: nil,
                                       syncError: "Couldn't decode the sync page: missing key \"seq\"",
                                       lastSyncedAt: nil, configError: nil))
        await lab.pump(0.1)
        st = h.sidebar.debugState
        lab.expect(st.bannerTitles == ["Relay froze for 6 seconds", "Local database unavailable",
                                       "Can't reach hub — showing saved messages", "Sync problem"], "banners: \(st.bannerTitles)")
        lab.expect(st.footerLink == "Hub offline", "link dot says \(st.footerLink)")
        Self.click("Resync", in: h)
        lab.expect(h.actions.log.last == "resync", "Resync → \(h.actions.log.last ?? "nothing")")
        await h.push(rows: sevenPinned)
        await h.settle(lab, "rows back")
        await h.snapshots(lab, "banners")
        h.sidebar.setAppBannerItems([])

        for (state, title, button, action) in [("unpaired", "Not paired", "Pair phone", "openPairing"),
                                                ("pairing", "Pairing — confirm on your phone", "Show", "openPairing"),
                                                ("error", "Google Messages error", "Pair phone", "openPairing")] {
            h.session.push(SessionSnapshot(link: .live, hub: HubStatus(state: state), syncError: nil, lastSyncedAt: nil, configError: nil))
            await lab.pump(0.05)
            lab.expect(h.sidebar.debugState.bannerTitles == [title], "\(state): \(h.sidebar.debugState.bannerTitles)")
            Self.click(button, in: h)
            lab.expect(h.actions.log.last == action, "\(button) → \(h.actions.log.last ?? "nothing")")
        }
        h.session.push(SessionSnapshot(link: .live, hub: HubStatus(state: "connected", phoneResponding: false, browserActive: false,
                                                                   browserInactiveReason: "Opened on messages.google.com",
                                                                   phoneBatteryLow: true,
                                                                   backfill: HubStatus.Backfill(running: true, error: "throttled")),
                                       syncError: nil, lastSyncedAt: nil, configError: nil))
        await lab.pump(0.1)
        st = h.sidebar.debugState
        lab.expect(st.bannerTitles == ["Google Messages was opened in another browser", "Phone not responding",
                                       "Phone battery low", "Couldn't load message history"], "connected issues: \(st.bannerTitles)")
        lab.expect(st.footerLink == "Phone offline", "link dot says \(st.footerLink)")
        lab.expect(st.footerHistory == "History paused", "history says \(st.footerHistory ?? "nil")")
        Self.click("Use Relay here", in: h)
        lab.expect(h.actions.log.last == "reclaim", "Use Relay here → \(h.actions.log.last ?? "nothing")")
        await h.snapshots(lab, "connected-issues")

        lab.step("history")
        h.session.push(SessionSnapshot(link: .live, hub: HubStatus(state: "connected", backfill: HubStatus.Backfill(
            running: true, conversationsTotal: 1600, conversationsDone: 120, messages: 4300)),
                                       syncError: nil, lastSyncedAt: nil, configError: nil))
        await lab.pump(0.1)
        st = h.sidebar.debugState
        lab.expect(st.bannerTitles.isEmpty, "connected + history shows banners: \(st.bannerTitles)")
        lab.expect(st.footerHistory == "History \(120.formatted())/\(1600.formatted())", "history says \(st.footerHistory ?? "nil")")
        await h.shot(lab, "history-light")
        h.session.push(ListFakes.Session.connected)   // stops the spinner
        await lab.pump(0.1)
        lab.expect(h.sidebar.debugState.footerHistory == nil, "history indicator stayed")
        await lab.waitForIdle(timeout: 5, "after modes")
    }

    static func click(_ title: String, in h: ListFakes.Harness) {
        let button = ListFakes.Harness.find(in: h.sidebar.view) { ($0 as? NSButton)?.title == title } as? NSButton
        button?.performClick(nil)
    }
}

// MARK: - list-menus

/// Context menus, swipe actions, pinned tile and banner menus: built and checked, never shown.
struct ListMenusScenario: LabScenario {
    let name = "list-menus"

    static func titles(_ m: NSMenu?) -> [String] {
        (m?.items ?? []).map { $0.isSeparatorItem ? "-" : $0.title }
    }

    static func expectedTitles(_ c: Conversation) -> [String] {
        var t = [c.unread ? "Mark as Read" : "Mark as Unread", c.pinned ? "Unpin" : "Pin",
                 c.muted ? "Show Alerts" : "Hide Alerts", "-", c.isArchived ? "Move to Inbox" : "Archive", "Delete Conversation…"]
        if ConversationMenu.canBlock(c) { t.append("Block…") }
        if let n = ConversationMenu.number(of: c) {
            t.append("-")
            if ConversationMenu.canAddContact(c) { t.append("Add to Contacts…") }
            t.append("Copy \(n)")
        }
        return t
    }

    func rightClick(_ table: NSTableView, row: Int, window: NSWindow) -> NSEvent? {
        let rect = table.rect(ofRow: row)
        let p = table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
        return NSEvent.mouseEvent(with: .rightMouseDown, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
    }

    func run(_ lab: LabContext) async throws {
        lab.step("setup")
        let h = try await ListFakes.Harness.make(lab, scenario: name)
        await h.settle(lab, "first snapshot")
        guard let table = h.table() else { throw LabFailure("no table") }
        let inbox = h.inbox.current.inbox
        let unpinned = inbox.filter { !$0.conversation.pinned }

        lab.step("context-menus")
        var checked = 0
        for r in 1..<min(table.numberOfRows, 16) {
            let c = unpinned[r - 1].conversation
            guard let ev = rightClick(table, row: r, window: h.window), let menu = table.menu(for: ev) else {
                lab.expect(false, "row \(r): no menu")
                continue
            }
            menu.delegate?.menuNeedsUpdate?(menu)
            let got = Self.titles(menu)
            let want = Self.expectedTitles(c)
            lab.expect(got == want, "row \(r) (\(c.id)): menu \(got), want \(want)")
            checked += 1
        }
        lab.note("checked \(checked) context menus")
        // Run one item: Pin on the first unpinned row.
        if let ev = rightClick(table, row: 1, window: h.window), let menu = table.menu(for: ev) {
            menu.delegate?.menuNeedsUpdate?(menu)
            if let i = menu.items.firstIndex(where: { $0.title == "Pin" }) { menu.performActionForItem(at: i) }
            lab.expect(h.actions.log.last == "togglePin \(unpinned[0].id)", "Pin → \(h.actions.log.last ?? "nothing")")
        }
        // The pinned grid row has no row menu.
        if let ev = rightClick(table, row: 0, window: h.window), let menu = table.menu(for: ev) {
            menu.delegate?.menuNeedsUpdate?(menu)
            lab.expect(menu.items.isEmpty, "pinned grid row got a row menu: \(Self.titles(menu))")
        }

        lab.step("swipe-actions")
        for r in 1..<12 {
            let c = unpinned[r - 1].conversation
            let leading = table.delegate?.tableView?(table, rowActionsForRow: r, edge: .leading) ?? []
            let trailing = table.delegate?.tableView?(table, rowActionsForRow: r, edge: .trailing) ?? []
            lab.expect(leading.map(\.title) == [c.unread ? "Read" : "Unread"], "row \(r) leading \(leading.map(\.title))")
            lab.expect(trailing.map(\.title) == ["Delete", c.isArchived ? "Inbox" : "Archive", c.muted ? "Alerts" : "Hide Alerts"],
                       "row \(r) trailing \(trailing.map(\.title))")
            lab.expect(trailing.first?.style == .destructive, "row \(r): Delete isn't destructive")
        }
        lab.expect((table.delegate?.tableView?(table, rowActionsForRow: 0, edge: .leading) ?? []).isEmpty,
                   "pinned grid row has swipe actions")

        lab.step("archive-swipe")
        h.sidebar.showingArchive = true
        await h.settle(lab, "archive")
        let archived = h.inbox.current.archive
        if let first = archived.first?.conversation {
            let trailing = table.delegate?.tableView?(table, rowActionsForRow: 0, edge: .trailing) ?? []
            lab.expect(trailing.map(\.title).dropFirst().first == "Inbox", "archived row trailing \(trailing.map(\.title))")
            if let ev = rightClick(table, row: 0, window: h.window), let menu = table.menu(for: ev) {
                menu.delegate?.menuNeedsUpdate?(menu)
                lab.expect(Self.titles(menu) == Self.expectedTitles(first), "archived menu \(Self.titles(menu))")
            }
        }
        h.sidebar.showingArchive = false
        await h.settle(lab, "inbox")

        lab.step("pinned-tiles")
        await lab.pump(0.1)
        let pinnedCell = table.view(atColumn: 0, row: 0, makeIfNecessary: false)
        let tiles = pinnedCell.map { cell in cell.subviews.filter { $0.toolTip != nil } } ?? []
        lab.expect(tiles.count == 4, "\(tiles.count) pinned tiles")
        for (tile, row) in zip(tiles, inbox.prefix(4)) {
            guard let ev = NSEvent.mouseEvent(with: .rightMouseDown, location: tile.convert(NSPoint(x: 10, y: 10), to: nil),
                                              modifierFlags: [], timestamp: 0, windowNumber: h.window.windowNumber,
                                              context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { continue }
            let got = Self.titles(tile.menu(for: ev))
            lab.expect(got == Self.expectedTitles(row.conversation), "tile \(row.id): \(got)")
        }
        // Clicking a tile selects it.
        if let tile = tiles.dropFirst().first,
           let ev = NSEvent.mouseEvent(with: .leftMouseDown, location: tile.convert(NSPoint(x: 10, y: 10), to: nil),
                                       modifierFlags: [], timestamp: 0, windowNumber: h.window.windowNumber,
                                       context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
            tile.mouseDown(with: ev)
            lab.expect(h.actions.log.last == "select \(inbox[1].id)", "tile click → \(h.actions.log.last ?? "nothing")")
            lab.expect(h.sidebar.selectedConversationId == inbox[1].id, "tile click didn't select")
        }

        lab.step("banner-menu")
        h.session.push(SessionSnapshot(link: .unreachable("connection refused"), hub: nil, syncError: nil, lastSyncedAt: nil, configError: nil))
        await lab.pump(0.1)
        let bannerViews = ListFakes.Harness.all(in: h.sidebar.view) { $0.menu?.items.first?.title == "Copy Message" }
        lab.expect(bannerViews.count == 1, "\(bannerViews.count) banner items with a Copy Message menu")
        if let menu = bannerViews.first?.menu {
            menu.performActionForItem(at: 0)
            lab.expect(h.actions.log.last == "copyText Can't reach hub — showing saved messages\nconnection refused",
                       "Copy Message → \(h.actions.log.last ?? "nothing")")
        }
        await lab.waitForIdle(timeout: 5, "after menus")
    }
}
