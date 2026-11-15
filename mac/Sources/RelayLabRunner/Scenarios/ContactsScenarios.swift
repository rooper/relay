import AppKit
import RelayCore
import RelayLab
import RelayUI
import SwiftUI

/// Google Contacts sheet, search and sync under the
/// StallMonitor. The service runs on `GoogleContactsFakeTransport` (no
/// network), a memory token store and a fake browser that only talks to the
/// sign-in listener on 127.0.0.1. Synthetic contacts only.
@MainActor
enum ContactsScenarios {
    static var all: [any LabScenario] { [ContactsSheetScenario(), ContactsSearchScenario(), ContactsSyncScenario()] }
}

@MainActor
enum ContactsFakes {
    static let config = GoogleOAuthConfig(clientId: "lab-client.apps.googleusercontent.com", clientSecret: "lab-secret")

    static func service(_ lab: LabContext, _ name: String, fake: GoogleContactsFakeTransport, signedIn: Bool,
                        configured: Bool = true, browser: GoogleContactsFakeBrowser.Behavior = .ignore,
                        browserDelay: TimeInterval = 0.05) -> GoogleContactsService {
        let dir = lab.outDir.appendingPathComponent("contacts-cache", isDirectory: true)
        let cache = dir.appendingPathComponent("\(name).json")
        try? FileManager.default.removeItem(at: cache)
        let cfg: Result<GoogleOAuthConfig, GoogleContactsError> = configured
            ? .success(config)
            : .failure(GoogleContactsError(kind: .notConfigured, message: GoogleOAuthConfig.notConfiguredMessage))
        return GoogleContactsService(config: cfg, transport: fake,
                                     tokenStore: GoogleMemoryTokenStore(signedIn ? fake.signedInTokens() : nil),
                                     cacheURL: cache,
                                     opener: GoogleContactsFakeBrowser.opener(browser, after: browserDelay))
    }

    /// Hosts `vc.view` under the title bar of an offscreen window sized to
    /// fit. Window creation, view loading and the first display each get
    /// their own run-loop turn, as they would in the app.
    static func host(_ vc: NSViewController, _ lab: LabContext, appearance: NSAppearance.Name, title: String) async -> OffscreenWindow {
        let w = lab.makeWindow(size: NSSize(width: 520, height: 400), title: title)
        w.appearance = NSAppearance(named: appearance)
        await lab.pump(0.03)
        var t0 = ProcessInfo.processInfo.systemUptime
        let v = vc.view
        let load = (ProcessInfo.processInfo.systemUptime - t0) * 1000
        v.autoresizingMask = []
        w.contentView?.addSubview(v)
        await lab.pump(0.03)
        t0 = ProcessInfo.processInfo.systemUptime
        w.showOffscreen()
        let show = (ProcessInfo.processInfo.systemUptime - t0) * 1000
        await lab.pump(0.05)
        t0 = ProcessInfo.processInfo.systemUptime
        fit(w, vc)
        let fitMs = (ProcessInfo.processInfo.systemUptime - t0) * 1000
        await lab.pump(0.05)
        lab.note(String(format: "host %@: view load %.0f ms, show %.0f ms, fit %.0f ms", title, load, show, fitMs))
        return w
    }

    /// Synthetic contacts are generated off the main thread (setup isn't UI work).
    static func seeded(_ count: Int, email: String = "lab@example.com") async -> GoogleContactsFakeTransport {
        await Task.detached {
            let fake = GoogleContactsFakeTransport(email: email)
            fake.seed(count: count)
            return fake
        }.value
    }

    /// Sizes the window to the hosted view: the sheet's `preferredContentSize`
    /// (what a sheet window follows), else the fitting size (SwiftUI settings).
    /// The view sits right under the title bar.
    static func fit(_ w: OffscreenWindow, _ vc: NSViewController) {
        var size = vc.preferredContentSize
        if size.width <= 0 || size.height <= 0 {
            vc.view.layoutSubtreeIfNeeded()
            size = vc.view.fittingSize
        }
        let titlebar = w.frame.height - w.contentLayoutRect.height
        w.resize(to: NSSize(width: max(size.width, 200), height: size.height + titlebar))
        vc.view.frame = NSRect(origin: .zero, size: size)
    }

