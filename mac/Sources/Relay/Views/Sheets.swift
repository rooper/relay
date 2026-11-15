import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import RelayCore
import SwiftUI

/// What the pairing sheet shows: hub status (from SessionFeed, ≤ 4 Hz) plus
/// the sign-in progress and error. Actions go back to the AppController.
@MainActor
final class PairingModel: ObservableObject {
    @Published private(set) var status: HubStatus?
    @Published private(set) var link: SyncEngine.Link = .connecting
    @Published private(set) var hasEngine = false
    /// Sign-in window open or hub asking the phone.
    @Published var busy: String?
    /// Shown inside the sheet (sign-in closed, hub refused, ...).
    @Published var error: String?
    weak var app: AppController?

    func update(session s: SessionSnapshot, hasEngine: Bool) {
        if status != s.hub { status = s.hub }
        if link != s.link { link = s.link }
        if self.hasEngine != hasEngine { self.hasEngine = hasEngine }
    }

    func startGooglePairing() { app?.startGooglePairing() }
    func cancelPairing() { app?.cancelPairing() }
    func close() { app?.closePairing() }
}

struct PairingSheet: View {
    @ObservedObject var model: PairingModel

    /// The sheet's controller (presented on the main window).
    @MainActor
    static func controller(model: PairingModel) -> NSViewController {
        let host = NSHostingController(rootView: PairingSheet(model: model))
        host.sizingOptions = [.preferredContentSize]
        return host
    }

    private var status: HubStatus? { model.status }

    var body: some View {
        VStack(spacing: 16) {
            Text("Pair your phone").font(.title2.bold())
            Text(instructions)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            content
                .frame(width: 300, height: 280)
            HStack {
                if status?.state == "pairing" || model.busy != nil {
                    Button("Cancel Pairing", role: .cancel) { model.cancelPairing() }
                }
                Spacer()
                Button("Close") { model.close() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 420)
    }

    private var instructions: String {
        if let s = status, s.state == "pairing", !s.pairEmoji.isEmpty {
            return "Google Messages on your phone is asking you to confirm. Tap this emoji there."
        }
        if let s = status, s.state == "pairing", !s.qrUrl.isEmpty {
            return "On your phone: Google Messages → profile picture → Device pairing → QR code scanner"
        }
        return "Sign in with the Google account your phone uses for Google Messages. Your phone will then ask you to confirm with an emoji."
    }

    @ViewBuilder
    private var content: some View {
        if !model.hasEngine {
            message("No hub configured.", error: true)
        } else if case .unreachable(let why) = model.link {
            message("Can't reach hub: \(why)", error: true)
        } else if let busy = model.busy {
            VStack(spacing: 10) { ProgressView(); Text(busy).multilineTextAlignment(.center) }
        } else if let s = status {
            switch s.state {
            case "pairing":
                if !s.pairEmoji.isEmpty {
                    VStack(spacing: 12) {
                        Text(s.pairEmoji).font(.system(size: 110))
                        Text("Waiting for you to tap it on your phone…").font(.callout).foregroundStyle(.secondary)
                    }
                } else if let img = QRCode.image(for: s.qrUrl) {
                    Image(nsImage: img)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .padding(12)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 12))
                } else {
                    VStack { ProgressView(); Text("Waiting for the hub…").font(.caption) }
                }
            case "connecting":
                VStack(spacing: 8) { ProgressView(); Text("Paired. Connecting to Google Messages…") }
            case "connected":
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 54)).foregroundStyle(.green)
                    Text("Paired and connected.")
                }
            default:
                startButtons(error: model.error ?? (s.error.isEmpty ? nil : s.error))
            }
        } else {
            ProgressView()
        }
    }

    private func startButtons(error: String?) -> some View {
        VStack(spacing: 14) {
            if let error { message(error, error: true) }
            Button {
                model.startGooglePairing()
            } label: {
                Label("Sign in with Google", systemImage: "person.crop.circle.badge.checkmark")
                    .frame(minWidth: 200)
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
        }
    }

    private func message(_ text: String, error: Bool) -> some View {
        Text(text)
            .foregroundStyle(error ? .red : .primary)
            .multilineTextAlignment(.center)
            .textSelection(.enabled)
    }
}

enum QRCode {
    static func image(for string: String) -> NSImage? {
        guard !string.isEmpty else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let out = filter.outputImage else { return nil }
        let scaled = out.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let rep = NSCIImageRep(ciImage: scaled)
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }
}
