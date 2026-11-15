import AppKit
import RelayCore
import RelayLab
import RelayUI

/// Records what `embedThread` was asked for.
@MainActor
final class ComposeEmbedLog {
    var requests: [Conversation?] = []
}

// MARK: - newmessage-flow

/// The To: line against 5,000 synthetic people: type names, pick with the
/// keyboard, commit raw numbers with comma/Return, Backspace, chip select +
/// Delete, Esc, group name, out-of-order search results, the existing
/// conversation embedded and swapped 50 times, and sendNew.
struct ComposeNewMessageScenario: LabScenario {
    let name = "newmessage-flow"
    var timeout: Double { 180 }

    func run(_ lab: LabContext) async throws {
        lab.step("setup")
        let data = await Task.detached { ComposeFakes.makePeople(count: 5000) }.value
        lab.expect(data.people.count == 5000, "synthetic people: \(data.people.count)")
        let feed = ComposeFakes.People(people: data.people, conversations: data.conversations, loading: true)
        let actions = ComposeFakes.Actions()
        actions.sendDelay = 0.05
        guard let media = ComposeFakes.Media() else {
            lab.expect(false, "fake media couldn't draw")
            return
        }
        let log = ComposeEmbedLog()
        let vc = NewMessageViewController(people: feed, actions: actions, media: media) { c in
            log.requests.append(c)
            return c.map { ComposeFakes.ThreadStub($0) }
        }
        var subtitles: [String] = []
        vc.onSubtitleChange = { subtitles.append($0) }
        let w = ComposeFakes.window(lab, size: NSSize(width: 760, height: 560), dark: false, title: "newmessage-flow")
        // Below the (transparent) title bar, as in the app's detail pane under the toolbar.
        if let content = w.contentView {
            let r = w.contentLayoutRect
            vc.view.frame = NSRect(x: 0, y: 0, width: r.width, height: r.height)
            vc.view.autoresizingMask = [.width, .height]
            content.addSubview(vc.view)
        }
        w.showOffscreen()
        await lab.pump(0.3)
        let field = vc.recipientField

        func editorIsTo() -> Bool { (w.firstResponder as? NSTextView)?.delegate === field }
        func expectedSearch(_ q: String, excluding: Set<String> = []) async -> [Person] {
            let people = data.people
            return await Task.detached { PeopleIndex.search(q, in: people, excluding: excluding) }.value
        }
        func clearField() {
            ComposeFakes.command(#selector(NSResponder.cancelOperation(_:)), in: field)
        }

        lab.step("appear")
        lab.expect(feed.refreshCount == 1, "people.refresh() calls on appear: \(feed.refreshCount)")
        lab.expect(editorIsTo(), "To: field doesn't have focus on appear")
        lab.expect(log.requests.count == 1 && log.requests.first.map { $0 == nil } == true, "initial embed: \(log.requests.count)")
        lab.expect(vc.embeddedController == nil && vc.title == "New Message", "initial state")
        lab.snapshot(w, "empty-loading-light")

        lab.step("contacts-error")
        feed.push(PeopleSnapshot(people: data.people, loading: false,
                                 error: "Couldn't load your phone's contacts: The phone didn't respond in time"))
        await lab.pump(0.15)
        let errLabel = ComposeFakes.views("compose.contactsError", in: vc.view).first
        lab.expect(errLabel?.isHidden == false, "contacts error not shown")
        lab.expect((errLabel as? NSTextField)?.stringValue.hasSuffix("People from your conversations are still searchable.") == true,
                   "contacts error wording")
        lab.snapshot(w, "contacts-error-light")
        w.appearance = NSAppearance(named: .darkAqua)
        await lab.pump(0.15)
        lab.snapshot(w, "contacts-error-dark")
        w.appearance = NSAppearance(named: .aqua)

        lab.step("type-name")
        await ComposeFakes.type("an", into: field, window: w, lab: lab)
        let wantAn = await expectedSearch("an")
        let shown = await ComposeFakes.waitUntil(lab) { vc.areSuggestionsVisible && vc.suggestions == wantAn }
        lab.expect(shown, "suggestions for \"an\" (\(vc.suggestions.count)) don't match PeopleIndex.search (\(wantAn.count))")
        lab.expect(!wantAn.isEmpty, "no synthetic people match \"an\"")
        lab.snapshot(w, "suggestions-light")
        w.appearance = NSAppearance(named: .darkAqua)
        await lab.pump(0.15)
        lab.snapshot(w, "suggestions-dark")
        w.appearance = NSAppearance(named: .aqua)
        ComposeFakes.command(#selector(NSResponder.moveDown(_:)), in: field)
        ComposeFakes.command(#selector(NSResponder.moveDown(_:)), in: field)
        ComposeFakes.command(#selector(NSResponder.moveUp(_:)), in: field)
        lab.expect(vc.highlightedSuggestion == 1, "arrows: highlighted \(vc.highlightedSuggestion)")
        ComposeFakes.command(#selector(NSResponder.insertNewline(_:)), in: field)
        await lab.pump(0.05)
        lab.expect(vc.recipients.map(\.id) == [wantAn[1].id], "Return didn't add the highlighted person")
        lab.expect(field.stringValue.isEmpty && !vc.areSuggestionsVisible, "field not cleared after picking")
        lab.expect(editorIsTo(), "focus left the To: field after picking")

        lab.step("tab-pick")
        await ComposeFakes.type("ben", into: field, window: w, lab: lab)
        let wantBen = await expectedSearch("ben", excluding: Set(vc.recipients.map(\.id)))
        _ = await ComposeFakes.waitUntil(lab) { vc.suggestions == wantBen }
        ComposeFakes.command(#selector(NSResponder.insertTab(_:)), in: field)
        await lab.pump(0.05)
        lab.expect(vc.recipients.count == 2 && vc.recipients.last?.id == wantBen.first?.id, "Tab didn't add the first match")
        _ = await ComposeFakes.waitUntil(lab) { vc.isGroupNameVisible }
        lab.expect(vc.isGroupNameVisible, "group name hidden with 2 recipients")
        lab.expect(vc.subtitle == "New group", "subtitle: \(vc.subtitle)")

        lab.step("raw-number-comma")
        await ComposeFakes.type("555 010 1234,", into: field, window: w, lab: lab)
        _ = await ComposeFakes.waitUntil(lab) { vc.recipients.count == 3 }
        lab.expect(vc.recipients.last?.number == "5550101234" && vc.recipients.last?.name == "",
                   "comma didn't commit the raw number: \(vc.recipients.last?.number ?? "nil")")

        lab.step("raw-number-return")
        await ComposeFakes.type("(202) 555-0199", into: field, window: w, lab: lab, pause: 0.005)
        ComposeFakes.command(#selector(NSResponder.insertNewline(_:)), in: field)   // before the search lands
        _ = await ComposeFakes.waitUntil(lab) { vc.recipients.count == 4 }
        lab.expect(vc.recipients.last?.number == "2025550199" && vc.recipients.last?.formattedNumber == "(202) 555-0199",
                   "Return didn't commit the raw number")
        lab.snapshot(w, "chips-light")

        lab.step("backspace")
        ComposeFakes.command(#selector(NSResponder.deleteBackward(_:)), in: field)
        await lab.pump(0.05)
        lab.expect(vc.recipients.count == 3, "Backspace on empty didn't remove the last chip")

        lab.step("chip-select-delete")
        let chips = ComposeFakes.views("compose.recipient", in: vc.view)
        lab.expect(chips.count == 3, "chips: \(chips.count)")
        let firstId = vc.recipients.first?.id
        _ = chips.first?.accessibilityPerformPress()
        await lab.pump(0.05)
        lab.expect(vc.selectedRecipientIndex == 0, "clicking a chip didn't select it")
        lab.snapshot(w, "chip-selected-light")
        ComposeFakes.press(51, "\u{7f}", on: w.firstResponder, in: w)
        await lab.pump(0.05)
        lab.expect(vc.recipients.count == 2 && vc.recipients.first?.id != firstId, "Delete didn't remove the selected chip")
        lab.expect(editorIsTo(), "focus didn't return to the To: field")

        lab.step("group-name")
        lab.expect(vc.isGroupNameVisible, "group name hidden with 2 recipients")
        if let gf = ComposeFakes.views("compose.groupName", in: vc.view).first as? NSTextField {
            await ComposeFakes.type("Lab Group", into: gf, window: w, lab: lab, pause: 0.005)
        } else {
            lab.expect(false, "no group name field")
        }
        lab.expect(vc.groupName == "Lab Group", "group name: \(vc.groupName)")
        vc.focusRecipients()
        ComposeFakes.command(#selector(NSResponder.deleteBackward(_:)), in: field)
        _ = await ComposeFakes.waitUntil(lab) { !vc.isGroupNameVisible }
        lab.expect(!vc.isGroupNameVisible && vc.recipients.count == 1, "group name still shown with 1 recipient")

        lab.step("esc")
        await ComposeFakes.type("zz", into: field, window: w, lab: lab, pause: 0.005)
        clearField()
        lab.expect(field.stringValue.isEmpty && actions.cancelNewMessageCount == 0, "Esc with text didn't just clear it")
        clearField()
        lab.expect(actions.cancelNewMessageCount == 1, "Esc on empty didn't cancel New Message")

        lab.step("stale-results")
        feed.searchJitter = 0.12
        await ComposeFakes.type("ann", into: field, window: w, lab: lab, pause: 0.0)
        let wantAnn = await expectedSearch("ann", excluding: Set(vc.recipients.map(\.id)))
        let settled = await ComposeFakes.waitUntil(lab) { vc.suggestions == wantAnn }
        await lab.pump(0.3)   // let any stale result land too
        lab.expect(settled && vc.suggestions == wantAnn, "stale results replaced the latest (\(vc.suggestions.map(\.label).prefix(3)))")
        feed.searchJitter = 0.04
        clearField()

        lab.step("no-match")
        await ComposeFakes.type("qqqq", into: field, window: w, lab: lab)
        _ = await ComposeFakes.waitUntil(lab) { vc.areSuggestionsVisible }
        lab.expect(vc.suggestions.isEmpty && vc.areSuggestionsVisible, "no-match list")
        let msg = ComposeFakes.labels(in: vc.view).first { $0.hasPrefix("No one matches") }
        lab.expect(msg == "No one matches “qqqq”. Type a phone number to text it.", "no-match wording: \(msg ?? "nil")")
        lab.snapshot(w, "no-match-light")
        let before = vc.recipients
        ComposeFakes.command(#selector(NSResponder.insertNewline(_:)), in: field)
        lab.expect(vc.recipients == before, "Return on unmatched text added someone")
        clearField()

        lab.step("existing-conversation")
        let ones = data.conversations.filter { !$0.isGroup && !$0.readOnly && $0.otherParticipants.count == 1 }
        func person(_ c: Conversation) -> Person {
            let p = c.otherParticipants[0]
            return Person(name: p.name, number: p.number, formattedNumber: p.formattedNumber, avatarColor: p.avatarColor,
                          participantId: p.id, lastTs: c.lastTs)
        }
        guard ones.count >= 40 else {
            lab.expect(false, "not enough synthetic 1:1 conversations")
            return
        }
        vc.setRecipients([person(ones[0])])
        let matched = await ComposeFakes.waitUntil(lab) {
            vc.matchedConversation?.id == ones[0].id && (vc.embeddedController as? ComposeFakes.ThreadStub)?.conversation.id == ones[0].id
        }
        lab.expect(matched, "existing conversation not embedded")
        lab.expect(vc.composer.view.isHidden, "New Message composer shown over an existing conversation")
        lab.expect(vc.subtitle.hasPrefix("Existing conversation · "), "subtitle: \(vc.subtitle)")
        lab.snapshot(w, "existing-light")
        w.appearance = NSAppearance(named: .darkAqua)
        await lab.pump(0.15)
        lab.snapshot(w, "existing-dark")
        w.appearance = NSAppearance(named: .aqua)

        lab.step("swap-50")
        let embedsBefore = log.requests.count
        var swaps = 0
        for k in 0..<50 {
            let expected: Conversation? = k % 3 == 2 ? nil : ones[(k + 1) % ones.count]
            if k % 10 == 5 {
                // Rapid changes: only the last lookup may win.
                vc.setRecipients([person(ones[30])])
                vc.setRecipients([Person(name: "", number: "+1999555\(String(format: "%04d", k))")])
            }
            if let expected {
                vc.setRecipients([person(expected)])
            } else {
                vc.setRecipients([Person(name: "", number: "+1888555\(String(format: "%04d", k))")])
            }
            let ok = await ComposeFakes.waitUntil(lab) {
                guard vc.matchedConversation?.id == expected?.id else { return false }
                if let expected { return (vc.embeddedController as? ComposeFakes.ThreadStub)?.conversation.id == expected.id }
                return vc.embeddedController == nil
            }
            if ok { swaps += 1 } else { lab.expect(false, "swap \(k): matched \(vc.matchedConversation?.id ?? "nil"), want \(expected?.id ?? "nil")") }
        }
        lab.expect(swaps == 50, "swaps completed: \(swaps)/50")
        lab.expect(log.requests.count - embedsBefore >= 50, "embedThread calls during swaps: \(log.requests.count - embedsBefore)")
        lab.expect(vc.children.count <= 2, "child controllers leaked: \(vc.children.count)")
        lab.note("embed calls \(log.requests.count), lookups \(feed.lookupCount), searches \(feed.searchCount)")

        lab.step("send")
        vc.setRecipients([])
        _ = await ComposeFakes.waitUntil(lab) { vc.matchedConversation == nil && !vc.composer.view.isHidden }
        vc.composer.focus()
        vc.composer.textView.insertText("hi there", replacementRange: vc.composer.textView.selectedRange())
        ComposeFakes.press(36, "\r", on: vc.composer.textView, in: w)
        _ = await ComposeFakes.waitUntil(lab) { vc.sendError != nil && !vc.composer.isSending }
        lab.expect(vc.sendError == "Add someone in the To: line first.", "send without recipients: \(vc.sendError ?? "nil")")
        lab.expect(vc.composer.text == "hi there", "text lost after the To: error")
        lab.expect(actions.newSends.isEmpty, "sendNew called without recipients")
        lab.snapshot(w, "send-error-light")
        let a = Person(name: "", number: "+12025550100", formattedNumber: "(202) 555-0100")
        let b = Person(name: "", number: "+12025550101", formattedNumber: "(202) 555-0101")
        vc.setRecipients([a, b])
        _ = await ComposeFakes.waitUntil(lab) { vc.isGroupNameVisible }
        lab.expect(vc.sendError == nil, "To: error not cleared after adding people")
        ComposeFakes.press(36, "\r", on: vc.composer.textView, in: w)
        _ = await ComposeFakes.waitUntil(lab) { !actions.newSends.isEmpty && !vc.composer.isSending }
        lab.expect(actions.newSends.last == .init(recipients: [a, b], groupName: "Lab Group", text: "hi there", files: []),
                   "sendNew: \(String(describing: actions.newSends.last))")
        lab.expect(vc.composer.text.isEmpty, "composer not cleared after sendNew")
        ComposeFakes.press(53, "\u{1b}", on: vc.composer.textView, in: w)
        lab.expect(actions.cancelNewMessageCount == 2, "Esc in the New Message composer didn't cancel")
        lab.note("subtitles: \(subtitles.suffix(6))")
        await lab.waitForIdle(timeout: 6, "after new message")
    }
}

// MARK: - popover-content

/// Each popover's content controller rendered in an offscreen window (no
/// real NSPopover: AppKit could pull it onto the user's screen), light and dark,
/// plus their actions.
struct ComposePopoverScenario: LabScenario {
    let name = "popover-content"

    func run(_ lab: LabContext) async throws {
        let actions = ComposeFakes.Actions()
        guard let media = ComposeFakes.Media() else {
            lab.expect(false, "fake media couldn't draw")
            return
        }
        let presenter = ComposePopoverPresenter(actions: actions, media: media)
        let one = ComposeFakes.conversation(id: "lab-info", rcs: true, others: [ComposeFakes.ann])
        let synth = await Task.detached { Synthetic.conversations(count: 40, seed: 3) }.value
        let group50 = synth.first { $0.otherParticipants.count == 50 }
        lab.expect(group50 != nil, "no 50-person synthetic group")
        let small = ComposeFakes.conversation(id: "lab-group", rcs: false, others: [ComposeFakes.ann, ComposeFakes.ben, ComposeFakes.noName])

        // One window per appearance, reused: a new window's first display is
        // lab overhead (50–80 ms here), not popover content cost.
        let windows = [false, true].map { dark in
            ComposeFakes.window(lab, size: NSSize(width: 400, height: 300), dark: dark, title: "popover-content")
        }
        for w in windows { w.showOffscreen() }
        await lab.pump(0.3)
        func show(_ vc: NSViewController, _ name: String, dark: Bool) async {
            lab.step("render-\(name)")
            let w = windows[dark ? 1 : 0]
            w.contentView?.subviews.forEach { $0.removeFromSuperview() }
            let t0 = ProcessInfo.processInfo.systemUptime
            _ = vc.view
            let t1 = ProcessInfo.processInfo.systemUptime
            let size = vc.preferredContentSize
            w.resize(to: NSSize(width: size.width + 60, height: size.height + 60))
            let t2 = ProcessInfo.processInfo.systemUptime
            ComposeFakes.popoverFrame(vc.view, size: size, in: w)
            let t3 = ProcessInfo.processInfo.systemUptime
            w.contentView?.layoutSubtreeIfNeeded()
            w.displayIfNeeded()
            let t4 = ProcessInfo.processInfo.systemUptime
            CATransaction.flush()
            let t5 = ProcessInfo.processInfo.systemUptime
            lab.note(String(format: "%@ %@: load %.0f resize %.0f frame %.0f display %.0f flush %.0f ms", name, dark ? "dark" : "light",
                            (t1 - t0) * 1000, (t2 - t1) * 1000, (t3 - t2) * 1000, (t4 - t3) * 1000, (t5 - t4) * 1000))
            await lab.pump(0.25)
            lab.step("snapshot-\(name)")
            lab.snapshot(w, "\(name)-\(dark ? "dark" : "light")")
            lab.step("after-\(name)")
        }

        for dark in [false, true] {
            lab.step("render-\(dark ? "dark" : "light")")
            await show(presenter.makeReactionPicker(current: "😂") { _ in }, "picker", dark: dark)
            let custom = presenter.makeReactionPicker(current: nil) { _ in }
            custom.opensCharacterPalette = false
            _ = custom.view
            custom.showCustom()
            await show(custom, "picker-custom", dark: dark)
            let reactions = [Reaction(emoji: "❤️", participantIds: ["p-ann", "p-ben"]),
                             Reaction(emoji: "😂", participantIds: ["me"], fromMe: true),
                             Reaction(emoji: "👍", participantIds: ["p-unknown", "p-ann"]),
                             Reaction(emoji: "🤔", participantIds: [])]
            await show(presenter.makeReactionDetails(reactions, in: small), "details", dark: dark)
            await show(presenter.makeConversationInfo(one), "info-1to1", dark: dark)
            await show(presenter.makeConversationInfo(small), "info-group", dark: dark)
            if let g = group50 { await show(presenter.makeConversationInfo(g), "info-group50", dark: dark) }
        }

        lab.step("picker-actions")
        var picks: [String] = []
        let picker = presenter.makeReactionPicker(current: "😂") { picks.append($0) }
        await show(picker, "picker-act", dark: false)
        lab.expect(picker.buttons.count == 8, "picker buttons: \(picker.buttons.count)")
        lab.expect(picker.buttons.count > 3 && picker.buttons[3].toolTip == "Remove your 😂", "current reaction not marked")
        lab.expect(picker.buttons.first?.toolTip == "React ❤️", "tooltip wording")
        picker.buttons.first?.performClick(nil)
        picker.buttons.dropFirst().first?.performClick(nil)
        lab.expect(picks == ["❤️"], "picks: \(picks)")
        var customPicks: [String] = []
        let custom = presenter.makeReactionPicker(current: nil) { customPicks.append($0) }
        custom.opensCharacterPalette = false
        await show(custom, "picker-custom-act", dark: false)
        custom.buttons.last?.performClick(nil)   // "＋"
        lab.expect(custom.isCustom, "＋ didn't switch to any-emoji mode")
        if let w = custom.view.window {
            await ComposeFakes.type("x 👍🏽", into: custom.customField, window: w, lab: lab, pause: 0.01)
        }
        lab.expect(customPicks == ["👍🏽"], "custom emoji picks: \(customPicks)")
        lab.expect(ComposeTapbackPickerViewController.firstEmoji("abc 1") == nil, "firstEmoji digits")

        lab.step("details")
        let details = presenter.makeReactionDetails([Reaction(emoji: "❤️", participantIds: ["p-ann", "p-ben"]),
                                                     Reaction(emoji: "😂", participantIds: ["me", "p-ann"], fromMe: true),
                                                     Reaction(emoji: "👍", participantIds: ["p-unknown"]),
                                                     Reaction(emoji: "🎉", participantIds: [], fromMe: false)], in: small)
        _ = details.view
        lab.expect(details.rowTexts == ["Ann Fake, Ben Sample", "You, Ann Fake", "Someone", "0"], "details: \(details.rowTexts)")
        let many = (0..<200).map { Reaction(emoji: Tapbacks.all[$0 % 7], participantIds: ["p-ann"]) }
        let big = presenter.makeReactionDetails(many, in: small)
        _ = big.view
        lab.expect(big.preferredContentSize.height <= 420, "200 reactions popover height \(big.preferredContentSize.height)")

        lab.step("info-actions")
        let info = presenter.makeConversationInfo(one)
        await show(info, "info-act", dark: false)
        lab.expect(info.pinButton.title == "Pin" && info.muteButton.title == "Hide Alerts", "button titles")
        info.pinButton.performClick(nil)
        info.muteButton.performClick(nil)
        lab.expect(actions.calls.contains("togglePin lab-info") && actions.calls.contains("toggleMute lab-info"), "pin/mute: \(actions.calls)")
        lab.expect(info.visibleCopyButtons.count == 1, "copy buttons: \(info.visibleCopyButtons.count)")
        info.visibleCopyButtons.first?.performClick(nil)
        lab.expect(actions.copied == ["+15550100001"], "copied: \(actions.copied)")
        let titles = info.moreMenu().items.map { $0.isSeparatorItem ? "-" : $0.title }
        lab.expect(titles == ["Mark as Unread", "Pin", "Hide Alerts", "-", "Archive", "Delete Conversation…", "Block…", "-",
                              "Copy (555) 010-0001"], "More menu: \(titles)")
        var pinned = one
        pinned.pinned = true
        pinned.muted = true
        info.update(conversation: pinned)
        lab.expect(info.pinButton.title == "Unpin" && info.muteButton.title == "Show Alerts", "update didn't refresh buttons")
        lab.expect(info.moreMenu().items.first { $0.title == "Unpin" } != nil, "More menu not fresh after update")
        if let g = group50 {
            let gi = presenter.makeConversationInfo(g)
            await show(gi, "info-group50-act", dark: false)
            lab.expect(gi.preferredContentSize.height < 560, "50-person info height \(gi.preferredContentSize.height)")
            lab.expect(gi.people.count == 50 && gi.peopleTable?.numberOfRows == 50, "50-person table rows")
            let visible = gi.visibleCopyButtons
            lab.expect(visible.count >= 7 && visible.count < 20, "visible rows in the 50-person table: \(visible.count)")
            visible.last?.performClick(nil)
            let row = visible.last?.tag ?? -1
            let want = gi.people.indices.contains(row) ? (gi.people[row].number.isEmpty ? gi.people[row].formattedNumber : gi.people[row].number) : "?"
            lab.expect(actions.copied.last == want, "copy from row \(row): \(actions.copied.last ?? "nil") want \(want)")
        }
        lab.expect(presenter.popover == nil, "a real popover was shown in the lab")
        await lab.waitForIdle(timeout: 5, "after popovers")
    }
}
