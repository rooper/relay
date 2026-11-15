import AppKit
import RelayCore
import RelayLab
@testable import RelayUI
import XCTest

/// The Add to Contacts sheet and the settings model against the fake Google
/// transport (no network, memory token store, fake browser).
@MainActor
final class ContactsSheetTests: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("relay-contacts-ui-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func service(_ fake: GoogleContactsFakeTransport, signedIn: Bool, configured: Bool = true) -> GoogleContactsService {
        let cfg: Result<GoogleOAuthConfig, GoogleContactsError> = configured
            ? .success(GoogleOAuthConfig(clientId: "id", clientSecret: "secret"))
            : .failure(GoogleContactsError(kind: .notConfigured, message: GoogleOAuthConfig.notConfiguredMessage))
        return GoogleContactsService(config: cfg, transport: fake,
                                     tokenStore: GoogleMemoryTokenStore(signedIn ? fake.signedInTokens() : nil),
                                     cacheURL: dir.appendingPathComponent("gc-\(UUID().uuidString).json"),
                                     opener: GoogleContactsFakeBrowser.opener(.ignore))
    }

    private func waitFor(_ what: String, timeout: TimeInterval = 5, _ cond: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > end { return XCTFail("timed out waiting for \(what)") }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func find<T: NSView>(_ type: T.Type, in root: NSView, where pred: (T) -> Bool = { _ in true }) -> T? {
        if let t = root as? T, pred(t) { return t }
        for s in root.subviews {
            if let f = find(type, in: s, where: pred) { return f }
        }
        return nil
    }

    private func button(_ title: String, in root: NSView) -> NSButton? {
        find(NSButton.self, in: root) { !($0 is NSPopUpButton) && $0.title == title }
    }

    private func field(_ placeholder: String, in root: NSView) -> NSTextField? {
        find(NSTextField.self, in: root) { $0.placeholderString == placeholder }
    }

    private func visibleText(_ s: String, in root: NSView) -> Bool {
        find(NSTextField.self, in: root) { !$0.isHidden && $0.stringValue.contains(s) } != nil
    }

    private func type(_ text: String, into f: NSTextField, _ vc: ContactsAddContactViewController) {
        f.stringValue = text
        vc.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: f))
    }

    func testNameSplitting() {
        XCTAssertTrue(ContactsAddContactViewController.split("Ann Fake") == ("Ann", "Fake"))
        XCTAssertTrue(ContactsAddContactViewController.split("  Ann  van Fake ") == ("Ann", "van Fake"))
        XCTAssertTrue(ContactsAddContactViewController.split("Cher") == ("Cher", ""))
        XCTAssertTrue(ContactsAddContactViewController.split("(555) 010-0001") == ("", ""), "numbers aren't names")
        XCTAssertTrue(ContactsAddContactViewController.split("") == ("", ""))
    }

    func testNotConfiguredSaysSoAndCantConnect() {
        let svc = service(GoogleContactsFakeTransport(), signedIn: false, configured: false)
        let vc = ContactsAddContactViewController(number: "(555) 010-0001", suggestedName: "", service: svc)
        _ = vc.view
        XCTAssertEqual(vc.mode, .connect)
        XCTAssertTrue(visibleText("Google Contacts isn't set up in this build (no OAuth client).", in: vc.view))
        XCTAssertEqual(button("Connect Google Contacts…", in: vc.view)?.isEnabled, false)
        XCTAssertGreaterThan(vc.preferredContentSize.height, 100)
        XCTAssertEqual(vc.preferredContentSize.width, 460)
    }

    func testSignedOutConnectStartsSignIn() async {
        let svc = service(GoogleContactsFakeTransport(), signedIn: false)
        let vc = ContactsAddContactViewController(number: "5550100001", suggestedName: "", service: svc)
        _ = vc.view
        XCTAssertEqual(vc.mode, .connect)
        guard let connect = button("Connect Google Contacts…", in: vc.view) else { return XCTFail("no Connect button") }
        XCTAssertEqual(connect.keyEquivalent, "\r")
        XCTAssertEqual(button("Cancel", in: vc.view)?.keyEquivalent, "\u{1b}")
        connect.performClick(nil)
        XCTAssertEqual(svc.current.state, .signingIn)
        await waitFor("signing-in render") { self.button("Cancel Sign-In", in: vc.view) != nil }
        button("Cancel Sign-In", in: vc.view)?.performClick(nil)
        XCTAssertEqual(svc.current.state, .signedOut)
    }

    func testFormValidationDuplicateAndSave() async throws {
        let fake = GoogleContactsFakeTransport()
        fake.addContact(given: "Avery", family: "Existing", number: "(555) 010-0555")
        let svc = service(fake, signedIn: true)
        svc.start()
        await waitFor("sync") { svc.current.count == 1 && !svc.current.syncing }
        let vc = ContactsAddContactViewController(number: "(555) 010-0777", suggestedName: "Jordan Labtest", service: svc)
        final class Box { var result: [GoogleContact?] = [] }
        let box = Box()
        vc.onFinish = { box.result.append($0) }
        _ = vc.view
        XCTAssertEqual(vc.mode, .newContact)
        guard let save = button("Save", in: vc.view), let number = field("Phone", in: vc.view),
              let first = field("First name", in: vc.view), let last = field("Last name", in: vc.view) else {
            return XCTFail("form controls missing")
        }
        XCTAssertEqual(first.stringValue, "Jordan")
        XCTAssertEqual(last.stringValue, "Labtest")
        XCTAssertEqual(save.keyEquivalent, "\r", "Return saves")
        XCTAssertEqual(button("Cancel", in: vc.view)?.keyEquivalent, "\u{1b}", "Esc cancels")
        XCTAssertTrue(save.isEnabled)
        XCTAssertFalse(visibleText("Already in your contacts", in: vc.view))

        type("+1 555 010 0555", into: number, vc)
        XCTAssertTrue(visibleText("Already in your contacts as Avery Existing.", in: vc.view))
        type("", into: first, vc)
        type("", into: last, vc)
        XCTAssertFalse(save.isEnabled, "needs a name or company")
        type("12", into: number, vc)
        type("Jordan", into: first, vc)
        XCTAssertFalse(save.isEnabled, "needs a real number")
        type("(555) 010-0777", into: number, vc)
        XCTAssertTrue(save.isEnabled)

        save.performClick(nil)
        XCTAssertTrue(vc.isSaving)
        await waitFor("saved") { !box.result.isEmpty }
        let saved = try XCTUnwrap(box.result.first ?? nil)
        XCTAssertEqual(saved.givenName, "Jordan")
        XCTAssertEqual(svc.contact(forNumber: "5550100777")?.resourceName, saved.resourceName, "known right away")
    }

    func testSaveErrorIsShownInlineWithGoogleText() async {
        let fake = GoogleContactsFakeTransport()
        let svc = service(fake, signedIn: true)
        svc.start()
        await waitFor("sync") { svc.current.lastSyncedAt != nil && !svc.current.syncing }
        fake.failCreates(status: 403, googleStatus: "PERMISSION_DENIED", message: "The caller does not have permission")
        let vc = ContactsAddContactViewController(number: "(555) 010-0777", suggestedName: "Jordan", service: svc)
        var finished = false
        vc.onFinish = { _ in finished = true }
        _ = vc.view
        button("Save", in: vc.view)?.performClick(nil)
        await waitFor("error") { !vc.isSaving && self.visibleText("The caller does not have permission", in: vc.view) }
        XCTAssertTrue(visibleText("Couldn't save to Google Contacts: The caller does not have permission (HTTP 403)", in: vc.view))
        XCTAssertFalse(finished, "stays open")
        XCTAssertNil(svc.current.error, "not a lasting service error")
    }

    func testAddToExistingSearchAndAdd() async throws {
        let fake = GoogleContactsFakeTransport()
        fake.seed(count: 300)
        let target = fake.addContact(given: "Quorra", family: "Unique", number: "(555) 010-0555")
        let svc = service(fake, signedIn: true)
        svc.start()
        await waitFor("sync") { svc.current.count == 301 && !svc.current.syncing }
        let vc = ContactsAddContactViewController(number: "(555) 010-0888", suggestedName: "", service: svc)
        final class Box { var result: [GoogleContact?] = [] }
        let box = Box()
        vc.onFinish = { box.result.append($0) }
        _ = vc.view
        button("Add to Existing Contact…", in: vc.view)?.performClick(nil)
        XCTAssertEqual(vc.mode, .existing)
        await waitFor("full list") { vc.resultCount == 301 }
        guard let search = find(NSSearchField.self, in: vc.view), let add = button("Add", in: vc.view) else {
            return XCTFail("existing controls missing")
        }
        XCTAssertFalse(add.isEnabled, "nothing picked yet")
        type("quorra", into: search, vc)
        await waitFor("search") { vc.appliedQuery == "quorra" }
        XCTAssertEqual(vc.resultCount, 1)
        XCTAssertTrue(add.isEnabled, "first hit is picked")
        type("zzz-nobody", into: search, vc)
        await waitFor("no results") { vc.appliedQuery == "zzz-nobody" }
        XCTAssertEqual(vc.resultCount, 0)
        XCTAssertTrue(visibleText("No contacts match", in: vc.view))
        type("quorra", into: search, vc)
        await waitFor("search again") { vc.appliedQuery == "quorra" && vc.resultCount == 1 }
        add.performClick(nil)
        await waitFor("added") { !box.result.isEmpty }
        let updated = try XCTUnwrap(box.result.first ?? nil)
        XCTAssertEqual(updated.resourceName, target.resourceName)
        XCTAssertEqual(updated.phones.count, 2)
        XCTAssertEqual(svc.contact(forNumber: "5550100888")?.resourceName, target.resourceName)
    }

    func testExistingContactWithTheNumberCantBeAddedAgain() async {
        let fake = GoogleContactsFakeTransport()
        fake.addContact(given: "Quorra", family: "Unique", number: "(555) 010-0555")
        let svc = service(fake, signedIn: true)
        svc.start()
        await waitFor("sync") { svc.current.count == 1 && !svc.current.syncing }
        let vc = ContactsAddContactViewController(number: "555-010-0555", suggestedName: "", service: svc)
        _ = vc.view
        vc.showExisting()
        guard let search = find(NSSearchField.self, in: vc.view) else { return XCTFail("no search field") }
        type("quorra", into: search, vc)
        await waitFor("search") { vc.appliedQuery == "quorra" && vc.resultCount == 1 }
        XCTAssertEqual(button("Add", in: vc.view)?.isEnabled, false)
        XCTAssertTrue(visibleText("Quorra Unique already has this number.", in: vc.view))
    }

    func testCancelReportsNil() {
        let svc = service(GoogleContactsFakeTransport(), signedIn: false)
        let vc = ContactsAddContactViewController(number: "5550100001", suggestedName: "", service: svc)
        var results: [GoogleContact?] = []
        vc.onFinish = { results.append($0) }
        _ = vc.view
        button("Cancel", in: vc.view)?.performClick(nil)
        button("Cancel", in: vc.view)?.performClick(nil)
        XCTAssertEqual(results.count, 1, "reported once")
        XCTAssertNil(results.first ?? nil)
    }

    func testSettingsModelFollowsService() async {
        let fake = GoogleContactsFakeTransport(email: "set@example.com")
        fake.seed(count: 12)
        let svc = service(fake, signedIn: true)
        let model = ContactsSettingsModel(service: svc)
        XCTAssertEqual(model.snapshot.state, .signedOut)
        svc.start()
        await waitFor("connected") { model.snapshot.state == .connected(email: "set@example.com") && model.snapshot.count == 12 }
        let vc = ContactsSettingsViewController(service: svc)
        XCTAssertGreaterThan(vc.view.fittingSize.height, 0)
        svc.signOut()
        await waitFor("signed out") { model.snapshot.state == .signedOut && model.snapshot.count == 0 }
    }
}
