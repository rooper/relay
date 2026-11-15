import AppKit
import RelayCore
import RelayLab
@testable import RelayUI
import XCTest

// Review-only tests (independent reviewer, copy review-a). Synthetic data only.

@MainActor
final class RVActions: RelayActions {
    var sendDelayNanos: UInt64 = 0
    var sends: [String] = []
    var newSends: [[Person]] = []
    func select(conversationId: String?) {}
    func startNewMessage() {}
    func cancelNewMessage() {}
    func open(searchHit: LocalStore.SearchHit) {}
    func toggleUnread(_ c: Conversation) {}
    func togglePin(_ c: Conversation) {}
    func toggleMute(_ c: Conversation) {}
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
    func copyText(_ text: String) {}
    func send(text: String, conversationId: String, replyToId: String?) async -> Bool {
        sends.append(text)
        if sendDelayNanos > 0 { try? await Task.sleep(nanoseconds: sendDelayNanos) }
        return true
    }
    func sendFiles(_ urls: [URL], conversationId: String, caption: String?) {}
    func sendNew(to recipients: [Person], groupName: String, text: String, files: [URL]) async -> Bool {
        newSends.append(recipients)
        return true
    }
    func typingPing(conversationId: String) {}
    func stageFiles(_ urls: [URL], conversationId: String) {}
    func openSettings() {}
    func openPairing() {}
    func reclaim() {}
    func resync() {}
}

@MainActor
private final class RVPeople: PeopleProviding {
    var current = PeopleSnapshot(people: [], loading: false, error: nil)
    /// Conversation returned for an exact recipient-id list, after `lookupDelay`.
    var matches: [[String]: Conversation] = [:]
    var lookupDelayNanos: UInt64 = 0
    func subscribe(_ onChange: @escaping @MainActor @Sendable (PeopleSnapshot) -> Void) -> FeedSubscription { FeedSubscription {} }
    func refresh() {}
    func search(_ query: String, excluding: Set<String>) async -> [Person] { [] }
    func conversation(with people: [Person]) async -> Conversation? {
        if lookupDelayNanos > 0 { try? await Task.sleep(nanoseconds: lookupDelayNanos) }
        return matches[people.map(\.id)]
    }
}

@MainActor
private final class RVMedia: MediaProviding {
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

@MainActor
private final class RVDrafts: DraftsProviding {
    var store: [String: String] = [:]
    func draft(for conversationId: String) -> String? { store[conversationId] }
    func setDraft(_ text: String, for conversationId: String) {
        store[conversationId] = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }
    func subscribe(_ onChange: @escaping @MainActor (Set<String>) -> Void) -> FeedSubscription { FeedSubscription {} }
}

@MainActor
private func rvViews<T: NSView>(_ type: T.Type, in v: NSView) -> [T] {
    var out: [T] = []
    if let t = v as? T { out.append(t) }
    for s in v.subviews { out.append(contentsOf: rvViews(type, in: s)) }
    return out
}

@MainActor
private func rvSettle(_ cond: () -> Bool) async {
    for _ in 0..<200 where !cond() { try? await Task.sleep(nanoseconds: 5_000_000) }
}

private let rvMe = Participant(id: "me", name: "Me", number: "+15550000000", isMe: true)
private let rvAnn = Participant(id: "p-ann", name: "Ann Fake", number: "+15550100001", formattedNumber: "(555) 010-0001")

final class ComposeReviewTests: XCTestCase {
    /// setRecipients with the same number but updated person data (e.g. the
    /// contact name resolved) must leave exactly one chip per recipient.
    @MainActor
    func testSetRecipientsWithUpdatedPersonKeepsOneChip() throws {
        let vc = NewMessageViewController(people: RVPeople(), actions: RVActions(), media: try XCTUnwrap(RVMedia())) { _ in nil }
        _ = vc.view
        let raw = Person(name: "", number: "+15550100001", formattedNumber: "(555) 010-0001")
        let named = Person(name: "Ann Fake", number: "+15550100001", formattedNumber: "(555) 010-0001")
        XCTAssertEqual(raw.id, named.id)
        vc.setRecipients([raw])
        vc.setRecipients([named])
        vc.view.layoutSubtreeIfNeeded()
        let chips = rvViews(ComposeRecipientChip.self, in: vc.view)
        XCTAssertEqual(vc.recipients.count, 1)
        XCTAssertEqual(chips.count, 1, "chips in the To: line: \(chips.map(\.person.label))")
        // The orphan still answers clicks with its stale index.
        if let orphan = chips.first(where: { $0.person == raw }) {
            vc.setRecipients([named, Person(name: "Ben", number: "+15550100002")])
            orphan.onRemove?()
            XCTAssertEqual(vc.recipients.map(\.name), ["Ben"], "clicking the orphan's × removed Ann (index 0)")
            XCTAssertNotNil(orphan.superview, "the orphan chip is still on screen")
        }
    }

