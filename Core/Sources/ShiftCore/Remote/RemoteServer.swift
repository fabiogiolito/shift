import Foundation
import Observation

/// What a paired phone sees and can do. Reads and calls `AppModel`'s public surface and nothing else: what the UI can't
/// do, the phone can't either. See ShiftProtocol/Wire.swift for the messages.
@MainActor
@Observable
public final class RemoteServer {
    /// Paired phones, and ones still being shown their code.
    public private(set) var devices: [RemoteDevice]
    /// Where it listens on loopback.
    public private(set) var port: Int?
    /// Where phones reach it once shared on the tailnet, whatever `port` is this time.
    private(set) var tailnetPort: Int?

    /// How often a subscribed log is checked for more (tests shorten it).
    /// ponytail: polling, cheap while a phone is looking; a store callback if phones ever watch many logs.
    @ObservationIgnored var logPoll: Duration = .milliseconds(400)

    private static let logChunk = 256 << 10

    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private let listener: RemoteListener
    @ObservationIgnored private var connections: Set<RemoteConnection> = []
    @ObservationIgnored private var sent = RemoteSnapshot()
    /// The Wire version each phone said hello with. Until it does it's taken for 1: see `ServerMessage.forWire(_:)`.
    @ObservationIgnored private var versions: [RemoteConnection: Int] = [:]
    @ObservationIgnored private var pumps: [RemoteConnection: [AgentLog: Task<Void, Never>]] = [:]
    @ObservationIgnored let keepAwake = KeepAwake()
    @ObservationIgnored private var tailnetShared = false
    /// Where the owner's other Macs find Shift on this one to ask to pair (`RemoteListener.pairRequestPath`), whatever
    /// `tailnetPort` is. Debug builds use their own.
    #if DEBUG
    public static let discoveryPort = 47824
    #else
    public static let discoveryPort = 47823
    #endif
    /// Which Mac this is (`RemoteListener.machineID`).
    public var machineID: UUID { listener.machineID }

    init(model: AppModel, listener: RemoteListener) {
        self.model = model
        self.listener = listener
        devices = listener.auth.devices
    }

