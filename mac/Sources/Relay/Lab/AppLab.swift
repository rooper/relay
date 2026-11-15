import AppKit
import RelayCore
import RelayLab
import RelayUI
import SwiftUI

/// App-level lab mode: `RELAY_LAB=<names|all> RELAY_LAB_OUT=<dir>` runs the
/// scenarios below inside the real app (AppController, main window, feeds,
/// sync engine) against the dev hub named in `$RELAY_DEV_DIR/config.json`,
/// under RelayLab's StallMonitor, CPU-idle check and crash-on-exception.
///
/// Only dev builds with RELAY_DEV_DIR may run it. The process uses the
/// `.prohibited` activation policy, the window is an OffscreenWindow (never
/// key, never on screen), and alerts, sheets, notifications, Quick Look and
/// the pasteboard are recorded or private.
@MainActor
enum AppLab {
    static func run(names: String, out: String?) -> Never {
        guard DevEnv.isDevBuild, let dev = DevEnv.dir else {
            FileHandle.standardError.write(Data("RELAY_LAB needs a development build with RELAY_DEV_DIR set.\n".utf8))
            exit(2)
        }
        let hub = try? ConfigStore.load().get().config.hubURL
        if let problem = DevEnv.safetyProblem(hubURL: hub) {
            FileHandle.standardError.write(Data("\(problem)\n".utf8))
            exit(2)
        }
        let outDir = (out?.isEmpty == false ? out : nil) ?? dev.appendingPathComponent("app-lab").path
        var args = [CommandLine.arguments.first ?? "Relay Dev"]
        args += names == "all" ? ["--all"] : ["--scenario", names]
        args += ["--out", outDir]
        LabRunner.main(AppScenarios.all, arguments: args, warmUp: { await warmUp() })
    }

    /// The process's one-time launch cost (GRDB and SQLite setup, the first
    /// menu bar, toolbar, split view, search field, thread drawing, the first
    /// SwiftUI hosting view), paid
    /// once outside the measurements, the way RelayLab warms up AppKit: a
    /// throwaway app instance with no hub and an empty store, opened and closed.
    static func warmUp() async {
        await ThreadViewController.prewarm()
        AppLabSession.removeStore("warmup")
        let window = OffscreenWindow(size: NSSize(width: 1100, height: 720), title: "warm-up")
        let env = AppEnvironment(storePath: AppLabSession.storePath("warmup"), defaults: AppLabSession.labDefaults,
                                 loadConfig: { .failure(.missing) },
                                 contacts: AppLabSession.fakeContacts(name: "warmup", signedIn: false),
                                 isActive: { false }, lab: AppLabRecorder())
        guard let app = try? AppController(env: env) else { return }
        await MainWindowController.turn()
        _ = MainMenu(app: app)
        await MainWindowController.turn()
        await app.attachWindow(window, autosave: false)
        window.showOffscreen()
        try? await Task.sleep(nanoseconds: 300_000_000)
        app.startNewMessage()
        try? await Task.sleep(nanoseconds: 200_000_000)
        app.cancelNewMessage()
        try? await Task.sleep(nanoseconds: 100_000_000)
        // SwiftUI's first hosting view (Settings, Pairing).
        let settings = NSHostingController(rootView: SettingsView(model: SettingsModel(app: app)))
        settings.view.frame = NSRect(x: 0, y: 0, width: 480, height: 400)
        window.contentView?.addSubview(settings.view)
        try? await Task.sleep(nanoseconds: 200_000_000)
        settings.view.removeFromSuperview()
        app.shutdown()
        try? await Task.sleep(nanoseconds: 200_000_000)
        window.close()
        AppLabSession.removeStore("warmup")
        try? await Task.sleep(nanoseconds: 200_000_000)
    }
}

/// A mutable flag a closure can read (the lab's "is the app active").
@MainActor
final class AppLabFlag {
    var value: Bool
    init(_ value: Bool) { self.value = value }
}

/// One app instance inside a lab scenario: a real AppController on a store
/// in RELAY_DEV_DIR, its main window offscreen, and its menu bar (built, never shown).
@MainActor
final class AppLabSession {
    let app: AppController
    let window: OffscreenWindow
    let recorder: AppLabRecorder
    let menu: MainMenu
    let active: AppLabFlag
    var wc: MainWindowController? { app.windowController }
    var sidebar: SidebarViewController? { wc?.sidebar }
    var content: ContentViewController? { wc?.content }
    var pane: ConversationPane? { content?.conversationPane }

    static let defaultsSuite = "\(DevEnv.appIdentifier).lab"

    static var labDefaults: UserDefaults { UserDefaults(suiteName: defaultsSuite) ?? .standard }

    static func storePath(_ name: String) -> String {
        (DevEnv.dir ?? FileManager.default.temporaryDirectory).appendingPathComponent("lab-\(name).sqlite").path
    }

