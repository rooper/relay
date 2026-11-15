import AppKit
import RelayCore
import RelayLab
@testable import RelayUI
import XCTest

// MARK: - Fakes (synthetic data only)

@MainActor
private final class ComposeTestActions: RelayActions {
    var sendResult = true
    var sends: [(text: String, cid: String, reply: String?)] = []
    var fileSends: [(urls: [URL], cid: String, caption: String?)] = []
    var newSends: [(people: [Person], group: String, text: String, files: [URL])] = []
    var pings: [String] = []
    var calls: [String] = []
    var copied: [String] = []

    func select(conversationId: String?) {}
    func startNewMessage() {}
    func cancelNewMessage() { calls.append("cancelNewMessage") }
    func open(searchHit: LocalStore.SearchHit) {}
    func toggleUnread(_ c: Conversation) { calls.append("toggleUnread") }
    func togglePin(_ c: Conversation) { calls.append("togglePin \(c.id)") }
    func toggleMute(_ c: Conversation) { calls.append("toggleMute \(c.id)") }
    func toggleArchive(_ c: Conversation) {}
    func delete(_ c: Conversation) {}
    func block(_ c: Conversation) {}
    func markReadIfNeeded(conversationId: String) {}
    func addToContacts(number: String, suggestedName: String) {}
    func react(to message: Message, emoji: String) {}
    func reply(to message: Message) {}
    func retry(_ message: Message) {}
    func deleteMessage(_ message: Message) {}
    func saveAttachment(_ message: Message, _ attachment: Attachment) {}
    func copyAttachment(_ message: Message, _ attachment: Attachment) {}
    func openAttachment(_ message: Message, _ attachment: Attachment) {}
    func copyText(_ text: String) { copied.append(text) }
    func send(text: String, conversationId: String, replyToId: String?) async -> Bool {
        sends.append((text, conversationId, replyToId))
        await Task.yield()
        return sendResult
    }
    func sendFiles(_ urls: [URL], conversationId: String, caption: String?) { fileSends.append((urls, conversationId, caption)) }
    func sendNew(to recipients: [Person], groupName: String, text: String, files: [URL]) async -> Bool {
        newSends.append((recipients, groupName, text, files))
        return true
    }
    func typingPing(conversationId: String) { pings.append(conversationId) }
    func stageFiles(_ urls: [URL], conversationId: String) {}
    func openSettings() {}
    func openPairing() {}
    func reclaim() {}
    func resync() {}
}

@MainActor
private final class ComposeTestDrafts: DraftsProviding {
    var store: [String: String]
    init(_ s: [String: String] = [:]) { store = s }
    func draft(for conversationId: String) -> String? { store[conversationId] }
    func setDraft(_ text: String, for conversationId: String) {
        store[conversationId] = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }
    func subscribe(_ onChange: @escaping @MainActor (Set<String>) -> Void) -> FeedSubscription { FeedSubscription {} }
}

@MainActor
private final class ComposeTestPeople: PeopleProviding {
    var current = PeopleSnapshot(people: [], loading: false, error: nil)
    var match: Conversation?
    var refreshes = 0
    func subscribe(_ onChange: @escaping @MainActor @Sendable (PeopleSnapshot) -> Void) -> FeedSubscription { FeedSubscription {} }
    func refresh() { refreshes += 1 }
    func search(_ query: String, excluding: Set<String>) async -> [Person] {
        PeopleIndex.search(query, in: current.people, excluding: excluding)
    }
    func conversation(with people: [Person]) async -> Conversation? { match }
}

@MainActor
private final class ComposeTestMedia: MediaProviding {
    let image: CGImage
    init?() {
        guard let ctx = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let img = ctx.makeImage() else { return nil }
        image = img
    }
    func cachedAvatar(_ key: AvatarKey, diameter: CGFloat, scale: CGFloat) -> CGImage? { image }
    func avatar(_ key: AvatarKey, diameter: CGFloat, scale: CGFloat) async -> CGImage { image }
    func cachedThumbnail(_ message: Message, _ attachment: Attachment, maxPixel: Int) -> CGImage? { nil }
    func thumbnail(_ message: Message, _ attachment: Attachment, maxPixel: Int) async throws -> CGImage? { nil }
}