    /// v1 parity: Return clears the composer at once and the next message can be
    /// typed while the first is in flight; a successful send keeps that typing.
    @MainActor
    func testTypingDuringSendIsKept() async throws {
        let actions = RVActions()
        actions.sendDelayNanos = 300_000_000
        let conv = Conversation(id: "c-rv", seq: 1, isGroup: false, protocol: "rcs", participants: [rvMe, rvAnn])
        let composer = ComposerViewController(mode: .conversation(conv), actions: actions, drafts: RVDrafts())
        let w = OffscreenWindow(size: NSSize(width: 500, height: 200))
        composer.view.frame = NSRect(x: 0, y: 0, width: 500, height: 120)
        w.contentView?.addSubview(composer.view)
        w.showOffscreen()
        defer { w.orderOut(nil) }
        let tv = composer.textView
        tv.insertText("first message", replacementRange: tv.selectedRange())
        let ret = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                 windowNumber: w.windowNumber, context: nil, characters: "\r",
                                                 charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        tv.keyDown(with: ret)
        XCTAssertTrue(composer.isSending)
        XCTAssertEqual(composer.text, "", "Return clears the composer at once")
        XCTAssertTrue(tv.isEditable)
        tv.insertText("second", replacementRange: tv.selectedRange())
        XCTAssertEqual(composer.text, "second")
        await rvSettle { !composer.isSending }
        XCTAssertEqual(composer.text, "second", "typing during the send is kept")
        XCTAssertEqual(actions.sends, ["first message"])
    }

