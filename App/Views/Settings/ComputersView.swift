import ShiftCore
import SwiftUI

/// Other Macs running Shift, whose projects show beside this Mac's. Your Macs on Tailscale connect with a click and an
/// Allow on that Mac; or from a link that Mac's Settings > Devices gives.
struct ComputersView: View {
    @Environment(AppModel.self) private var model
    @State private var link = ""
    @State private var error: String?
    @State private var isAdding = false
    /// nil: not looked yet, or no Tailscale.
    @State private var macs: [Tailscale.Machine]?
    @State private var connecting: String?

    var body: some View {
        Form {
            if let macs, !macs.isEmpty {
                Section {
                    ForEach(macs, id: \.host) { mac in
                        LabeledContent {
                            Button(connecting == mac.host ? "Waiting…" : "Connect") { connect(mac) }
                                .disabled(connecting != nil || !mac.online)
                        } label: {
                            Text(mac.name)
                            Text(connecting == mac.host ? "Choose Allow on \(mac.name)" : mac.online ? "Online" : "Offline")
                        }
                    }
                } header: {
                    Text("Your Macs on Tailscale")
                }
            }
            Section {
                ForEach(model.peers, id: \.pairing.server) { peer in
                    LabeledContent {
                        Button("Remove", role: .destructive) { model.removePeer(peer) }
                    } label: {
                        Text(peer.displayName)
                        Text(Self.status(peer))
                    }
                }
                TextField("Link", text: $link, prompt: Text(verbatim: "shift-remote://pair?…"))
                    .onSubmit(add)
                Button(isAdding ? "Adding…" : "Add Computer") { add() }
                    .disabled(isAdding || link.trimmingCharacters(in: .whitespaces).isEmpty)
                if let error { Text(error).foregroundStyle(.red) }
            } footer: {
                Text("To add a Mac by link: on it, open Shift > Settings > Devices, choose Pair iPhone or Mac, and paste its link here. Its projects stay on it, and its agents run there. Removing it here doesn't revoke this Mac there.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .task(id: model.peers.count) { macs = await model.otherMacs() }
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func add() {
        guard let url = URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
        isAdding = true
        error = nil
        Task {
            do {
                try await model.addPeer(link: url)
                link = ""
            } catch {
                self.error = error.localizedDescription
            }
            isAdding = false
        }
    }

    private func connect(_ mac: Tailscale.Machine) {
        connecting = mac.host
        error = nil
        Task {
            do { try await model.connect(to: mac) } catch { self.error = error.localizedDescription }
            connecting = nil
        }
    }

    static func status(_ peer: ShiftClient) -> String {
        switch peer.link {
        case .online: "Online"
        case .connecting: "Connecting…"
        case .offline: "Offline"
        case .refused: "Revoked on \(peer.displayName)"
        }
    }
}