private let composeMe = Participant(id: "me", name: "Me", number: "+15550000000", isMe: true)
private let composeAnn = Participant(id: "p-ann", name: "Ann Fake", number: "+15550100001", formattedNumber: "(555) 010-0001")
private let composeBen = Participant(id: "p-ben", name: "Ben Sample", number: "+15550100002", formattedNumber: "(555) 010-0002")

private func composeConv(_ id: String, rcs: Bool = true, others: [Participant] = [composeAnn]) -> Conversation {
    Conversation(id: id, seq: 1, isGroup: others.count > 1, protocol: rcs ? "rcs" : "sms", participants: [composeMe] + others)
}

private func composeMessage(_ id: String, in c: Conversation, from p: Participant?, text: String) -> Message {
    Message(id: id, seq: 1, conversationId: c.id, senderId: p?.id ?? "me", senderName: p?.name ?? "", fromMe: p == nil,
            ts: 1, status: "received", protocol: c.protocol, text: text)
}

@MainActor
private func composeControl(_ id: String, in v: NSView) -> NSControl? {
    if v.identifier?.rawValue == id, let c = v as? NSControl { return c }
    for s in v.subviews { if let c = composeControl(id, in: s) { return c } }
    return nil
}

@MainActor
private func composeSettle(_ cond: () -> Bool) async {
    for _ in 0..<200 where !cond() { try? await Task.sleep(nanoseconds: 5_000_000) }
}

// MARK: - Tests

final class ComposeTests: XCTestCase {
    func testFirstEmoji() {
        let f = ComposeTapbackPickerViewController.firstEmoji
        XCTAssertEqual(f("hi 👍🏽 x"), "👍🏽")
        XCTAssertNil(f("abc"))
        XCTAssertEqual(f("🇺🇸"), "🇺🇸")
        XCTAssertEqual(f("👨‍👩‍👧"), "👨‍👩‍👧")
        XCTAssertNil(f("1"))
        XCTAssertEqual(f("❤️"), "❤️")
    }

    func testReactionNames() {
        let c = composeConv("c1", others: [composeAnn, composeBen])
        XCTAssertEqual(ComposeReactionNames.names(Reaction(emoji: "❤️", participantIds: ["p-ann", "p-ben"]), in: c), "Ann Fake, Ben Sample")
        XCTAssertEqual(ComposeReactionNames.names(Reaction(emoji: "😂", participantIds: ["me", "p-ann"], fromMe: true), in: c), "You, Ann Fake")
        XCTAssertEqual(ComposeReactionNames.names(Reaction(emoji: "👍", participantIds: ["zz"]), in: c), "Someone")
        XCTAssertEqual(ComposeReactionNames.names(Reaction(emoji: "🎉", participantIds: []), in: c), "0")
        XCTAssertEqual(ComposeReactionNames.summary([Reaction(emoji: "❤️", participantIds: ["p-ann"])], in: c), "❤️ Ann Fake")
    }

    @MainActor
    func testReplyWording() {
        let c = composeConv("c1", others: [composeAnn, Participant(id: "p-x", number: "+1555", formattedNumber: "(555) 123")])
        XCTAssertEqual(ComposeReplyRow.title(for: composeMessage("m", in: c, from: composeAnn, text: "x"), in: c), "Replying to Ann Fake:")
        XCTAssertEqual(ComposeReplyRow.title(for: composeMessage("m", in: c, from: nil, text: "x"), in: c), "Replying to yourself:")
        var anon = composeMessage("m", in: c, from: c.participants[2], text: "")
        anon.senderName = ""
        XCTAssertEqual(ComposeReplyRow.title(for: anon, in: c), "Replying to (555) 123:")
        anon.senderId = "gone"
        XCTAssertEqual(ComposeReplyRow.title(for: anon, in: c), "Replying to message:")
        XCTAssertEqual(ComposeReplyRow.body(for: anon), "Attachment")
        XCTAssertEqual(ComposeReplyRow.body(for: composeMessage("m", in: c, from: nil, text: "a\nb")), "a b")
    }

    @MainActor
    func testComposerIsTextKit1AndRestoresDraft() {
        let drafts = ComposeTestDrafts(["c-draft": "hello"])
        let actions = ComposeTestActions()
        let composer = ComposerViewController(mode: .conversation(composeConv("c-draft")), actions: actions, drafts: drafts)
        _ = composer.view
        XCTAssertNil(composer.textView.textLayoutManager, "must be TextKit 1 from birth")
        XCTAssertEqual(composer.text, "hello")
        composer.textView.insertText(" world", replacementRange: NSRange(location: 5, length: 0))
        XCTAssertEqual(drafts.store["c-draft"], "hello world")
        XCTAssertEqual(actions.pings, ["c-draft"])
        XCTAssertNil(composer.textView.textLayoutManager)
    }

