import AppKit
import RelayCore

// Relay: an AppKit app. RELAY_LAB=<names|all> runs the
// app-level lab scenarios instead (dev builds with RELAY_DEV_DIR only).
MainActor.assumeIsolated {
    let environment = ProcessInfo.processInfo.environment
    if let names = environment["RELAY_LAB"], !names.isEmpty {
        AppLab.run(names: names, out: environment["RELAY_LAB_OUT"])
    }
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    withExtendedLifetime(delegate) { app.run() }
}