    /// Fit, draw, and let the window server catch up before a snapshot.
    static func settle(_ w: OffscreenWindow, _ vc: NSViewController, _ lab: LabContext) async {
        fit(w, vc)
        w.displayIfNeeded()
        await lab.pump(0.15)
    }

    static func find<T: NSView>(_ type: T.Type, in root: NSView, where pred: (T) -> Bool = { _ in true }) -> T? {
        if let t = root as? T, pred(t) { return t }
        for s in root.subviews {
            if let f = find(type, in: s, where: pred) { return f }
        }
        return nil
    }

    static func button(_ title: String, in root: NSView) -> NSButton? {
        find(NSButton.self, in: root) { !($0 is NSPopUpButton) && $0.title == title }
    }

    static func field(placeholder: String, in root: NSView) -> NSTextField? {
        find(NSTextField.self, in: root) { $0.placeholderString == placeholder }
    }

    static func text(_ s: String, in root: NSView) -> Bool {
        find(NSTextField.self, in: root) { !$0.isHidden && $0.stringValue.contains(s) && $0.superview?.isHidden == false } != nil
    }

    /// Types through the field editor, like the keyboard (fires controlTextDidChange).
    static func type(_ text: String, into field: NSTextField, _ lab: LabContext, perChar: Double = 0.03) async {
        guard let window = field.window else { return lab.expect(false, "type: field has no window") }
        if field.currentEditor() == nil { window.makeFirstResponder(field) }
        guard let editor = field.currentEditor() as? NSTextView else { return lab.expect(false, "type: no field editor") }
        for ch in text {
            editor.insertText(String(ch), replacementRange: editor.selectedRange())
            await lab.pump(perChar)
        }
    }

    static func clear(_ field: NSTextField, _ lab: LabContext) {
        guard let window = field.window else { return }
        if field.currentEditor() == nil { window.makeFirstResponder(field) }
        guard let editor = field.currentEditor() as? NSTextView else { return lab.expect(false, "clear: no field editor") }
        editor.selectAll(nil)
        editor.deleteBackward(nil)
    }

    @discardableResult
    static func wait(_ lab: LabContext, _ what: String, timeout: Double = 10, _ cond: @MainActor () -> Bool) async -> Bool {
        let end = ProcessInfo.processInfo.systemUptime + timeout
        while !cond() {
            if ProcessInfo.processInfo.systemUptime > end {
                lab.expect(false, "timed out waiting for \(what)")
                return false
            }
            await lab.pump(0.02)
        }
        return true
    }

    /// One-time framework loading (SwiftUI's first hosting view, the first
    /// popup/search field), each in its own turn before anything is measured,
    /// like LabRunner.warmUp does for tables and text. Launch cost, not a freeze.
    static func warmUp(_ lab: LabContext) async {
        let w = OffscreenWindow(size: NSSize(width: 300, height: 200), title: "warm-up")
        w.showOffscreen()
        await lab.pump(0.1)
        let host = NSHostingView(rootView: Text("warm-up"))
        host.frame = NSRect(x: 0, y: 0, width: 200, height: 40)
        w.contentView?.addSubview(host)
        await lab.pump(0.15)
        let form = NSHostingView(rootView: Form { Section("S") { LabeledContent("a", value: "b") } }.formStyle(.grouped))
        form.frame = NSRect(x: 0, y: 40, width: 300, height: 120)
        w.contentView?.addSubview(form)
        await lab.pump(0.15)
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 100, height: 24), pullsDown: false)
        popup.addItems(withTitles: ["a", "b"])
        w.contentView?.addSubview(popup)
        await lab.pump(0.1)
        let search = NSSearchField(frame: NSRect(x: 0, y: 30, width: 150, height: 22))
        w.contentView?.addSubview(search)
        await lab.pump(0.1)
        w.orderOut(nil)
        w.close()
        await lab.pump(0.1)
    }

}