    @MainActor
    func testNewMessageModeKeepsNoDraftAndNoPings() {
        let actions = ComposeTestActions()
        let composer = ComposerViewController(mode: .newMessage(onSend: { _, _ in true }), actions: actions, drafts: nil)
        _ = composer.view
        composer.textView.insertText("hi", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(actions.pings.isEmpty)
        XCTAssertFalse(composer.focusesOnAppear)
    }

    @MainActor
    func testStageDedupesAndNormalizes() {
        let composer = ComposerViewController(mode: .conversation(composeConv("c-stage-\(UUID().uuidString)")),
                                              actions: ComposeTestActions(), drafts: ComposeTestDrafts())
        _ = composer.view
        let a = URL(fileURLWithPath: "/tmp/compose-test/a.png")
        let b = URL(fileURLWithPath: "/tmp/compose-test/./b.pdf")
        composer.stage([a, b, a])
        composer.stage([URL(fileURLWithPath: "/tmp/compose-test/b.pdf")])
        XCTAssertEqual(composer.stagedFiles.map(\.path), ["/tmp/compose-test/a.png", "/tmp/compose-test/b.pdf"])
    }

    @MainActor
    func testStagedFilesSurviveANewComposerForTheConversation() {
        let id = "c-keep-\(UUID().uuidString)"
        let a = URL(fileURLWithPath: "/tmp/compose-test/keep.png")
        let first = ComposerViewController(mode: .conversation(composeConv(id)), actions: ComposeTestActions(), drafts: nil)
        _ = first.view
        first.stage([a])
        let second = ComposerViewController(mode: .conversation(composeConv(id)), actions: ComposeTestActions(), drafts: nil)
        _ = second.view
        XCTAssertEqual(second.stagedFiles, [a])
    }

    @MainActor
    func testSetReplyIgnoresOtherConversations() {
        let c = composeConv("c-reply")
        let composer = ComposerViewController(mode: .conversation(c), actions: ComposeTestActions(), drafts: nil)
        _ = composer.view
        let h0 = composer.preferredHeight
        composer.setReply(composeMessage("m1", in: c, from: composeAnn, text: "hi"), in: c)
        XCTAssertEqual(composer.replyMessage?.id, "m1")
        XCTAssertGreaterThan(composer.preferredHeight, h0)
        let other = composeConv("c-other")
        composer.setReply(composeMessage("m2", in: other, from: composeAnn, text: "x"), in: other)
        XCTAssertNil(composer.replyMessage)
        XCTAssertEqual(composer.preferredHeight, h0)
    }

    @MainActor
    func testSendSuccessClearsAndFailureKeeps() async {
        let c = composeConv("c-send")
        let actions = ComposeTestActions()
        let drafts = ComposeTestDrafts()
        let composer = ComposerViewController(mode: .conversation(c), actions: actions, drafts: drafts)
        _ = composer.view
        composer.setReply(composeMessage("q", in: c, from: composeAnn, text: "?"), in: c)
        composer.textView.insertText("  hello  ", replacementRange: NSRange(location: 0, length: 0))
        composeControl("compose.send", in: composer.view)?.performClick(nil)
        XCTAssertTrue(composer.isSending)
        // v1: cleared at once, field stays editable for the next message.
        XCTAssertEqual(composer.text, "")
        XCTAssertNil(composer.replyMessage)
        XCTAssertTrue(composer.textView.isEditable)
        await composeSettle { !composer.isSending }
        XCTAssertEqual(actions.sends.first?.text, "hello")
        XCTAssertEqual(actions.sends.first?.reply, "q")
        XCTAssertEqual(composer.text, "")
        XCTAssertNil(composer.replyMessage)
        XCTAssertNil(drafts.store["c-send"])

        actions.sendResult = false
        composer.textView.insertText("keep me", replacementRange: NSRange(location: 0, length: 0))
        composeControl("compose.send", in: composer.view)?.performClick(nil)
        await composeSettle { !composer.isSending }
        XCTAssertEqual(actions.sends.count, 2)
        XCTAssertEqual(composer.text, "keep me")
        XCTAssertTrue(composer.textView.isEditable)
        XCTAssertEqual(drafts.store["c-send"], "keep me")
    }

    /// Ordinary drafts lay out contiguously (non-contiguous TextKit 1 logs
    /// internal glyph errors on mixed scripts); a long paste goes non-contiguous
    /// before it lands, and back once the draft is short again.
    @MainActor
    func testLayoutModeFollowsDraftSize() async {
        let composer = ComposerViewController(mode: .conversation(composeConv("c-mode")), actions: ComposeTestActions(), drafts: nil)
        _ = composer.view
        let tv = composer.textView
        tv.insertText(String(repeating: "word ", count: 190), replacementRange: tv.selectedRange())   // 950
        XCTAssertFalse(composer.usesNonContiguousLayout)
        tv.insertText(String(repeating: "word ", count: 2_000), replacementRange: tv.selectedRange())
        XCTAssertTrue(composer.usesNonContiguousLayout, "a 10k-char draft should be non-contiguous")
        tv.setSelectedRange(NSRange(location: 0, length: 9_650))
        tv.insertText("", replacementRange: tv.selectedRange())   // 1,300 left: hysteresis keeps it
        XCTAssertTrue(composer.usesNonContiguousLayout)
        tv.selectAll(nil)
        tv.insertText("short", replacementRange: tv.selectedRange())
        await composeSettle { !composer.usesNonContiguousLayout }
        XCTAssertFalse(composer.usesNonContiguousLayout, "a short draft should go contiguous again")
    }

    @MainActor
    func testFilesGoWithCaptionOnFirst() {
        let c = composeConv("c-files-\(UUID().uuidString)")
        let actions = ComposeTestActions()
        let composer = ComposerViewController(mode: .conversation(c), actions: actions, drafts: nil)
        _ = composer.view
        let files = [URL(fileURLWithPath: "/tmp/compose-test/1.png"), URL(fileURLWithPath: "/tmp/compose-test/2.png")]
        composer.stage(files)
        composer.textView.insertText("look", replacementRange: NSRange(location: 0, length: 0))
        composeControl("compose.send", in: composer.view)?.performClick(nil)
        XCTAssertEqual(actions.fileSends.count, 1)
        XCTAssertEqual(actions.fileSends.first?.urls, files)
        XCTAssertEqual(actions.fileSends.first?.caption, "look")
        XCTAssertTrue(actions.sends.isEmpty)
        XCTAssertTrue(composer.stagedFiles.isEmpty)
        XCTAssertEqual(composer.text, "")
    }

    func testWritePastedConvertsTIFFAndAvoidsCollisions() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("compose-paste-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let img = NSImage(size: NSSize(width: 4, height: 4), flipped: false) { r in
            NSColor.systemRed.setFill()
            r.fill()
            return true
        }
        let tiff = try XCTUnwrap(img.tiffRepresentation)
        let a = try ComposerViewController.writePasted(tiff, ext: "tiff", to: dir)
        let b = try ComposerViewController.writePasted(tiff, ext: "tiff", to: dir)
        XCTAssertEqual(a.pathExtension, "png")
        XCTAssertTrue(a.lastPathComponent.hasPrefix("Pasted Image "))
        XCTAssertNotEqual(a, b)
        let data = try Data(contentsOf: a)
        XCTAssertEqual(Array(data.prefix(4)), [0x89, 0x50, 0x4E, 0x47], "PNG signature")
        XCTAssertThrowsError(try ComposerViewController.writePasted(Data("nope".utf8), ext: "tiff", to: dir))
    }

