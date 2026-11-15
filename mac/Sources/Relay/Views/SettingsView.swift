import AppKit
import RelayCore
import RelayUI
import SwiftUI

/// What the Settings window shows. Session state arrives at most 4 times a
/// second (SessionFeed) and only while the window exists; the local seq is
/// read off main.
@MainActor
final class SettingsModel: ObservableObject {
    @Published private(set) var session = SessionSnapshot.initial
    @Published private(set) var configError: ConfigError?
    @Published private(set) var configSource: ConfigStore.Source?
    @Published private(set) var hasEngine = false
    @Published private(set) var localSeq: Int64?
    @Published private(set) var notificationsError: String?
    let storePath: String
    let mediaPath: String
    let contacts: GoogleContactsService
    private weak var app: AppController?
    private var seqTask: Task<Void, Never>?

    init(app: AppController) {
        self.app = app
        storePath = app.env.storePath
        mediaPath = MediaCache.directory.path
        contacts = app.contacts
        session = app.sessionFeed.current
        refresh()
    }

    /// After a config reload (or when the window opens).
    func refresh() {
        guard let app else { return }
        configError = app.configError
        configSource = app.configSource
        hasEngine = app.engine != nil
        notificationsError = app.notifier.authorizationError
        readSeq()
    }

    func update(session s: SessionSnapshot) {
        guard s != session else { return }
        session = s
        hasEngine = app?.engine != nil
        readSeq()
    }

    private func readSeq() {
        guard let store = app?.store else { localSeq = nil; return }
        seqTask?.cancel()
        seqTask = Task { [weak self] in
            let seq = await Task.detached(priority: .utility) { try? store.syncSeq() }.value
            guard !Task.isCancelled else { return }
            self?.localSeq = seq
        }
    }

    var hasBundledConfig: Bool { Bundle.main.url(forResource: "config", withExtension: "json") != nil }

    func save(hubURL: String, token: String, cert: String) {
        ConfigStore.save(hubURL: hubURL, token: token, certSHA256: cert)
        app?.reloadConfig()
        refresh()
    }

    func useBuiltIn() {
        ConfigStore.clearOverrides()
        app?.reloadConfig()
        refresh()
    }

    func resync() { app?.resync() }
    func openPairing() { app?.openPairing() }
    func unpair() { app?.unpair() }
}

/// Hosts SettingsView in a plain window (⌘,).
@MainActor
final class SettingsWindowController: NSWindowController {
    let model: SettingsModel

    init(model: SettingsModel) {
        self.model = model
        let host = NSHostingController(rootView: SettingsView(model: model))
        host.sizingOptions = [.preferredContentSize]
        let window = NSWindow(contentViewController: host)
        window.title = "Settings"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        super.init(window: window)
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }
}

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    @State private var hubURL = ""
    @State private var token = ""
    @State private var cert = ""
    @State private var saved = false
    @State private var confirmUnpair = false

    var body: some View {
        Form {
            Section("Hub") {
                if let err = model.configError {
                    Label(err.message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
                TextField("Hub URL", text: $hubURL, prompt: Text("http://relay-hub:8787"))
                SecureField("Token", text: $token)
                TextField(text: $cert, prompt: Text("for https hubs")) {
                    Text("Certificate SHA-256").font(.body)
                }
                .font(.system(.body, design: .monospaced))
                HStack {
                    Button("Save & Reconnect") {
                        model.save(hubURL: hubURL, token: token, cert: cert)
                        saved = true
                    }
                    .keyboardShortcut(.defaultAction)
                    if model.hasBundledConfig {
                        Button("Use Built-in Config") {
                            model.useBuiltIn()
                            loadFields()
                        }
                    }
                    if saved && model.configError == nil { Text("Saved").foregroundStyle(.secondary) }
                }
                if DevEnv.dir == nil, let src = model.configSource {
                    Text(src == .settings ? "Using the hub set here." : "Using the hub built into this copy of Relay.")
                        .font(.caption).foregroundStyle(.secondary)
                } else if DevEnv.dir != nil {
                    Text("Development run: the hub comes from RELAY_DEV_DIR/config.json and isn't saved here.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("Connection") {
                LabeledContent("Hub link", value: linkText)
                if let st = model.session.hub {
                    LabeledContent("Google Messages", value: st.state)
                    if !st.error.isEmpty { LabeledContent("Error") { Text(st.error).foregroundStyle(.red).textSelection(.enabled) } }
                    LabeledContent("Phone responding", value: st.phoneResponding ? "Yes" : "No")
                    LabeledContent("Session active here", value: st.browserActive ? "Yes" : "No — opened in another browser")
                    LabeledContent("Hub seq", value: String(st.seq))
                }
                if let seq = model.localSeq {
                    LabeledContent("Local seq", value: String(seq))
                }
                if let last = model.session.lastSyncedAt {
                    LabeledContent("Last sync", value: last.formatted(date: .omitted, time: .standard))
                }
                if let err = model.session.syncError {
                    LabeledContent("Sync error") { Text(err).foregroundStyle(.red).textSelection(.enabled) }
                }
                HStack {
                    Button("Resync") { model.resync() }
                    Button("Pair Phone…") { model.openPairing() }
                    Button("Unpair Phone…", role: .destructive) { confirmUnpair = true }
                }
                .disabled(!model.hasEngine)
            }

            ContactsSettingsSection(service: model.contacts)

            Section("This Mac") {
                LabeledContent("Local database") {
                    Text(model.storePath).font(.caption).textSelection(.enabled)
                }
                LabeledContent("Media cache") {
                    Text(model.mediaPath).font(.caption).textSelection(.enabled)
                }
                if let err = model.notificationsError {
                    LabeledContent("Notifications") { Text(err).foregroundStyle(.orange) }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .frame(minHeight: 460)
        .onAppear(perform: loadFields)
        .confirmationDialog("Unpair your phone from Relay?", isPresented: $confirmUnpair) {
            Button("Unpair", role: .destructive) { model.unpair() }
        } message: {
            Text("Every Mac using this hub stops receiving messages until you pair again. Message history stays on the hub.")
        }
    }

    private var linkText: String {
        guard model.hasEngine else { return "Not configured" }
        switch model.session.link {
        case .live: return "Live"
        case .connecting: return "Connecting…"
        case .unreachable(let why): return "Unreachable: \(why)"
        }
    }

    private func loadFields() {
        if case .success(let loaded) = ConfigStore.load() {
            hubURL = loaded.config.hubURL.absoluteString
            token = loaded.config.token
            cert = loaded.config.certSHA256
        } else if DevEnv.dir == nil {
            hubURL = UserDefaults.standard.string(forKey: ConfigStore.hubURLKey) ?? ""
            token = UserDefaults.standard.string(forKey: ConfigStore.tokenKey) ?? ""
            cert = UserDefaults.standard.string(forKey: ConfigStore.certKey) ?? ""
        }
    }
}
