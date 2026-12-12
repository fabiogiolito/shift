import CoreImage.CIFilterBuiltins
import ShiftCore
import SwiftUI

/// Pairs phones and other Macs, and revokes them. Anyone with a code can start agents on this Mac, so it's only shown here, at once
/// when no phone is paired yet, and revoked when the tab closes unused.
struct PairedDevicesView: View {
    @Environment(AppModel.self) private var model
    @State private var code: (device: RemoteDevice, pairing: Pairing)?
    @State private var error: String?
    @State private var isPairing = false
    /// The link was copied, to paste on another Mac: it stays valid after the tab closes.
    @State private var copied = false
    /// Nil until checked.
    @State private var tailscaleReady: Bool?

    var body: some View {
        Form {
            if tailscaleReady == false {
                Section {
                    Label {
                        Text("Your iPhone needs Tailscale to reach this Mac")
                        Text(MacSetup.hasTailscaleApp()
                             ? "Open Tailscale, sign in and turn it on. Use the same account on your iPhone."
                             : "Install the free Tailscale app on this Mac and on your iPhone, and sign in to the same account on both.")
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                    }
                    if !MacSetup.hasTailscaleApp() {
                        Link("Download Tailscale (Free)", destination: URL(string: "https://tailscale.com/download/mac")!)
                    }
                }
            }
            Section {
                ForEach(model.remoteDevices.filter { $0.lastSeen != nil }) { device in
                    LabeledContent {
                        Button("Revoke", role: .destructive) { model.revokeDevice(device.id) }
                    } label: {
                        Text(device.name)
                        if let seen = device.lastSeen { Text("Last seen \(seen, format: .relative(presentation: .named))") }
                    }
                }
                if let code {
                    VStack(spacing: 8) {
                        if let image = Self.qrCode(code.pairing.link) {
                            Image(nsImage: image).interpolation(.none).resizable().frame(width: 220, height: 220)
                        }
                        Text("Point your iPhone's Camera at this code, or copy the link to add this Mac on another Mac in Settings > Computers. Treat it like a password: it lets that device run agents on this Mac.")
                            .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        HStack {
                            Button(copied ? "Copied" : "Copy Link") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(code.pairing.link.absoluteString, forType: .string)
                                copied = true
                            }
                            Button("Cancel") { copied = false; cancelCode() }
                        }
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    Button(isPairing ? "Preparing…" : "Pair iPhone or Mac…") { pair() }.disabled(isPairing)
                }
                if let error { Text(error).foregroundStyle(.red) }
            } footer: {
                Text("Your phone and other Macs reach this Mac over Tailscale, and only while signed in as you. Your Mac stays awake while a task is working.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: model.remoteDevices) {
            // The phone connected: its code has done its job.
            if let id = code?.device.id, model.remoteDevices.first(where: { $0.id == id })?.lastSeen != nil { code = nil }
        }
        .task {
            // ponytail: polls while shown, like Setup; Tailscale has no change notification.
            while !Task.isCancelled {
                tailscaleReady = await MacSetup.isTailscaleReady()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .task {
            if code == nil, !model.remoteDevices.contains(where: { $0.lastSeen != nil }) { pair() }
        }
        .onDisappear { if !copied { cancelCode() } }
    }

    private func pair() {
        copied = false
        isPairing = true
        error = nil
        Task {
            do { code = try await model.pairDevice() } catch { self.error = error.localizedDescription }
            isPairing = false
        }
    }

    /// A code nobody used stops being valid.
    private func cancelCode() {
        if let code, model.remoteDevices.first(where: { $0.id == code.device.id })?.lastSeen == nil { model.revokeDevice(code.device.id) }
        code = nil
    }

    private static func qrCode(_ url: URL) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: image, size: output.extent.size)
    }
}