    func start() async {
        // The listener calls these on its queue. Hopping in order keeps a connection's messages in order.
        let (events, input) = AsyncStream<@MainActor () async -> Void>.makeStream()
        Task { @MainActor in
            for await event in events { await event() }
        }
        port = await listener.start(.init(
            opened: { [weak self] connection in input.yield { self?.opened(connection) } },
            received: { [weak self] connection, data in input.yield { self?.received(data, from: connection) } },
            closed: { [weak self] connection in input.yield { self?.closed(connection) } },
            pairRequest: { [weak self] name, reply in input.yield { self?.askToPair(name, reply: reply) } }))
        tailnetPort = port == nil ? nil : listener.tailnetPort
        observe()
        guard port != nil, model?.services?.tailscale != nil else { return }
        // Tailscale may not be up yet at login.
        Task { [weak self] in
            while let self {
                if await self.shareForDiscovery() {
                    if self.devices.isEmpty { return }
                    if await self.shareOnTailnet() != nil { return }
                }
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    func stop() {
        listener.stop()
        keepAwake.set(false)
    }

    // MARK: Pairing

    public enum PairingError: LocalizedError {
        case notListening, noTailnet

        public var errorDescription: String? {
            switch self {
            case .notListening: "Shift could not start listening for your phone. Quit and reopen it."
            case .noTailnet: "Your phone reaches this Mac over Tailscale, with HTTPS certificates on. Start Tailscale, check that in its admin console, and try again."
            }
        }
    }

    /// A new device and what its code carries, valid until it's revoked.
    func pair() async throws -> (device: RemoteDevice, pairing: Pairing) {
        guard let tailnetPort else { throw PairingError.notListening }
        guard let host = await shareOnTailnet() else { throw PairingError.noTailnet }
        let (device, token) = listener.auth.add()
        devices = listener.auth.devices
        return (device, Pairing(host: host, port: tailnetPort, token: token))
    }

    /// Forgets the device and drops its connection. With none left, the Mac stops being reachable on the tailnet.
    func revoke(_ id: RemoteDevice.ID) {
        listener.auth.remove(id)
        devices = listener.auth.devices
        for connection in connections where connection.caller == .device(id) { connection.close() }
        if devices.isEmpty, tailnetShared, let tailnetPort {
            tailnetShared = false
            Task { await model?.stopSharingOnTailnet(port: tailnetPort) }
        }
    }

    /// Lets the owner's other Macs find this one and ask to pair. Only the owner gets an answer, and only once allowed here.
    private func shareForDiscovery() async -> Bool {
        guard let port, let shared = await model?.shareOnTailnet(port: Self.discoveryPort, local: port) else { return false }
        listener.auth.setOwner(shared.owner)
        return true
    }

    /// Asks here whether the Mac may pair. One at a time; unanswered in a minute, it's a no.
    private func askToPair(_ name: String, reply: @escaping @Sendable (URL?) -> Void) {
        guard let model, model.pairRequest == nil else { return reply(nil) }
        let request = MacPairRequest(name: name) { [weak self, weak model] allowed in
            model?.pairRequest = nil
            guard allowed, let self else { return reply(nil) }
            Task {
                do {
                    let (device, pairing) = try await self.pair()
                    self.listener.auth.seen(device.id, name: name)
                    self.devices = self.listener.auth.devices
                    reply(pairing.link)
                } catch {
                    model?.lastError = error.localizedDescription
                    reply(nil)
                }
            }
        }
        model.pairRequest = request
        Task { [weak model] in
            try? await Task.sleep(for: .seconds(60))
            if model?.pairRequest?.id == request.id { request.answer(false) }
        }
    }

    /// Serves the port on the tailnet and learns who may reach it. The host name, nil if that failed.
    private func shareOnTailnet() async -> String? {
        guard let port, let tailnetPort, let shared = await model?.shareOnTailnet(port: tailnetPort, local: port) else { return nil }
        listener.auth.setOwner(shared.owner)
        tailnetShared = true
        return shared.host
    }

    // MARK: State

    private func observe() {
        guard let model else { return }
        withObservationTracking {
            sync(model)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observe() }
        }
    }

    private func sync(_ model: AppModel) {
        let now = Self.snapshot(of: model)
        let messages = now.changes(since: sent)
        sent = now
        for connection in connections { messages.forEach { post($0, to: connection) } }
        keepAwake.set(model.tasks.contains { $0.status == .working })
    }

    static func snapshot(of model: AppModel) -> RemoteSnapshot {
        var snapshot = RemoteSnapshot()
        snapshot.projects = model.sortedLocalProjects
        snapshot.tasks = model.tasks
        snapshot.chats = model.chats
        snapshot.pullRequests = model.pullRequests
        snapshot.builds = model.builds
        snapshot.usage = model.usage
        for project in model.projects {
            if let request = model.chatApprovalRequest(projectID: project.id) { snapshot.chatApprovals[project.id] = request }
        }
        snapshot.replyingChats = model.replyingChats
        snapshot.isOffline = model.isOffline
        snapshot.schedules = model.schedules
        snapshot.scheduleDraft = model.scheduleDraft
        snapshot.pushStates = model.pushStates
        snapshot.plans = model.plans
        snapshot.planActivity = model.planActivity
        snapshot.models = model.models.filter { model.installedAgents[$0.key] != nil }
        return snapshot
    }

    // MARK: Connections

    private func opened(_ connection: RemoteConnection) {
        connections.insert(connection)
        seen(connection)
        connection.post(.hello(version: Wire.version, machine: machineID, name: Host.current().localizedName))
        // Together with `connections`, on the main actor: nothing can change between this and the next sync.
        post(.snapshot(sent), to: connection)
        // The Mac only reads these for the project it shows; the phone shows any. Local git, no network.
        Task { [weak model] in
            for project in model?.projects ?? [] { await model?.refreshPushState(projectID: project.id) }
        }
    }

    private func post(_ message: ServerMessage, to connection: RemoteConnection) {
        if let message = message.forWire(versions[connection] ?? 1) { connection.post(message) }
    }

    private func closed(_ connection: RemoteConnection) {
        connections.remove(connection)
        versions.removeValue(forKey: connection)
        pumps.removeValue(forKey: connection)?.values.forEach { $0.cancel() }
    }

    private func seen(_ connection: RemoteConnection, name: String? = nil) {
        guard case .device(let id) = connection.caller else { return }
        listener.auth.seen(id, name: name)
        devices = listener.auth.devices
    }

    private func received(_ data: Data, from connection: RemoteConnection) {
        // A message this version doesn't know is ignored, so that a newer phone can keep talking.
        guard connections.contains(connection), let message = Wire.decode(ClientMessage.self, from: data) else { return }
        switch message {
        case .hello(let version, let device):
            seen(connection, name: device)
            // It was sent the snapshot as Wire 1 before it said this.
            let old = versions.updateValue(version, forKey: connection)
            if version >= 2, old != version { post(.snapshot(sent), to: connection) }
            // It may have connected to pick a model: an update to an agent may have added some.
            if old == nil { Task { await model?.reloadModels() } }
        case .command(let request):
            Task { @MainActor in
                // Unlike a message, a command has someone waiting for its reply.
                let (result, error) = if let command = request.command {
                    // Another device's own task ID, never one of this Mac's: see `TaskIDMap`.
                    if let id = command.taskID, id < 0 { (RemoteResult?.none, String?.some("No such task on this Mac.")) }
                    else { await perform(command) }
                } else { (RemoteResult?.none, String?.some("This Mac's Shift doesn't know this command. Update it.")) }
                connection.post(.reply(id: request.id, result: result, error: error))
            }
        case .subscribe(let log, let offset):
            pumps[connection]?[log]?.cancel()
            pumps[connection, default: [:]][log] = Task { @MainActor [weak self] in await self?.pump(log, from: offset, to: connection) }
        case .unsubscribe(let log):
            pumps[connection]?.removeValue(forKey: log)?.cancel()
        }
    }

    /// Sends the log from `offset`, and then whatever gets appended, until cancelled.
    private func pump(_ log: AgentLog, from offset: UInt64, to connection: RemoteConnection) async {
        var offset = offset
        while !Task.isCancelled {
            guard let data = await model?.logBytes(log, from: offset, length: Self.logChunk) else { return }
            if data.isEmpty {
                try? await Task.sleep(for: logPoll)
            } else {
                await connection.send(.log(log, offset: offset, data: data))
                offset += UInt64(data.count)
            }
        }
    }

    // MARK: Commands

    /// Runs the command. What it failed with is what the model would show the user as an alert. Which also still does.
    func perform(_ command: RemoteCommand) async -> (RemoteResult?, String?) {
        guard let model else { return (nil, "Shift is quitting.") }
        let earlier = model.lastError
        model.lastError = nil
        let result: Result<RemoteResult, Error> = await run(command, on: model)
        let failure = model.lastError
        if failure == nil { model.lastError = earlier }
        switch result {
        case .success(let result): return failure.map { (nil, $0) } ?? (result, nil)
        case .failure(let error): return (nil, error.localizedDescription)
        }
    }

    private func run(_ command: RemoteCommand, on model: AppModel) async -> Result<RemoteResult, Error> {
        switch command {
        case .createTask(let projectID, let prompt, let attachments, let agent, let base, let modelID, let permissions):
            return .success(.taskID(model.createTask(projectID: projectID, prompt: prompt, attachments: attachments, agent: agent,
                                                     baseBranch: base, model: modelID, permissions: permissions)))
        case .sendPrompt(let id, let text, let attachments): model.sendPrompt(taskID: id, text: text, attachments: attachments)
        case .answerApproval(let id, let allow): model.answerApproval(taskID: id, allow: allow)
        case .stop(let id): model.stop(taskID: id)
        case .resume(let id): model.resume(taskID: id)
        case .rename(let id, let title): model.rename(taskID: id, to: title)
        case .merge(let id): await model.merge(taskID: id)
        case .branches(let projectID): return .success(.files(await model.branches(for: projectID)))
        case .changeBase(let id, let base): await model.changeBase(taskID: id, to: base)
        case .syncBase(let id): return .success(.files(await model.syncBase(taskID: id)))
        case .fixSyncConflict(let id): model.fixSyncConflict(taskID: id)
        case .pull(let id): return .success(.files(await model.pull(projectID: id)))
        case .fixPullConflict(let id): return .success(.taskID(model.fixPullConflict(projectID: id)))
        case .delete(let id): await model.delete(taskID: id)
        case .archive(let id): await model.archive(taskID: id)
        case .addTags(let id, let tags): model.addTags(taskID: id, tags)
        case .removeTag(let id, let tag): model.removeTag(taskID: id, tag)
        case .resolveConflict(let id): model.resolveConflict(taskID: id)
        case .conflictedFiles(let id): return .success(.files(await model.conflictedFiles(taskID: id)))
        case .pushBranch(let id): await model.pushBranch(taskID: id)
        case .push(let id): await model.push(projectID: id)
        case .pullRequestURL(let id):
            // Created: the phone sees it open. Otherwise the page to open it there.
            guard case .browser(let url)? = await model.openPullRequest(taskID: id) else { return .success(.url(nil)) }
            return .success(.url(url))
        case .loadChanges(let id): return await model.loadChanges(taskID: id).map(RemoteResult.changes)
        case .loadDiff(let id): return await model.loadDiff(taskID: id).map(RemoteResult.diff)
        case .restartServer(let id): await model.restartServer(taskID: id)
        case .serverLog(let id): return .success(.text(await model.serverLog(taskID: id)))
        case .build(let id, let target): _ = await model.build(taskID: id, target: target)
        case .buildLog(let id, let target): return .success(.text(model.buildLog(taskID: id, target: target)))
        case .sendChat(let id, let text, let attachments): model.sendChat(projectID: id, text: text, attachments: attachments)
        case .answerChatApproval(let id, let allow): model.answerChatApproval(projectID: id, allow: allow)
        case .stopChat(let id): model.stopChat(projectID: id)
        case .newChat(let id): await model.newChat(projectID: id)
        case .projectIcon(let id):
            guard let project = model.projects.first(where: { $0.id == id }) else { return .success(.data(nil)) }
            return .success(.data(await ProjectIconFinder.png(in: URL(fileURLWithPath: project.repoPath))))
        case .runScheduleNow(let id): return .success(.taskID(model.runScheduleNow(id)))
        case .setSchedulePaused(let id, let paused): model.setSchedulePaused(id, paused)
        case .searchTasks(let id, let query): return .success(.taskIDs(await model.searchTasks(projectID: id, query: query)))
        case .logBytes(let log, let before, let length):
            let end = if let before { before } else { await model.logSize(log) }
            let start = end - min(end, UInt64(max(length, 0)))
            return .success(.logBytes(offset: start, data: await model.logBytes(log, from: start, length: Int(end - start))))
        case .saveScheduleDraft(let id):
            // Only what the phone was shown: not a draft that changed on the Mac since.
            guard let draft = model.scheduleDraft, draft.id == id else { return .failure(CommandFailure("That schedule was already saved or closed on your Mac.")) }
            guard !draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(CommandFailure("The schedule has no prompt yet. Finish it in Shift on your Mac."))
            }
            model.saveSchedule(draft)
            model.scheduleDraft = nil
        case .discardScheduleDraft(let id):
            if model.scheduleDraft?.id == id { model.scheduleDraft = nil }
        case .createPlan(let id, let idea, let attachments):
            return .success(.planID(model.createPlan(projectID: id, idea: idea, attachments: attachments)))
        case .planText(let id): return .success(.text(model.planText(id)))
        case .savePlanText(let id, let text): model.savePlanText(id, text)
        case .revisePlan(let id, let text, let attachments): model.revisePlan(id, text: text, attachments: attachments)
        case .stopPlan(let id): model.stopPlan(id)
        case .deletePlan(let id): model.deletePlan(id)
        case .approvePlan(let id): return .success(.taskID(await model.approvePlan(id)))
        case .addPlanTags(let id, let tags): model.addTags(planID: id, tags)
        case .removePlanTag(let id, let tag): model.removeTag(planID: id, tag)
        case .setAgent(let id, let agent, let modelID): model.setAgent(taskID: id, to: agent, model: modelID)
        case .setModel(let id, let modelID): model.setModel(taskID: id, to: modelID)
        case .setPermissions(let id, let permissions): model.setPermissions(taskID: id, to: permissions)
        case .setRestartsAfterLimit(let id, let restarts): model.setRestartsAfterLimit(taskID: id, restarts)
        case .loadMergeDiff(let id): return await model.loadMergeDiff(taskID: id).map(RemoteResult.diff)
        case .imageVersions(let id, let path):
            // Only one of the task's changed files: the path goes into the worktree and the base as given.
            guard let change = await model.changes(taskID: id)?.files.first(where: { $0.path == path }) else {
                return .failure(CommandFailure("That file isn't one of the task's changes."))
            }
            let (before, after) = await model.imageVersions(taskID: id, change: change)
            // The base's copy is in a temporary folder of its own.
            defer { if let before { try? FileManager.default.removeItem(at: before.deletingLastPathComponent()) } }
            return .success(.images(before: before.flatMap { try? Data(contentsOf: $0) }, after: after.flatMap { try? Data(contentsOf: $0) }))
        case .createBranch(let id, let name, let source): _ = await model.createBranch(projectID: id, name: name, from: source)
        case .repositoryURL(let id): return .success(.url(await model.repositoryURL(projectID: id)))
        case .renameTag(let id, let tag, let name): model.renameTag(projectID: id, tag, to: name)
        case .setTagColor(let id, let tag, let color): model.setTagColor(projectID: id, tag, color)
        case .deleteTag(let id, let tag): model.deleteTag(projectID: id, tag)
        case .saveSchedule(var schedule):
            guard model.projects.contains(where: { $0.id == schedule.projectID }) else { return .failure(CommandFailure("No such project on this Mac.")) }
            guard !schedule.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(CommandFailure("A schedule needs a prompt."))
            }
            // Its runs and its creator are this Mac's: the phone's copy has its own task IDs in them.
            if let old = model.schedules.first(where: { $0.id == schedule.id }) {
                schedule.projectID = old.projectID
                schedule.createdBy = old.createdBy
            } else {
                schedule.runs = []
                schedule.createdBy = nil
            }
            model.saveSchedule(schedule)
        case .deleteSchedule(let id): model.deleteSchedule(id)
        case .baseServerURL(let id):
            let url = await model.baseServerURL(projectID: id)
            // ponytail: stays shared until Tailscale's serve config is reset; it only points at a port on this Mac,
            // for this tailnet. Unserve it when the base server stops if that ever matters.
            if let port = url?.port { _ = await model.shareOnTailnet(port: port) }
            return .success(.url(url))
        }
        return .success(.done)
    }
}

