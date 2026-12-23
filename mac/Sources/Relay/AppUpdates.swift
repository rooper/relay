import AppKit
import RelayCore
import RelayUI

/// Installs updates without getting in the way: when Relay isn't in front, or
/// nobody has touched the Mac for a while. Drafts are kept; the window comes
/// back as it was.
@MainActor
final class AppUpdates {
    static let idle: TimeInterval = 5 * 60
    private static let launchesKey = "launchesNotSurvived"
    private static let hiddenKey = "relaunchWindowClosed"
    private static let survival: TimeInterval = 60

    private let updater: Updater?
    private weak var app: AppController?
    private var ready: URL?
    private var lastFailure: String?
    private var offlineChecks = 0

    init() { updater = Updater() }

    /// Before anything else at launch. If the last launches died young, a fix
    /// may already be out: get it before running into the same crash.
    func beforeLaunch() async {
        guard let updater else { return }
        let d = UserDefaults.standard
        let died = d.integer(forKey: Self.launchesKey)
        d.set(died + 1, forKey: Self.launchesKey)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.survival) { Self.survived() }
        guard died >= 2 else { return }
        if let new = try? await updater.prepare() { install(new) }
    }

    static func survived() { UserDefaults.standard.set(0, forKey: launchesKey) }

    /// True once after an update that was installed with the window closed.
    static func takeWindowWasClosed() -> Bool {
        let d = UserDefaults.standard
        defer { d.removeObject(forKey: hiddenKey) }
        return d.bool(forKey: hiddenKey)
    }

    func start(_ app: AppController) {
        self.app = app
        guard updater != nil else { return }
        Task { [weak self] in
            while let self {
                await self.check()
                try? await Task.sleep(for: .seconds(Updater.interval))
            }
        }
        Task { [weak self] in
            while let self {
                if let new = self.ready, self.goodMoment { self.install(new) }
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    private func check() async {
        guard let updater, ready == nil else { return }
        do {
            ready = try await updater.prepare()
            lastFailure = nil
            offlineChecks = 0
        } catch let error as URLError {
            // Offline: a later check gets it. Hours of this is a firewall or a wrong URL.
            offlineChecks += 1
            if offlineChecks == 12 { Incidents.shared.report("Can't check for updates", error.localizedDescription) }
        } catch {
            if error.localizedDescription != lastFailure { Incidents.shared.report("Update failed", error.localizedDescription) }
            lastFailure = error.localizedDescription
        }
    }

    private var goodMoment: Bool {
        guard let app else { return false }
        let any = CGEventType(rawValue: ~0)!
        let away = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any) > Self.idle
        guard !NSApp.isActive || away else { return false }
        return app.windowController?.window?.attachedSheet == nil && !app.composing && !ComposeStagingStore.shared.hasFiles
    }

    private func install(_ new: URL) {
        guard let updater else { return }
        do {
            try updater.install(new)
            UserDefaults.standard.set(app.map { $0.windowController?.window?.isVisible != true } ?? false, forKey: Self.hiddenKey)
            try updater.relaunchAfterQuit()
            NSApp.terminate(nil)
        } catch {
            ready = nil
            Incidents.shared.report("Installing an update failed", error.localizedDescription)
        }
    }
}