/// Every sheet and settings state, light and dark, plus save / save-error /
/// add-to-existing flows.
struct ContactsSheetScenario: LabScenario {
    let name = "contacts-sheet"
    var timeout: Double { 240 }

    func run(_ lab: LabContext) async throws {
        lab.step("warm-up")
        await ContactsFakes.warmUp(lab)
        for (appearance, tag) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            await states(lab, appearance, tag)
        }
        await lab.waitForIdle(timeout: 5, "after sheet states")
    }

    @MainActor
    private func states(_ lab: LabContext, _ appearance: NSAppearance.Name, _ tag: String) async {
        let number = "(555) 010-0777"
        var finished: [GoogleContact?] = []

        // Not configured.
        lab.step("not-configured-\(tag)")
        let nc = ContactsFakes.service(lab, "nc-\(tag)", fake: GoogleContactsFakeTransport(), signedIn: false, configured: false)
        nc.start()
        let ncSheet = ContactsAddContactViewController(number: number, suggestedName: "", service: nc)
        let ncWin = await ContactsFakes.host(ncSheet, lab, appearance: appearance, title: "Add to Contacts")
        await lab.pump(0.2)
        lab.expect(ncSheet.mode == .connect, "not configured shows the connect pane")
        lab.expect(ContactsFakes.text("isn't set up in this build", in: ncSheet.view), "not-configured message shown")
        lab.expect(ContactsFakes.button("Connect Google Contacts…", in: ncSheet.view)?.isEnabled == false, "Connect disabled without a client")
        lab.snapshot(ncWin, "not-configured-\(tag)")
        let ncSettings = ContactsSettingsViewController(service: nc)
        let ncSetWin = await ContactsFakes.host(ncSettings, lab, appearance: appearance, title: "Settings")
        await lab.pump(0.3)
        await ContactsFakes.settle(ncSetWin, ncSettings, lab)
        await lab.pump(0.1)
        lab.snapshot(ncSetWin, "settings-not-configured-\(tag)")

        // Signed out → signing in → connected (fake browser approves after 1.5 s) → form.
        lab.step("sign-in-\(tag)")
        let fake = await ContactsFakes.seeded(400)
        let existing = fake.addContact(given: "Avery", family: "Existing", number: "(555) 010-0555", emails: ["avery@example.com"])
        let svc = ContactsFakes.service(lab, "main-\(tag)", fake: fake, signedIn: false, browser: .approve(code: "lab-code"),
                                        browserDelay: 1.5)
        svc.start()
        let sheet = ContactsAddContactViewController(number: number, suggestedName: "Jordan Labtest", service: svc)
        sheet.onFinish = { finished.append($0) }
        let win = await ContactsFakes.host(sheet, lab, appearance: appearance, title: "Add to Contacts")
        let settings = ContactsSettingsViewController(service: svc)
        let setWin = await ContactsFakes.host(settings, lab, appearance: appearance, title: "Settings")
        await ContactsFakes.wait(lab, "signed out") { svc.current.state == .signedOut }
        await lab.pump(0.2)
        await ContactsFakes.settle(setWin, settings, lab)
        lab.snapshot(win, "signed-out-\(tag)")
        lab.snapshot(setWin, "settings-signed-out-\(tag)")
        guard let connect = ContactsFakes.button("Connect Google Contacts…", in: sheet.view) else {
            return lab.expect(false, "no Connect button")
        }
        connect.performClick(nil)
        await ContactsFakes.wait(lab, "signing in") { svc.current.state == .signingIn }
        await lab.pump(0.3)
        await ContactsFakes.settle(win, sheet, lab)
        await ContactsFakes.settle(setWin, settings, lab)
        lab.snapshot(win, "signing-in-\(tag)")
        lab.snapshot(setWin, "settings-signing-in-\(tag)")
        await ContactsFakes.wait(lab, "connected + synced") { svc.current.isConnected && svc.current.count == 401 && !svc.current.syncing }
        await lab.pump(0.3)
        lab.expect(sheet.mode == .newContact, "form after connecting")
        await ContactsFakes.settle(win, sheet, lab)
        await ContactsFakes.settle(setWin, settings, lab)
        lab.snapshot(win, "form-\(tag)")
        lab.snapshot(setWin, "settings-connected-\(tag)")
        lab.expect(ContactsFakes.field(placeholder: "First name", in: sheet.view)?.stringValue == "Jordan", "suggested first name")
        lab.expect(ContactsFakes.field(placeholder: "Last name", in: sheet.view)?.stringValue == "Labtest", "suggested last name")

        // Duplicate notice (a second sheet for a number that's saved already).
        lab.step("duplicate-\(tag)")
        let dupSheet = ContactsAddContactViewController(number: "+1 555 010 0555", suggestedName: "", service: svc)
        let dupWin = await ContactsFakes.host(dupSheet, lab, appearance: appearance, title: "Add to Contacts")
        await lab.pump(0.2)
        await ContactsFakes.settle(dupWin, dupSheet, lab)
        lab.expect(ContactsFakes.text("Already in your contacts as Avery Existing", in: dupSheet.view), "duplicate notice")
        lab.snapshot(dupWin, "duplicate-\(tag)")

        // Save error with Google's text, then saving spinner, then success.
        lab.step("save-error-\(tag)")
        fake.failCreates(status: 429, googleStatus: "RESOURCE_EXHAUSTED",
                         message: "Quota exceeded for quota metric 'Critical write requests' and limit 'Critical write requests per minute per user'.")
        ContactsFakes.button("Save", in: sheet.view)?.performClick(nil)
        await ContactsFakes.wait(lab, "save error") { !sheet.isSaving && ContactsFakes.text("Quota exceeded", in: sheet.view) }
        await ContactsFakes.settle(win, sheet, lab)
        lab.snapshot(win, "save-error-\(tag)")
        lab.expect(finished.isEmpty, "sheet stays open on error")

        lab.step("saving-\(tag)")
        fake.clearCreateFailure()
        fake.latency = 1.0
        if let company = ContactsFakes.field(placeholder: "Company (optional)", in: sheet.view) {
            await ContactsFakes.type("Fixture Labs", into: company, lab, perChar: 0.01)
        }
        ContactsFakes.button("Save", in: sheet.view)?.performClick(nil)
        await ContactsFakes.wait(lab, "saving") { sheet.isSaving }
        await lab.pump(0.2)
        await ContactsFakes.settle(win, sheet, lab)
        lab.snapshot(win, "saving-\(tag)")
        await ContactsFakes.wait(lab, "saved") { !finished.isEmpty }
        fake.latency = 0
        let saved = finished.last ?? nil
        lab.expect(saved?.name == "Jordan Labtest", "saved contact returned: \(saved?.name ?? "nil")")
        lab.expect(svc.contact(forNumber: number)?.name == "Jordan Labtest", "name known right away")
        lab.expect(svc.nameByNumberKey[PhoneNumber.key(number)] == "Jordan Labtest", "nameByNumberKey updated")

        // Add to Existing: list, search, pick, add.
        lab.step("existing-\(tag)")
        let exSheet = ContactsAddContactViewController(number: "(555) 010-0888", suggestedName: "", service: svc)
        var exResult: [GoogleContact?] = []
        exSheet.onFinish = { exResult.append($0) }
        let exWin = await ContactsFakes.host(exSheet, lab, appearance: appearance, title: "Add to Contacts")
        await lab.pump(0.1)
        ContactsFakes.button("Add to Existing Contact…", in: exSheet.view)?.performClick(nil)
        await ContactsFakes.wait(lab, "existing pane") { exSheet.mode == .existing && exSheet.resultCount == svc.current.count }
        await lab.pump(0.2)
        await ContactsFakes.settle(exWin, exSheet, lab)
        lab.snapshot(exWin, "existing-\(tag)")
        if let search = ContactsFakes.find(NSSearchField.self, in: exSheet.view) {
            await ContactsFakes.type("avery ex", into: search, lab)
            await ContactsFakes.wait(lab, "search results") { exSheet.appliedQuery == "avery ex" }
            lab.expect(exSheet.resultCount == 1, "one Avery Existing, got \(exSheet.resultCount)")
            await lab.pump(0.1)
            lab.snapshot(exWin, "existing-search-\(tag)")
            ContactsFakes.clear(search, lab)
            await ContactsFakes.type("zzzz-nobody", into: search, lab, perChar: 0.01)
            await ContactsFakes.wait(lab, "no results") { exSheet.appliedQuery == "zzzz-nobody" }
            lab.expect(ContactsFakes.text("No contacts match", in: exSheet.view), "empty-state text")
            lab.snapshot(exWin, "existing-empty-\(tag)")
            ContactsFakes.clear(search, lab)
            await ContactsFakes.type("avery", into: search, lab, perChar: 0.01)
            await ContactsFakes.wait(lab, "avery results") { exSheet.appliedQuery == "avery" }
        } else {
            lab.expect(false, "no search field")
        }
        fake.conflictNextUpdates(1)   // the add must survive one etag conflict
        ContactsFakes.button("Add", in: exSheet.view)?.performClick(nil)
        await ContactsFakes.wait(lab, "added") { !exResult.isEmpty }
        let updated = exResult.last ?? nil
        lab.expect(updated?.resourceName == existing.resourceName, "added to Avery Existing")
        lab.expect(svc.contact(forNumber: "5550100888")?.resourceName == existing.resourceName, "number indexed right away")
        lab.expect(fake.storedContact(existing.resourceName)?.phones.count == 2, "number saved in the fake Google")

        // Error state (the browser denies access).
        lab.step("sign-in-failed-\(tag)")
        let denied = ContactsFakes.service(lab, "denied-\(tag)", fake: GoogleContactsFakeTransport(), signedIn: false, browser: .deny)
        denied.start()
        let errSheet = ContactsAddContactViewController(number: number, suggestedName: "", service: denied)
        let errWin = await ContactsFakes.host(errSheet, lab, appearance: appearance, title: "Add to Contacts")
        let errSettings = ContactsSettingsViewController(service: denied)
        let errSetWin = await ContactsFakes.host(errSettings, lab, appearance: appearance, title: "Settings")
        await lab.pump(0.1)
        denied.signIn()
        await ContactsFakes.wait(lab, "denied") { denied.current.error != nil }
        lab.expect(denied.current.state == .signedOut, "failed sign-in goes back to signed out")
        await lab.pump(0.3)
        await ContactsFakes.settle(errWin, errSheet, lab)
        await ContactsFakes.settle(errSetWin, errSettings, lab)
        lab.expect(ContactsFakes.text("access_denied", in: errSheet.view), "Google's error text in the sheet")
        lab.snapshot(errWin, "sign-in-failed-\(tag)")
        lab.snapshot(errSetWin, "settings-sign-in-failed-\(tag)")

        // Revoked access (refresh token dead): the error state, with Sign Out.
        lab.step("revoked-\(tag)")
        let revokedFake = GoogleContactsFakeTransport()
        revokedFake.refreshRevoked = true
        let revoked = GoogleContactsService(config: .success(ContactsFakes.config), transport: revokedFake,
                                            tokenStore: GoogleMemoryTokenStore(revokedFake.signedInTokens(expiresIn: 0)),
                                            cacheURL: lab.outDir.appendingPathComponent("contacts-cache/revoked-\(tag).json"),
                                            opener: GoogleContactsFakeBrowser.opener(.ignore))
        revoked.start()
        await ContactsFakes.wait(lab, "revoked error") { if case .error = revoked.current.state { return true }; return false }
        let revSheet = ContactsAddContactViewController(number: number, suggestedName: "", service: revoked)
        let revWin = await ContactsFakes.host(revSheet, lab, appearance: appearance, title: "Add to Contacts")
        let revSettings = ContactsSettingsViewController(service: revoked)
        let revSetWin = await ContactsFakes.host(revSettings, lab, appearance: appearance, title: "Settings")
        await ContactsFakes.settle(revWin, revSheet, lab)
        await ContactsFakes.settle(revSetWin, revSettings, lab)
        lab.expect(ContactsFakes.text("Token has been expired or revoked", in: revSheet.view), "revoked text in the sheet")
        lab.snapshot(revWin, "revoked-\(tag)")
        lab.snapshot(revSetWin, "settings-revoked-\(tag)")
        withExtendedLifetime([revSheet, revSettings] as [NSViewController]) {}
        withExtendedLifetime(revoked) {}

        // Sign out from Settings → revoked, back to signed out.
        lab.step("sign-out-\(tag)")
        svc.signOut()
        await ContactsFakes.wait(lab, "revoked") { fake.revokedTokens.count == 1 }
        lab.expect(svc.current.state == .signedOut && svc.current.count == 0, "signed out and cleared")

        withExtendedLifetime([ncSheet, ncSettings, sheet, settings, dupSheet, exSheet, errSheet, errSettings] as [NSViewController]) {}
        withExtendedLifetime([nc, svc, denied]) {}
    }
}

