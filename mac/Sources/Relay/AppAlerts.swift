import AppKit
import RelayCore

/// Action errors and confirmations as sheets on the main window (v1 showed
/// them as SwiftUI alerts on the window). One sheet at a time: later ones
/// wait their turn; an error identical to one already waiting isn't queued
/// twice. While the window is closed they wait until it's shown again, so
/// nothing is lost and nothing jumps in front of other apps. Lab runs record
/// them instead (no modal UI ever appears).
@MainActor
final class AppAlerts {
    private enum Item: Equatable {
        case error(String)
        case confirm(title: String, message: String, actionTitle: String, id: UUID)
    }

    weak var window: NSWindow?
    private let lab: AppLabRecorder?
    private var queue: [Item] = []
    private var actions: [UUID: () -> Void] = [:]
    private var showing = false

    init(lab: AppLabRecorder?) {
        self.lab = lab
    }

    /// The error text for tests and the lab, oldest first (not yet dismissed).
    var pendingErrors: [String] {
        queue.compactMap { if case .error(let s) = $0 { return s } else { return nil } }
    }

    /// A failed action: shown like `notice`, and also an incident, as the place and the error's code: `message` can name
    /// a person or a file someone sent.
    func error(_ message: String, cause: Error? = nil, function: String = #function) {
        Incidents.shared.report("Error shown in \(function)", cause.map(Incidents.code) ?? "")
        notice(message)
    }

    /// v1 `actionError`: an alert titled "Relay" with the message and OK. On
    /// its own for what the user should know but no code change would avoid.
    func notice(_ message: String) {
        if let lab {
            lab.recordError(message)
            return
        }
        let item = Item.error(message)
        guard !queue.contains(item) else { return }
        queue.append(item)
        showNext()
    }

    /// v1 ConfirmRequest: a destructive button and Cancel. `action` runs only on confirm.
    func confirm(title: String, message: String, actionTitle: String, action: @escaping () -> Void) {
        if let lab {
            lab.recordConfirmation(title)
            if lab.confirmAnswer { action() }
            return
        }
        let id = UUID()
        actions[id] = action
        queue.append(.confirm(title: title, message: message, actionTitle: actionTitle, id: id))
        showNext()
    }

    /// Call when the window comes back on screen.
    func windowShown() { showNext() }

    private func showNext() {
        guard !showing, let first = queue.first, let window, window.isVisible, window.attachedSheet == nil else { return }
        queue.removeFirst()
        showing = true
        let alert = NSAlert()
        switch first {
        case .error(let message):
            alert.messageText = "Relay"
            alert.informativeText = message
            alert.alertStyle = .warning
            alert.addButton(withTitle: "OK")
            alert.beginSheetModal(for: window) { [weak self] _ in
                MainActor.assumeIsolated { self?.finished() }
            }
        case .confirm(let title, let message, let actionTitle, let id):
            alert.messageText = title
            alert.informativeText = message
            alert.alertStyle = .warning
            let destructive = alert.addButton(withTitle: actionTitle)
            destructive.hasDestructiveAction = true
            let cancel = alert.addButton(withTitle: "Cancel")
            cancel.keyEquivalent = "\u{1b}"
            alert.beginSheetModal(for: window) { [weak self] response in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let action = self.actions.removeValue(forKey: id)
                    self.finished()
                    if response == .alertFirstButtonReturn { action?() }
                }
            }
        }
    }

    private func finished() {
        showing = false
        // Let the sheet finish closing before the next one attaches.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.showNext() }
        }
    }
}