    /// Deletes a lab store (and its WAL files) so the next session starts empty.
    static func removeStore(_ name: String) {
        let p = storePath(name)
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: p + suffix) }
    }

    /// Forgets the lab's preferences (last conversation, drafts).
    static func resetDefaults() {
        labDefaults.removePersistentDomain(forName: defaultsSuite)
    }

    /// A Google Contacts service on the in-memory fake (no network, no browser, no Keychain).
    /// `configured: false` is a build without an OAuth client (like every dev build).
    static func fakeContacts(name: String, signedIn: Bool, configured: Bool = true,
                             seed: (GoogleContactsFakeTransport) -> Void = { _ in }) -> GoogleContactsService {
        let fake = GoogleContactsFakeTransport(email: "lab@example.com")
        seed(fake)
        let cache = (DevEnv.dir ?? FileManager.default.temporaryDirectory).appendingPathComponent("lab-contacts-\(name).json")
        try? FileManager.default.removeItem(at: cache)
        let config = GoogleOAuthConfig(clientId: "lab-client.apps.googleusercontent.com", clientSecret: "lab-secret")
        let result: Result<GoogleOAuthConfig, GoogleContactsError> = configured ? .success(config)
            : .failure(GoogleContactsError(kind: .notConfigured, message: GoogleOAuthConfig.notConfiguredMessage))
        return GoogleContactsService(config: result, transport: fake,
                                     tokenStore: GoogleMemoryTokenStore(signedIn ? fake.signedInTokens() : nil),
                                     cacheURL: cache, opener: GoogleContactsFakeBrowser.opener(.ignore))
    }

    private init(app: AppController, window: OffscreenWindow, recorder: AppLabRecorder, menu: MainMenu, active: AppLabFlag) {
        self.app = app
        self.window = window
        self.recorder = recorder
        self.menu = menu
        self.active = active
    }

    /// Launches an app instance the way AppDelegate does, one step per
    /// main-loop turn, and records how long each step held the main thread.
    static func open(_ lab: LabContext, store: String = "main", contacts: GoogleContactsService? = nil,
                     loadConfig: (() -> Result<ConfigStore.Loaded, ConfigError>)? = nil,
                     size: NSSize = NSSize(width: 1100, height: 720)) async throws -> AppLabSession {
        let recorder = AppLabRecorder()
        let active = AppLabFlag(false)
        let env = AppEnvironment(storePath: storePath(store), defaults: labDefaults,
                                 loadConfig: loadConfig ?? { ConfigStore.load() },
                                 contacts: contacts ?? fakeContacts(name: store, signedIn: false),
                                 isActive: { active.value }, lab: recorder)
        var t = ProcessInfo.processInfo.systemUptime
        func lap(_ what: String) {
            let now = ProcessInfo.processInfo.systemUptime
            lab.metric("launch: \(what)", (now - t) * 1000)
            t = now
        }
        let app = try AppController(env: env)
        lap("controller")
        await lab.pump(0.02)
        t = ProcessInfo.processInfo.systemUptime
        let menu = MainMenu(app: app)
        let window = lab.makeWindow(size: size, title: "Relay Dev")
        lap("menu + window")
        await lab.pump(0.02)
        t = ProcessInfo.processInfo.systemUptime
        await app.attachWindow(window, autosave: false) { step in lap("window: \(step)") }
        await lab.pump(0.02)
        t = ProcessInfo.processInfo.systemUptime
        window.showOffscreen()
        lap("show window")
        env.contacts.start()
        return AppLabSession(app: app, window: window, recorder: recorder, menu: menu, active: active)
    }

    func close() {
        app.shutdown()
        window.orderOut(nil)
    }

    // MARK: Waiting

    /// Lets the run loop turn until `condition` holds; records a failure on timeout.
    @discardableResult
    static func until(_ lab: LabContext, _ timeout: Double, _ what: String, _ condition: () -> Bool) async -> Bool {
        let end = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < end {
            if condition() { return true }
            await lab.pump(0.02)
        }
        if condition() { return true }
        lab.expect(false, "timed out after \(timeout) s waiting for \(what)")
        return false
    }

    /// The first full sync with the dev hub is done (or the local store caught up).
    @discardableResult
    func waitForSync(_ lab: LabContext, minConversations: Int = 1_500, timeout: Double = 240) async -> Bool {
        await Self.until(lab, timeout, "the sync with the dev hub (≥ \(minConversations) conversations)") {
            app.engine?.lastSyncedAt != nil && app.inboxFeed.current.inbox.count >= minConversations
                && sidebar?.isSettled == true
        }
    }

    /// The open thread has applied a snapshot and has no layout pending.
    @discardableResult
    func waitForThread(_ lab: LabContext, _ id: String, timeout: Double = 10) async -> Bool {
        await Self.until(lab, timeout, "thread \(id) on screen") {
            guard let p = pane, p.conversationId == id else { return false }
            let d = p.thread.debugState
            return d.appliedGeneration > 0 && !d.layoutPending
        }
    }

    func waitForSidebar(_ lab: LabContext, timeout: Double = 10) async {
        await Self.until(lab, timeout, "the sidebar to settle") { sidebar?.isSettled == true }
    }

    /// Clicks a row the way the sidebar does (its selection, then the action).
    func click(_ id: String) {
        sidebar?.setSelection(id)
        app.select(conversationId: id)
    }

    func row(_ id: String) -> ConversationRow? {
        let s = app.inboxFeed.current
        return s.inbox.first { $0.id == id } ?? s.archive.first { $0.id == id }
    }

    /// Types into a text field through its field editor, like the keyboard.
    static func type(_ text: String, into field: NSTextField, _ lab: LabContext, perChar: Double = 0.04) async {
        guard let window = field.window else { return lab.expect(false, "type: the field has no window") }
        if field.currentEditor() == nil { window.makeFirstResponder(field) }
        guard let editor = field.currentEditor() as? NSTextView else { return lab.expect(false, "type: no field editor") }
        for ch in text {
            editor.insertText(String(ch), replacementRange: editor.selectedRange())
            await lab.pump(perChar)
        }
    }

    static func find<T: NSView>(_ type: T.Type, in root: NSView, where pred: (T) -> Bool = { _ in true }) -> T? {
        if let t = root as? T, pred(t) { return t }
        for s in root.subviews {
            if let f = find(type, in: s, where: pred) { return f }
        }
        return nil
    }
}