    @MainActor
    func testNewMessageRecipientsGroupNameAndSendError() async throws {
        let people = ComposeTestPeople()
        let actions = ComposeTestActions()
        let media = try XCTUnwrap(ComposeTestMedia())
        var embeds: [String?] = []
        let vc = NewMessageViewController(people: people, actions: actions, media: media) { c in
            embeds.append(c?.id)
            return nil
        }
        _ = vc.view
        XCTAssertEqual(embeds.count, 1)
        XCTAssertEqual(vc.title, "New Message")
        let a = Person(name: "", number: "+12025550100")
        let b = Person(name: "Bea", number: "(202) 555-0101")
        vc.setRecipients([a, a, b])
        XCTAssertEqual(vc.recipients.map(\.id), [a.id, b.id])
        await composeSettle { vc.subtitle == "New group" }
        XCTAssertTrue(vc.isGroupNameVisible)
        XCTAssertEqual(vc.subtitle, "New group")

        vc.setRecipients([])
        XCTAssertFalse(vc.isGroupNameVisible)
        vc.composer.textView.insertText("hi", replacementRange: NSRange(location: 0, length: 0))
        composeControl("compose.send", in: vc.composer.view)?.performClick(nil)
        await composeSettle { vc.sendError != nil }
        XCTAssertEqual(vc.sendError, "Add someone in the To: line first.")
        XCTAssertEqual(vc.composer.text, "hi")

        vc.setRecipients([a])
        XCTAssertNil(vc.sendError)
        await composeSettle { !vc.composer.isSending }
        composeControl("compose.send", in: vc.composer.view)?.performClick(nil)
        await composeSettle { !actions.newSends.isEmpty && !vc.composer.isSending }
        XCTAssertEqual(actions.newSends.first?.people, [a])
        XCTAssertEqual(actions.newSends.first?.group, "", "group name only for groups")
        XCTAssertEqual(vc.composer.text, "")

        // An existing conversation swaps in the embedded controller and hides the group name.
        people.match = composeConv("c-match", others: [composeAnn, composeBen])
        vc.setRecipients([a, b])
        await composeSettle { vc.matchedConversation != nil }
        XCTAssertEqual(vc.matchedConversation?.id, "c-match")
        XCTAssertEqual(embeds.last ?? nil, "c-match")
        XCTAssertFalse(vc.isGroupNameVisible)
        XCTAssertEqual(vc.subtitle, "Existing conversation · RCS")
    }

