import Foundation
import Security

// Other Macs: this one pairs with them as a phone does, and shows their projects beside its own. Each project stays on
// its Mac, which runs its tasks; this one sends commands there (Wire.swift) and reads what it's sent. Nothing is
// relayed: `projects`, `tasks` and the rest stay this Mac's own, which is all its `RemoteServer` publishes and saves.
// Other Macs' task IDs are negative here (`TaskIDMap`).

/// Another of the owner's Macs asking to pair with this one (`RemoteServer.discoveryPort`).
public struct MacPairRequest: Identifiable {
    public let id = UUID()
    public let name: String
    /// Allow or not. Answered once; unanswered in a minute, it's a no.
    public let answer: @MainActor (Bool) -> Void
}

extension AppModel {
    public enum PeerError: LocalizedError {
        case notALink, thisMac, alreadyAdded(String), refused, noTailscale, declined(String)
        case notOnTailnet(String), offline(String), unreachable(String, because: String?)

        public var errorDescription: String? {
            switch self {
            case .notALink: "That isn't a pairing link from Shift. On the other Mac, open Settings > Devices > Pair iPhone or Mac, and copy its link."
            case .thisMac: "That link is for this Mac."
            case .alreadyAdded(let name): "\(name) is already added."
            case .refused: "That Mac refused the link. Pair again for a new one."
            case .noTailscale: "Macs reach each other over Tailscale. Start Tailscale on this Mac and try again."
            case .declined(let name): "\(name) didn't allow it. Try again, and choose Allow on \(name)."
            case .notOnTailnet(let host): "\(host) isn't on this Mac's tailnet. Sign in to Tailscale with the same account on both Macs."
            case .offline(let name): "Tailscale says \(name) is offline. Wake it, check Tailscale is running on it, and try again."
            case .unreachable(let name, let because):
                "Shift on \(name) didn't answer. Check that it's open and up to date there." + (because.map { " (\($0))" } ?? "")
            }
        }
    }

    // MARK: Finding

    /// The owner's other Macs on the tailnet that aren't added yet. nil without Tailscale.
    public func otherMacs() async -> [Tailscale.Machine]? {
        guard let macs = await services?.tailscale?.macs() else { return nil }
        let added = Set(peers.compactMap(\.pairing.server.host))
        return macs.others.filter { !added.contains($0.host) }
    }