private struct CommandFailure: LocalizedError {
    var message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

extension ServerMessage {
    /// For a peer from before `version` knew something, which fails on a whole message with a value it doesn't know.
    /// Before Wire 2: archived tasks as merged. Before 4: no Gemini (now Antigravity) agent, its tasks, chats, plans and schedules shown as
    /// Claude Code's. nil: nothing to send.
    func forWire(_ version: Int) -> ServerMessage? {
        guard version < Wire.version else { return self }
        let known = version >= 4
        func agent(_ kind: AgentKind) -> AgentKind { known || kind != .gemini ? kind : .claudeCode }
        func models<T>(_ map: [AgentKind: T]) -> [AgentKind: T] { known ? map : map.filter { $0.key != .gemini } }
        func task(_ task: TaskItem) -> TaskItem {
            var task = task
            if version < 2, task.status == .archived { task.status = .merged }
            task.agent = agent(task.agent)
            return task
        }
        func project(_ project: Project) -> Project {
            var project = project
            project.defaultAgent = agent(project.defaultAgent)
            project.models = models(project.models)
            return project
        }
        func chat(_ chat: ProjectChat) -> ProjectChat {
            var chat = chat
            chat.agent = chat.agent.map(agent)
            return chat
        }
        func plan(_ plan: Plan) -> Plan {
            var plan = plan
            plan.agent = plan.agent.map(agent)
            return plan
        }
        func schedule(_ schedule: Schedule) -> Schedule {
            var schedule = schedule
            schedule.agent = agent(schedule.agent)
            return schedule
        }
        switch self {
        case .snapshot(var snapshot):
            snapshot.projects = snapshot.projects.map(project)
            snapshot.tasks = snapshot.tasks.map(task)
            snapshot.chats = snapshot.chats.map(chat)
            snapshot.usage = models(snapshot.usage)
            snapshot.schedules = snapshot.schedules?.map(schedule)
            snapshot.scheduleDraft = snapshot.scheduleDraft.map(schedule)
            snapshot.plans = snapshot.plans?.map(plan)
            snapshot.models = snapshot.models.map(models)
            return .snapshot(snapshot)
        case .projects(let projects): return .projects(projects.map(project))
        case .task(let item): return .task(task(item))
        case .chat(let item): return .chat(chat(item))
        case .usage(let kind, _) where agent(kind) != kind: return nil
        case .schedules(let schedules): return .schedules(schedules.map(schedule))
        case .scheduleDraft(let draft): return .scheduleDraft(draft.map(schedule))
        case .plans(let plans): return .plans(plans.map(plan))
        case .models(let map): return .models(models(map))
        default: return self
        }
    }
}

// MARK: - For the UI and the server

extension AppModel {
    /// Phones paired with this Mac, and ones still being shown their code.
    public var remoteDevices: [RemoteDevice] { remote?.devices ?? [] }

    /// A new device, and what its QR code shows.
    public func pairDevice() async throws -> (device: RemoteDevice, pairing: Pairing) {
        guard let remote else { throw RemoteServer.PairingError.notListening }
        return try await remote.pair()
    }

    public func revokeDevice(_ id: RemoteDevice.ID) { remote?.revoke(id) }

    /// Up to `length` bytes of the log from `offset`. Empty past its end or if there is no log.
    public func logBytes(_ log: AgentLog, from offset: UInt64, length: Int) async -> Data {
        await store?.logBytes(log, from: offset, length: length) ?? Data()
    }

    func logSize(_ log: AgentLog) async -> UInt64 { await store?.logSize(log) ?? 0 }
}