    /// While the existing-conversation lookup for new recipients is in flight, the
    /// previous match (a 1:1 thread) must not stay embedded.
    @MainActor
    func testStaleMatchClearsWhileLookupRuns() async throws {
        let people = RVPeople()
        let a = Person(name: "Ann Fake", number: "+15550100001")
        let b = Person(name: "Ben", number: "+15550100002")
        people.matches[[a.id]] = Conversation(id: "c-ann", seq: 1, isGroup: false, protocol: "rcs", participants: [rvMe, rvAnn])
        var embeds: [String?] = []
        let vc = NewMessageViewController(people: people, actions: RVActions(), media: try XCTUnwrap(RVMedia())) { c in
            embeds.append(c?.id)
            return c.map { _ in NSViewController(nibName: nil, bundle: nil) }.map { vc in vc.view = NSView(); return vc }
        }
        _ = vc.view
        vc.setRecipients([a])
        await rvSettle { vc.matchedConversation != nil }
        XCTAssertEqual(vc.matchedConversation?.id, "c-ann")
        people.lookupDelayNanos = 200_000_000
        vc.addRecipient(b)
        XCTAssertEqual(vc.recipients.count, 2)
        XCTAssertNil(vc.matchedConversation, "the 1:1 match for Ann must go as soon as Ben is added")
        XCTAssertTrue(vc.isGroupNameVisible)
        await rvSettle { vc.matchedConversation == nil }
        XCTAssertNil(vc.matchedConversation)
        XCTAssertTrue(vc.isGroupNameVisible)
    }
}

final class ComposeReviewPasteTests: XCTestCase {
    /// A big screenshot pasted as image data: how long does `paste(from:)` hold main?
    /// (Private named pasteboard; never touches the general one.)
    @MainActor
    func testPastingLargeImageDataMainThreadTime() throws {
        let w = 5120, h = 2880
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return XCTFail("ctx") }
        ctx.setFillColor(NSColor.systemTeal.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        for i in 0..<200 {
            ctx.setFillColor(NSColor(hue: CGFloat(i) / 200, saturation: 0.6, brightness: 0.8, alpha: 1).cgColor)
            ctx.fill(CGRect(x: (i * 97) % w, y: (i * 53) % h, width: 300, height: 200))
        }
        guard let img = ctx.makeImage() else { return XCTFail("img") }
        let tiff = try XCTUnwrap(NSBitmapImageRep(cgImage: img).tiffRepresentation)
        let pb = NSPasteboard(name: NSPasteboard.Name("relay-review-a-\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        pb.clearContents()
        pb.setData(tiff, forType: .tiff)

        let composer = ComposerViewController(mode: .newMessage(onSend: { _, _ in true }), actions: RVActions(), drafts: nil)
        composer.pasteDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("relay-review-a-paste", isDirectory: true)
        _ = composer.view
        let t0 = ProcessInfo.processInfo.systemUptime
        composer.paste(from: pb)
        let ms = (ProcessInfo.processInfo.systemUptime - t0) * 1000
        print(String(format: "REVIEW paste(from:) of a %.0f MB TIFF held main for %.1f ms", Double(tiff.count) / 1e6, ms))
        XCTAssertLessThan(ms, 100, "paste of image data blocked main for \(Int(ms)) ms")
    }
}

/// Stderr of this process while `body` runs (AppKit writes its internal "!!!"
/// TextKit errors there).
@MainActor
func rvCaptureStderr(_ body: () async -> Void) async -> String {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("relay-rv-stderr-\(UUID().uuidString).log")
    fflush(stderr)
    let saved = dup(2)
    let fd = open(url.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
    dup2(fd, 2)
    close(fd)
    await body()
    fflush(stderr)
    dup2(saved, 2)
    close(saved)
    defer { try? FileManager.default.removeItem(at: url) }
    return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
}

/// Review A #2: mixed-script text (Arabic + combining marks) made the composer's
/// non-contiguous TextKit 1 layout log AppKit's guarded "!!! _NSLayoutTreeSet
/// OutsideDrawsUponLineFragmentAtGlyphIndex invalid glyph index", from ~230
/// chars at 500–600 pt widths (it depends on where lines wrap). The composer
/// lays out contiguously below 1,000 chars; this types up to 1,000 at several
/// widths, resizes, ⌘A and clears, and must log nothing.
final class ComposeReviewTextKitTests: XCTestCase {
    static let pieces = ["Hello ", "there, ", "this is ", "a lab ", "message ", "😀 ", "👍🏽 ", "👨‍👩‍👧‍👦 ", "مرحبا ",
                         "كيف حالك ", "日本語の ", "テキスト ", "\n", "ok ", "sounds good ", "see you ", "at the park ",
                         "\n", "e\u{301} ", "Z̷a̸l̵g̶o ", "1234 ", "https://example.com/path "]

    @MainActor
    static func runCompose(chars count: Int, resizes: Int, width: CGFloat = 640, seed: UInt64 = 4) async {
        let conv = Conversation(id: "c-tk", seq: 1, isGroup: false, protocol: "rcs", participants: [rvMe, rvAnn])
        let composer = ComposerViewController(mode: .conversation(conv), actions: RVActions(), drafts: RVDrafts())
        let w = OffscreenWindow(size: NSSize(width: width, height: 420))
        composer.view.frame = NSRect(x: 0, y: 0, width: width, height: 200)
        composer.view.autoresizingMask = [.width]
        w.contentView?.addSubview(composer.view)
        w.showOffscreen()
        defer { w.orderOut(nil) }
        let tv = composer.textView
        var out: [Character] = []
        var i = 0
        while out.count < count { out.append(contentsOf: pieces[i % pieces.count]); i += 5 }
        let chars = Array(out.prefix(count))
        var rng = SplitMix64(seed: seed)
        var k = 0
        var chunks = 0
        while k < chars.count {
            let n = Int.random(in: 1...24, using: &rng)
            tv.insertText(String(chars[k..<min(chars.count, k + n)]), replacementRange: tv.selectedRange())
            k += n
            chunks += 1
            if chunks % 2 == 0 { try? await Task.sleep(nanoseconds: 4_000_000) }
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
        let widths: [CGFloat] = [520, 760, 420, 900, 640]
        for r in 0..<resizes {
            w.resize(to: NSSize(width: widths[r % widths.count], height: 420))
            tv.insertText(r % 5 == 0 ? "\n" : "more text 😀 ", replacementRange: tv.selectedRange())
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
        w.displayIfNeeded()
        tv.selectAll(nil)
        w.displayIfNeeded()
        tv.insertText("", replacementRange: tv.selectedRange())
        try? await Task.sleep(nanoseconds: 100_000_000)
        w.displayIfNeeded()
        try? await Task.sleep(nanoseconds: 100_000_000)
    }

    @MainActor
    func testMixedDraftResizeSelectAllLogsNoTextKitError() async {
        let log = await rvCaptureStderr {
            for (i, width) in ([500, 600, 760] as [CGFloat]).enumerated() {
                await Self.runCompose(chars: 900, resizes: 3 + i * 3, width: width, seed: UInt64(i + 1))
            }
        }
        XCTAssertFalse(log.contains("!!!"), "AppKit TextKit error:\n\(log.prefix(600))")
    }
}