    /// Asks Shift on the Mac to pair; once someone there allows it, adds it. Throws why not.
    public func connect(to mac: Tailscale.Machine) async throws {
        guard mac.online else { throw PeerError.offline(mac.name) }
        var request = URLRequest(url: URL(string: "https://\(mac.host):\(RemoteServer.discoveryPort)\(RemoteListener.pairRequestPath)")!,
                                 timeoutInterval: 75)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Wire.encode(RemoteListener.PairRequest(name: Host.current().localizedName ?? "A Mac"))
        let data: Data, response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw PeerError.unreachable(mac.name, because: error.localizedDescription)
        }
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200:
            guard let reply = Wire.decode(RemoteListener.PairReply.self, from: data) else { throw PeerError.unreachable(mac.name, because: nil) }
            try await addPeer(link: reply.link)
        case 403: throw PeerError.declined(mac.name)
        default: throw PeerError.unreachable(mac.name, because: nil) // An older Shift, or another server on the port.
        }
    }

    /// Answers another Mac asking to pair with this one.
    public func answerPairRequest(allow: Bool) { pairRequest?.answer(allow) }

    // MARK: Pairing

    /// On launch, the Macs paired before. Only on a Mac that serves too (`Services.remote`): tests' models never
    /// touch the keychain.
    func loadPeers() {
        // Off the main actor: the keychain may ask first (a build signed differently), and the window must not wait on it.
        Task {
            let pairings = await Task.detached { PeerKeychain.load() }.value
            pairings.forEach { connectPeer($0) }
            #if DEBUG
            // SHIFT_ADD_PEER: another local build's `http://127.0.0.1:<port>?token=<token>`, paired on launch (development).
            if let link = ProcessInfo.processInfo.environment["SHIFT_ADD_PEER"].flatMap(URL.init(string:)),
               !peers.contains(where: { $0.pairing.server.port == link.port }) {
                do { try await addPeer(link: link) } catch { lastError = error.localizedDescription }
            }
            #endif
        }
    }

    @discardableResult
    private func connectPeer(_ pairing: Pairing) -> ShiftClient {
        let peer = ShiftClient(pairing: pairing, device: Host.current().localizedName ?? "Mac")
        peer.onTaskChanged = { [weak self, weak peer] old, task in
            guard let self, let peer else { return }
            self.updateBadge()
            if let old, task.status.notifies(from: old), !peer.state.projects.isEmpty {
                self.notify(task, needsAttention: task.status.needsAttention)
            }
        }
        peers.append(peer)
        peer.connect()
        return peer
    }

    /// Pairs with another Mac from its link (Settings > Devices on it), once it answered. Throws why not.
    public func addPeer(link: URL) async throws {
        var pairing = Pairing(link: link)
        #if DEBUG
        // Two local builds over loopback: `http://127.0.0.1:<port>?token=<token>`, from the other's SHIFT_HOME.
        if pairing == nil { pairing = Pairing(shiftServer: link.absoluteString) }
        #endif
        guard var pairing else { throw PeerError.notALink }
        let host = pairing.server.host ?? ""
        if pairing.server.scheme == "https", let tailscale = services?.tailscale {
            guard let macs = await tailscale.macs() else { throw PeerError.noTailscale }
            if host == macs.me {
                // Another Shift on this Mac (another build, another SHIFT_HOME): a Mac can't reach its own tailnet address.
                // ponytail: saved with today's loopback port, which Shift keeps across launches unless it's taken.
                guard let port = pairing.server.port, let local = await tailscale.localPort(servedAt: port) else {
                    throw PeerError.unreachable("this Mac", because: nil)
                }
                pairing = Pairing(server: URL(string: "http://127.0.0.1:\(local)")!, token: pairing.token)
            } else if let mac = macs.others.first(where: { $0.host == host }) {
                guard mac.online else { throw PeerError.offline(mac.name) }
            } else if host.hasSuffix(".ts.net") {
                throw PeerError.notOnTailnet(host)
            }
        }
        let peer = ShiftClient(pairing: pairing, device: Host.current().localizedName ?? "Mac")
        peer.connect()
        for _ in 0..<150 where !peer.hasState && peer.link != .refused { try? await Task.sleep(for: .milliseconds(100)) }
        peer.disconnect()
        guard peer.link != .refused else { throw PeerError.refused }
        guard peer.hasState else { throw PeerError.unreachable(host.components(separatedBy: ".").first ?? host, because: peer.failure) }
        if let machine = peer.machine {
            if machine == remote?.machineID { throw PeerError.thisMac }
            if let other = peers.first(where: { $0.machine == machine }) {
                // Revoked there, and paired again: the new link replaces it.
                guard other.link == .refused else { throw PeerError.alreadyAdded(other.displayName) }
                removePeer(other)
            }
        }
        if let other = peers.first(where: { $0.pairing.server == pairing.server }) { removePeer(other) }
        connectPeer(pairing)
        savePeers()
    }

    /// Forgets the Mac and its projects here. It isn't revoked there: Revoke does that, on that Mac.
    public func removePeer(_ peer: ShiftClient) {
        peer.disconnect()
        peers.removeAll { $0 === peer }
        savePeers()
        updateBadge()
    }

    private func savePeers() {
        if services?.remote != nil { PeerKeychain.save(peers.map(\.pairing)) }
    }

    /// A paired Mac's projects are listed while it hasn't refused this one (it may be offline: they show as of last).
    private var listedPeers: [ShiftClient] { peers.filter { $0.link != .refused } }

    // MARK: Which Mac

    /// The Mac with the task, if it isn't this one.
    public func peer(forTask id: TaskItem.ID) -> ShiftClient? {
        guard id < 0 else { return nil }
        return peers.first { $0.task(id) != nil }
    }

    /// The Mac with the project, if it isn't this one.
    public func peer(forProject id: Project.ID) -> ShiftClient? {
        guard !projects.contains(where: { $0.id == id }) else { return nil }
        return listedPeers.first { $0.state.projects.contains { $0.id == id } }
    }

    /// The Mac the command is for, if it isn't this one.
    func peer(for command: RemoteCommand) -> ShiftClient? {
        switch command.subject {
        case .task(let id): peer(forTask: id)
        case .project(let id): peer(forProject: id)
        default: peers.first { $0.owns(command) }
        }
    }

    /// Sends the command to its Mac. What went wrong shows as an alert, as it would here.
    @discardableResult
    func send(_ command: RemoteCommand, to peer: ShiftClient) async -> RemoteResult? {
        let (result, error) = await peer.perform(command)
        if let error { lastError = error }
        return result
    }

    /// For methods that return before they're done: true if the command went to another Mac.
    func routed(_ command: RemoteCommand) -> Bool {
        guard let peer = peer(for: command) else { return false }
        Task { await send(command, to: peer) }
        return true
    }

    /// The Mac the project is on, nil for this one. What the sidebar says under its name, and what hides what only works
    /// on the Mac that has it (Open In, project settings, editing schedules…).
    public func machineName(of projectID: Project.ID) -> String? {
        peer(forProject: projectID)?.displayName
    }

    /// False for another Mac's project while it can't be reached: shown as it was last, and nothing can be done with it.
    public func isReachable(projectID: Project.ID) -> Bool {
        peer(forProject: projectID).map { $0.link == .online } ?? true
    }

    // MARK: Every Mac's

    /// This Mac's projects, then the other Macs'.
    public var allProjects: [Project] { projects + listedPeers.flatMap(\.state.projects) }

    func peerTasks(in projectID: Project.ID) -> [TaskItem]? {
        peer(forProject: projectID)?.state.tasks.filter { $0.projectID == projectID }
    }

    public func pullRequest(taskID: TaskItem.ID) -> PullRequest? {
        peer(forTask: taskID).map { $0.state.pullRequests[taskID] } ?? pullRequests[taskID]
    }

    public func pushState(projectID: Project.ID) -> PushState? {
        peer(forProject: projectID).map { $0.state.pushStates?[projectID] } ?? pushStates[projectID]
    }

    public func isReplying(projectID: Project.ID) -> Bool {
        peer(forProject: projectID).map { $0.state.replyingChats.contains(projectID) } ?? replyingChats.contains(projectID)
    }

    /// What the agent is doing in the plan while it writes it.
    public func planActivity(planID: Plan.ID) -> String? {
        if let activity = planActivity[planID] { return activity }
        return peers.lazy.compactMap { $0.state.planActivity?[planID] }.first
    }

    /// Another Mac's task's dev server, where that Mac shares it. nil for this Mac's.
    public func remotePreviewURL(taskID: TaskItem.ID) -> URL? {
        guard let peer = peer(forTask: taskID), let task = peer.task(taskID), let port = task.port else { return nil }
        return peer.pairing.preview(port: port)
    }

    /// Like `routed`, with the attachments (this Mac's files) sent to that Mac first, and its paths for them in the command.
    func routed(attachments: [String], _ command: @escaping ([String]) -> RemoteCommand) -> Bool {
        guard let peer = peer(for: command(attachments)) else { return false }
        Task {
            var uploaded: [String] = []
            for path in attachments {
                let url = URL(fileURLWithPath: path)
                guard let data = try? Data(contentsOf: url), let there = try? await peer.upload(data, name: url.lastPathComponent) else {
                    lastError = "Couldn't send \(url.lastPathComponent) to \(peer.displayName)."
                    return
                }
                uploaded.append(there)
            }
            await send(command(uploaded), to: peer)
        }
        return true
    }
}

/// The other Macs' links, as passwords: in the keychain, never in SHIFT_HOME, which agents can read. One item per
/// SHIFT_HOME, so a development build has peers of its own.
enum PeerKeychain {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "Shift peers " + ShiftPaths.root.path]
    }

    static func load() -> [Pairing] {
        var result: CFTypeRef?
        let search = query.merging([kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]) { $1 }
        guard SecItemCopyMatching(search as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return [] }
        return Wire.decode([Pairing].self, from: data) ?? []
    }

    static func save(_ pairings: [Pairing]) {
        SecItemDelete(query as CFDictionary)
        guard !pairings.isEmpty else { return }
        SecItemAdd(query.merging([kSecValueData as String: Wire.encode(pairings),
                                  kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]) { $1 } as CFDictionary, nil)
    }
}
