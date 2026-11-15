import AppKit
import RelayCore
import SwiftUI

/// Observable wrapper around the service for SwiftUI (snapshots change at
/// sync/sign-in pace, not per keystroke).
@MainActor
public final class ContactsSettingsModel: ObservableObject {
    @Published public private(set) var snapshot: GoogleContactsSnapshot
    public let service: GoogleContactsService
    private var subscription: FeedSubscription?

    public init(service: GoogleContactsService) {
        self.service = service
        snapshot = service.current
        subscription = service.subscribe { [weak self] snap in self?.snapshot = snap }
    }
}

/// The "Google Contacts" section for a grouped settings `Form`: status,
/// "Connected as …", contact count, last sync, Connect / Sign Out / Refresh,
/// and the not-configured message.
public struct ContactsSettingsSection: View {
    @StateObject private var model: ContactsSettingsModel

    public init(service: GoogleContactsService) {
        _model = StateObject(wrappedValue: ContactsSettingsModel(service: service))
    }

    public init(model: ContactsSettingsModel) {
        _model = StateObject(wrappedValue: model)
    }

    public var body: some View {
        Section("Google Contacts") {
            content(model.snapshot)
        }
    }

    @ViewBuilder
    private func content(_ snap: GoogleContactsSnapshot) -> some View {
        switch snap.state {
        case .notConfigured(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        case .signedOut:
            Text("Save numbers to Google Contacts from Relay. Saved contacts sync to your phone, and all your contacts show up in New Message.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            problem(snap.error)
            HStack {
                Spacer()
                Button("Connect Google Contacts…") { model.service.signIn() }
            }
        case .signingIn:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Finish signing in to Google in your browser…")
            }
            HStack {
                Spacer()
                Button("Cancel") { model.service.cancelSignIn() }
            }
        case .connected(let email):
            LabeledContent("Connected as", value: email.isEmpty ? "Google account" : email)
            LabeledContent("Contacts", value: snap.count.formatted())
            LabeledContent("Last sync") {
                if snap.syncing {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Syncing…")
                    }
                } else {
                    Text(snap.lastSyncedAt.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "Never")
                }
            }
            problem(snap.error)
            HStack {
                Spacer()
                Button("Refresh") { model.service.refresh() }
                    .disabled(snap.syncing)
                Button("Sign Out") { model.service.signOut() }
            }
        case .error(let message):
            problem(message)
            if let e = snap.error, e != message { problem(e) }
            HStack {
                Spacer()
                Button("Sign Out") { model.service.signOut() }
                Button("Connect Google Contacts…") { model.service.signIn() }
            }
        }
    }

    @ViewBuilder
    private func problem(_ text: String?) -> some View {
        if let text, !text.isEmpty {
            Text(text)
                .foregroundStyle(.red)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// AppKit host for the section (a grouped Form with just Google Contacts),
/// for a settings window built from view controllers.
@MainActor
public final class ContactsSettingsViewController: NSViewController {
    public let service: GoogleContactsService
    private let model: ContactsSettingsModel

    public init(service: GoogleContactsService) {
        self.service = service
        self.model = ContactsSettingsModel(service: service)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    public override func loadView() {
        let root = Form { ContactsSettingsSection(model: model) }
            .formStyle(.grouped)
            .frame(width: 520)
            .fixedSize(horizontal: false, vertical: true)
        let host = NSHostingView(rootView: root)
        host.sizingOptions = [.intrinsicContentSize]
        view = host
    }
}