/// 5,000 cached contacts; 20 queries typed into Add to Existing. No stall.
struct ContactsSearchScenario: LabScenario {
    let name = "contacts-search"
    var timeout: Double { 180 }

    static let queries = ["ann", "fake 1", "zoe", "søren", "555", "(555) 100-01", "example.com", "ben s", "tia",
                          "lab", "x", "qu", "rae dummy", "kai", "nope-nothing", "angel", "mo", "dev", "ersatz", "4321"]

    func run(_ lab: LabContext) async throws {
        lab.step("setup")
        let fake = await ContactsFakes.seeded(5_000)
        let svc = ContactsFakes.service(lab, "search", fake: fake, signedIn: true)
        svc.start()
        await ContactsFakes.wait(lab, "5,000 synced", timeout: 30) { svc.current.count == 5_000 && !svc.current.syncing }
        await lab.pump(0.2)
        lab.step("open-sheet")
        let sheet = ContactsAddContactViewController(number: "(555) 010-0999", suggestedName: "", service: svc)
        let win = await ContactsFakes.host(sheet, lab, appearance: .aqua, title: "Add to Contacts")
        lab.step("show-existing")
        sheet.showExisting()
        await ContactsFakes.wait(lab, "full list") { sheet.mode == .existing && sheet.resultCount == 5_000 }
        await ContactsFakes.settle(win, sheet, lab)
        await lab.waitForIdle(timeout: 5, "before typing")
        guard let search = ContactsFakes.find(NSSearchField.self, in: sheet.view) else {
            return lab.expect(false, "no search field")
        }
        lab.step("typing")
        var totalMs = 0.0
        for q in Self.queries {
            ContactsFakes.clear(search, lab)
            let t0 = ProcessInfo.processInfo.systemUptime
            await ContactsFakes.type(q, into: search, lab, perChar: 0.02)
            await ContactsFakes.wait(lab, "results for \(q)") { sheet.appliedQuery == q }
            totalMs += (ProcessInfo.processInfo.systemUptime - t0) * 1000
            let n = sheet.resultCount
            lab.note("query \"\(q)\": \(n) results")
            if q == "nope-nothing" {
                lab.expect(n == 0, "\"\(q)\" should match nothing, got \(n)")
            } else {
                lab.expect(n > 0, "\"\(q)\" should match something")
            }
        }
        lab.note(String(format: "typed %d queries in %.0f ms", Self.queries.count, totalMs))
        ContactsFakes.clear(search, lab)
        await ContactsFakes.type("søren", into: search, lab)
        await ContactsFakes.wait(lab, "final") { sheet.appliedQuery == "søren" }
        await lab.pump(0.2)
        lab.snapshot(win, "results")
        await lab.waitForIdle(timeout: 5, "after typing")
        withExtendedLifetime(sheet) {}
    }
}

