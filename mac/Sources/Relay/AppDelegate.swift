import AppKit
import Network
import RelayCore
import RelayUI

/// Launch, activation and reopen. Closing the window keeps the app running
/// (notifications still arrive); a Dock click brings the window back.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) var controller: AppController?
    private var mainMenu: MainMenu?
    private let updates = AppUpdates()
    private let network = NWPathMonitor()
    private var lastPath: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Dev builds without RELAY_DEV_DIR, or pointed at a non-loopback hub, never start.
        let hubURL = try? ConfigStore.load().get().config.hubURL
        if let problem = DevEnv.safetyProblem(hubURL: hubURL) {
            refuse(problem)
            return
        }
        Task { await ThreadViewController.prewarm() }
        Task { await launch() }
    }

    /// One step per main-loop turn: the controller, the menu bar, the window's
    /// contents, then the window comes on screen.
    private func launch() async {
        if !DevEnv.isDevBuild, DevEnv.dir == nil {
            do { try SupportFiles.adoptBundled() } catch {
                Incidents.shared.report("Couldn't keep the built-in config", error.localizedDescription)
            }
            // Before the UI, so a crash at launch still gets reported.
            if case .success(let c) = ConfigStore.load() { Incidents.shared.connect(APIClient(config: c.config)) }
            Task.detached(priority: .utility) { CrashReports.reportNew() }
        }
        await updates.beforeLaunch()
        let env = AppEnvironment.live()
        let app: AppController
        do {
            app = try AppController(env: env)
        } catch {
            refuse("Relay couldn't start: \(error.localizedDescription)")
            return
        }
        controller = app
        await MainWindowController.turn()
        let menu = MainMenu(app: app)
        mainMenu = menu
        NSApp.mainMenu = menu.menu
        app.notifier.setUp()
        await MainWindowController.turn()
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: MainWindowController.defaultSize),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        await app.attachWindow(window, autosave: true)
        HangWatchdog.start()
        env.contacts.start()
        if !AppUpdates.takeWindowWasClosed() { app.showMainWindow() }
        updates.start(app)
        watchConnectivity()
        if app.configError != nil { app.openSettings() }
    }

    /// Reconnects at once after sleep and when the network path changes.
    private func watchConnectivity() {
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.controller?.engine?.reconnectNow() }
        }
        network.pathUpdateHandler = { [weak self] path in
            let now = "\(path.status) \(path.availableInterfaces.map(\.name)) \(path.gateways)"
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, now != self.lastPath else { return }
                    let first = self.lastPath == nil
                    self.lastPath = now
                    if !first, path.status == .satisfied { self.controller?.engine?.reconnectNow() }
                }
            }
        }
        network.start(queue: .global(qos: .utility))
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard let app = controller else { return }
        if let sel = app.selectedConversationId { app.markReadIfNeeded(conversationId: sel) }
        app.contacts.syncIfStale()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { controller?.showMainWindow() }
        return true
    }

    /// Keep running with the window closed so notifications still arrive.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        controller?.drafts.flush()
        AppUpdates.survived()
    }

    /// Shows why this copy can't run, then quits.
    private func refuse(_ problem: String) {
        FileHandle.standardError.write(Data("Relay: \(problem)\n".utf8))
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Relay can't start"
        alert.informativeText = problem
        alert.alertStyle = .critical
        alert.addButton(withTitle: "Quit")
        alert.runModal()
        NSApp.terminate(nil)
    }
}