    @MainActor
    func testPresenterBuildsTransientPopoversWithoutShowing() throws {
        let presenter = ComposePopoverPresenter(actions: ComposeTestActions(), media: try XCTUnwrap(ComposeTestMedia()))
        let picker = presenter.makeReactionPicker(current: "👍") { _ in }
        _ = picker.view
        XCTAssertEqual(picker.buttons.count, Tapbacks.all.count + 1)
        XCTAssertEqual(picker.buttons[1].toolTip, "Remove your 👍")
        let p = presenter.makePopover(picker)
        XCTAssertEqual(p.behavior, .transient)
        XCTAssertTrue(p.contentViewController === picker)
        XCTAssertFalse(p.isShown)
        XCTAssertNil(presenter.popover)
        // A view outside any window: nothing is shown (NSPopover would throw).
        presenter.showConversationInfo(composeConv("c"), relativeTo: .zero, of: NSView())
        XCTAssertNil(presenter.popover)
    }

    @MainActor
    func testPickerPicksOnceAndSwitchesToCustom() {
        var picks: [String] = []
        let picker = ComposeTapbackPickerViewController(current: nil) { picks.append($0) }
        picker.opensCharacterPalette = false
        _ = picker.view
        let quick = picker.preferredContentSize
        picker.buttons.last?.performClick(nil)
        XCTAssertTrue(picker.isCustom)
        XCTAssertNotEqual(picker.preferredContentSize, quick)
        picker.customField.stringValue = "ok 🎉"
        picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: picker.customField))
        picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: picker.customField))
        XCTAssertEqual(picks, ["🎉"])
    }

    @MainActor
    func testConversationInfoActionsAndMenu() throws {
        let actions = ComposeTestActions()
        var c = composeConv("c-info")
        let info = ComposeConversationInfoViewController(conversation: c, actions: actions, media: try XCTUnwrap(ComposeTestMedia()))
        _ = info.view
        XCTAssertEqual(info.pinButton.title, "Pin")
        XCTAssertEqual(info.muteButton.title, "Hide Alerts")
        info.pinButton.performClick(nil)
        info.muteButton.performClick(nil)
        XCTAssertEqual(actions.calls, ["togglePin c-info", "toggleMute c-info"])
        XCTAssertEqual(info.peopleTable?.numberOfRows, 1)
        let titles = info.moreMenu().items.map { $0.isSeparatorItem ? "-" : $0.title }
        XCTAssertEqual(titles, ["Mark as Unread", "Pin", "Hide Alerts", "-", "Archive", "Delete Conversation…", "Block…", "-",
                                "Copy (555) 010-0001"])
        c.pinned = true
        info.update(conversation: c)
        XCTAssertEqual(info.pinButton.title, "Unpin")
        XCTAssertEqual(ComposeConversationInfoViewController.rawNumber(composeAnn), "+15550100001")
    }
}