/// A stubbed full sync of 5,000 contacts plus 10 incremental rounds (renames,
/// deletes, additions) while the sheet is open. No stall over 100 ms.
struct ContactsSyncScenario: LabScenario {
    let name = "contacts-sync"
    var timeout: Double { 180 }

    func run(_ lab: LabContext) async throws {
        lab.step("open-sheet")
        let fake = await ContactsFakes.seeded(5_000)
        fake.latency = 0.05
        let svc = ContactsFakes.service(lab, "sync", fake: fake, signedIn: true)
        let sheet = ContactsAddContactViewController(number: "(555) 010-0333", suggestedName: "Sync Watcher", service: svc)
        let win = await ContactsFakes.host(sheet, lab, appearance: .darkAqua, title: "Add to Contacts")
        let form = ContactsAddContactViewController(number: "(555) 888-0001", suggestedName: "", service: svc)
        let formWin = await ContactsFakes.host(form, lab, appearance: .aqua, title: "Add to Contacts")
        await lab.pump(0.1)

        lab.step("full-sync")
        svc.start()
        await ContactsFakes.wait(lab, "connected") { svc.current.isConnected }
        sheet.showExisting()
        await ContactsFakes.wait(lab, "5,000 in the sheet", timeout: 30) { svc.current.count == 5_000 && sheet.resultCount == 5_000 }
        lab.expect(fake.requests(pathContaining: "/connections").count == 5, "5 pages of 1,000")
        await ContactsFakes.settle(win, sheet, lab)
        lab.snapshot(win, "after-full-sync")

        lab.step("incremental")
        let expected = 5_000
        for round in 0..<10 {
            let names = fake.resourceNames
            for k in 0..<50 { fake.rename(names[(round * 97 + k * 31) % names.count], given: "Renamed\(round)", family: "Contact\(k)") }
            for k in 0..<5 { fake.delete(names[(round * 13 + k * 211 + 7) % names.count]) }
            for k in 0..<5 { fake.addContact(given: "Added\(round)", family: "Person\(k)", number: "(555) 888-\(String(format: "%04d", round * 10 + k))") }
            // 5 deleted + 5 added: the count stays at `expected`.
            svc.refresh()
            await ContactsFakes.wait(lab, "round \(round)", timeout: 20) { !svc.current.syncing && svc.current.count == expected }
            await ContactsFakes.wait(lab, "sheet round \(round)") { sheet.resultCount == expected }
            if round == 4, let search = ContactsFakes.find(NSSearchField.self, in: sheet.view) {
                await ContactsFakes.type("renamed", into: search, lab, perChar: 0.02)
                await ContactsFakes.wait(lab, "renamed results") { sheet.appliedQuery == "renamed" }
                lab.expect(sheet.resultCount > 0, "renamed contacts searchable")
                ContactsFakes.clear(search, lab)
            }
        }
        let incremental = fake.requests(pathContaining: "/connections").filter { $0.url.absoluteString.contains("syncToken=") }.count
        lab.expect(incremental == 10, "10 incremental syncs, got \(incremental)")
        lab.expect(svc.contact(forNumber: "(555) 888-0001")?.name == "Added0 Person1", "added contact indexed")
        lab.expect(ContactsFakes.text("Already in your contacts as Added0 Person1", in: form.view), "open form noticed the new duplicate")
        await lab.pump(0.2)
        lab.snapshot(win, "after-incremental")
        await ContactsFakes.settle(formWin, form, lab)
        lab.snapshot(formWin, "form-duplicate-from-sync")
        await lab.waitForIdle(timeout: 5, "after sync")
        withExtendedLifetime([sheet, form]) {}
    }
}
