import Foundation

// What the phone and the Mac say to each other: JSON text over a WebSocket. Every message is a synthesized
// Codable enum, `{"task": {"_0": {…}}}`, which gives the tolerance old and new peers need for free: unknown
// fields are skipped, and a message of an unknown type doesn't decode, so `Wire.decode` returns nil and the
// reader moves on. When adding a field to a message or to `RemoteSnapshot`, make it optional: older peers won't send it.

public enum Wire {
    /// Say what you speak; never refuse a peer over it. Bump it when a peer may want to adapt to the difference.
    /// 2: knows the `archived` task status. A Mac sends a peer that hasn't said so archived tasks as merged.
    /// 3: a Mac's hello says which Mac it is, and Macs connect to other Macs as phones do.
    /// 4: knows the Gemini CLI agent. A Mac sends a peer that hasn't said so no Gemini models, and its tasks as Claude Code's.
    public static let version = 4
    public static let socketPath = "/ws"
    /// POST an image's bytes here, `?name=photo.jpg`. The reply is `AttachmentUploaded`.
    /// GET one back, `?name=` the last component of its path.
    public static let attachmentsPath = "/attachments"
    /// GET a task's screenshot, `?name=` the last component of its `path`.
    public static let screenshotsPath = "/screenshots"
    /// More than a WebSocket message may carry, for whoever reads them: a snapshot can be large.
    public static let maxMessage = 64 << 20

    public static func encode<T: Encodable>(_ value: T) -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do { return try encoder.encode(value) } catch { preconditionFailure("Wire types encode: \(error)") }
    }

    /// nil: not something this version knows, to be ignored.
    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) -> T? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(type, from: data)
    }
}

// MARK: - Phone to Mac

public enum ClientMessage: Codable, Equatable, Sendable {
    case hello(version: Int, device: String)
    /// Answered by a `.reply` with the same `id`. `command` is nil if this version doesn't know it.
    case command(CommandRequest)
    /// Sends what the log has from `offset`, and what gets appended, as `.log`.
    case subscribe(log: AgentLog, from: UInt64)
    case unsubscribe(log: AgentLog)
}

public struct CommandRequest: Codable, Equatable, Sendable {
    public var id: Int
    public var command: RemoteCommand?

    public init(id: Int, command: RemoteCommand?) {
        self.id = id
        self.command = command
    }

    private enum CodingKeys: String, CodingKey { case id, command }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(Int.self, forKey: .id)
        command = try? values.decode(RemoteCommand.self, forKey: .command)
    }
}

/// `AppModel`'s public methods, one to one. Project settings and adding projects aren't here: those stay on the Mac.
public enum RemoteCommand: Codable, Equatable, Sendable {
    /// `baseBranch`, `model` and `permissions` nil mean the project's; `model` "" is the agent's own default.
    /// A Mac from before them uses the project's.
    case createTask(projectID: UUID, prompt: String, attachments: [String], agent: AgentKind?, baseBranch: String? = nil,
                    model: String? = nil, permissions: AgentPermissions? = nil)
    case sendPrompt(taskID: Int, text: String, attachments: [String])
    case answerApproval(taskID: Int, allow: Bool)
    case stop(taskID: Int)
    case resume(taskID: Int)
    case rename(taskID: Int, title: String)
    case merge(taskID: Int)
    case delete(taskID: Int)
    /// A Mac from before the phone's context menu doesn't know these three.
    case archive(taskID: Int)
    /// Comma-separated, as `AppModel.addTags`.
    case addTags(taskID: Int, tags: String)
    case removeTag(taskID: Int, tag: String)
    case resolveConflict(taskID: Int)
    case conflictedFiles(taskID: Int)
    case pushBranch(taskID: Int)
    /// Pushes the project's bases, as the Mac's push button does. A Mac from before it answers that it can't.
    case push(projectID: UUID)
    case pullRequestURL(taskID: Int)
    case loadChanges(taskID: Int)
    case loadDiff(taskID: Int)
    case restartServer(taskID: Int)
    case serverLog(taskID: Int)
    case build(taskID: Int, target: UUID)
    case buildLog(taskID: Int, target: UUID)
    case sendChat(projectID: UUID, text: String, attachments: [String])
    case answerChatApproval(projectID: UUID, allow: Bool)
    case stopChat(projectID: UUID)
    case newChat(projectID: UUID)
    /// The base server's address on the Mac, started and shared with the phone first. Its port is what the phone wants.
    case baseServerURL(projectID: UUID)
    /// The branches a task in the project could merge into.
    case branches(projectID: UUID)
    case changeBase(taskID: Int, to: String)
    /// Merges the latest of the task's base in. Answered with `.files`: the conflicting ones, nothing changed;
    /// empty if it worked. A Mac from before these four doesn't know them.
    case syncBase(taskID: Int)
    case fixSyncConflict(taskID: Int)
    /// Pulls the project's base from its remote. Answered with `.files`, as `syncBase`.
    case pull(projectID: UUID)
    /// Answered with `.taskID` of the task fixing it.
    case fixPullConflict(projectID: UUID)
    /// The project's icon as a PNG, as the Mac's sidebar shows it. `.data(nil)` if it has none.
    case projectIcon(projectID: UUID)
    /// Answered with `.taskID` of the run's task. A Mac from before schedules doesn't know these.
    case runScheduleNow(scheduleID: UUID)
    case setSchedulePaused(scheduleID: UUID, paused: Bool)
    /// Saves the open draft (`RemoteSnapshot.scheduleDraft`), if it's still this one, as the Mac's form would.
    case saveScheduleDraft(scheduleID: UUID)
    case discardScheduleDraft(scheduleID: UUID)
    /// Answered with `.taskIDs`: the project's tasks matching `query`, the agent's replies and changed files included.
    /// A Mac from before it doesn't know it.
    case searchTasks(projectID: UUID, query: String)
    /// Answered with `.logBytes`: up to `length` bytes of the log, ending at `before`, nil: at its end. What the phone
    /// shows of a long chat first, and more of as it scrolls back. A Mac from before it doesn't know it.
    case logBytes(log: AgentLog, before: UInt64?, length: Int)
    /// Plans, as the Mac's plan page. A Mac from before them doesn't know these. `createPlan` is answered with `.planID`,
    /// `planText` with `.text` (the document as it is now), `approvePlan` with `.taskID` of the task implementing it.
    case createPlan(projectID: UUID, idea: String, attachments: [String])
    case planText(planID: UUID)
    case savePlanText(planID: UUID, text: String)
    case revisePlan(planID: UUID, text: String, attachments: [String])
    case stopPlan(planID: UUID)
    case deletePlan(planID: UUID)
    case approvePlan(planID: UUID)
    /// Comma-separated, as `AppModel.addTags(planID:)`.
    case addPlanTags(planID: UUID, tags: String)
    case removePlanTag(planID: UUID, tag: String)
    /// The agent, model (nil: the agent's own default) and permissions for the task's next prompt, as the Mac's footer.
    /// A Mac from before these (up to `deleteSchedule`) doesn't know them. `setAgent`'s model: nil is the project's for
    /// that agent, "" the agent's own default; a Mac from before it ignores it.
    case setAgent(taskID: Int, agent: AgentKind, model: String? = nil)
    case setModel(taskID: Int, model: String?)
    case setPermissions(taskID: Int, permissions: AgentPermissions)
    /// Whether a task paused by a usage limit restarts by itself when it resets.
    case setRestartsAfterLimit(taskID: Int, restarts: Bool)
    /// Answered with `.diff`: what merging the task into its base would do now, conflicts included.
    case loadMergeDiff(taskID: Int)
    /// Answered with `.images`: a changed image as it was on the base and as it is in the task. Only the task's changed files.
    case imageVersions(taskID: Int, path: String)
    case createBranch(projectID: UUID, name: String, from: String)
    /// Answered with `.url`: the project's GitHub page.
    case repositoryURL(projectID: UUID)
    case renameTag(projectID: UUID, tag: String, to: String)
    case setTagColor(projectID: UUID, tag: String, color: TagColor)
    case deleteTag(projectID: UUID, tag: String)
    /// A new schedule or changes to one, as the Mac's form saves them. Its runs and who created it stay the Mac's.
    case saveSchedule(Schedule)
    case deleteSchedule(scheduleID: UUID)
}

public enum RemoteResult: Codable, Equatable, Sendable {
    case done
    case taskID(Int?)
    case text(String)
    case files([String])
    case url(URL?)
    case changes(DiffSummary)
    case diff([FileDiff])
    case data(Data?)
    case taskIDs([Int])
    /// Where `data` starts in the log.
    case logBytes(offset: UInt64, data: Data)
    case planID(UUID?)
    /// A side that doesn't exist (added, deleted) is nil.
    case images(before: Data?, after: Data?)
}

public struct AttachmentUploaded: Codable, Equatable, Sendable {
    /// On the Mac: what goes in a prompt's `attachments`.
    public var path: String

    public init(path: String) { self.path = path }
}

// MARK: - Mac to phone

public enum ServerMessage: Codable, Equatable, Sendable {
    /// `machine`: the Mac's own ID, `<SHIFT_HOME>/machine-id`, the same on every launch. `name`: what the Mac is called.
    /// Nil from a Mac before Wire 3.
    case hello(version: Int, machine: UUID? = nil, name: String? = nil)
    case snapshot(RemoteSnapshot)
    // Whole entities that changed. See `RemoteSnapshot.changes(since:)`.
    case projects([Project])
    case task(TaskItem)
    case taskRemoved(Int)
    case chat(ProjectChat)
    case chatRemoved(UUID)
    case pullRequest(taskID: Int, PullRequest?)
    case build(BuildKey, BuildState?)
    case usage(AgentKind, AgentUsage?)
    case chatApproval(projectID: UUID, String?)
    case replyingChats(Set<UUID>)
    case offline(Bool)
    /// All of them, whenever any changes. An older phone doesn't know this message and skips it.
    case schedules([Schedule])
    case scheduleDraft(Schedule?)
    /// All of them, whenever any changes. An older phone skips it.
    case pushStates([UUID: PushState])
    /// All of them, whenever any changes. An older phone skips these.
    case plans([Plan])
    case planActivity([UUID: String])
    /// Whenever they change. An older phone skips it.
    case models([AgentKind: [AgentModel]])
    /// One reply per `.command`: a result, or why there is none.
    case reply(id: Int, result: RemoteResult?, error: String?)
    /// Bytes of a subscribed log, from `offset`.
    case log(AgentLog, offset: UInt64, data: Data)
}

/// What the Mac knows that the phone shows. A task's pending approval is its `approvalRequest`.
public struct RemoteSnapshot: Codable, Equatable, Sendable {
    public var projects: [Project] = []
    public var tasks: [TaskItem] = []
    public var chats: [ProjectChat] = []
    public var pullRequests: [Int: PullRequest] = [:]
    public var builds: [BuildKey: BuildState] = [:]
    public var usage: [AgentKind: AgentUsage] = [:]
    /// What each project's chat agent is waiting to be allowed to do.
    public var chatApprovals: [UUID: String] = [:]
    public var replyingChats: Set<UUID> = []
    /// The Mac can't reach the internet while an agent runs. Nil: an older Mac, which doesn't say.
    public var isOffline: Bool?
    /// With their runs. Nil: an older Mac, from before schedules.
    public var schedules: [Schedule]?
    /// The schedule form open on the Mac, filled in (by the chat, `/schedule`…), not saved yet. Nil: none, or an older Mac.
    public var scheduleDraft: Schedule?
    /// Each project's commits to push. No entry: no remote. Nil: an older Mac.
    public var pushStates: [UUID: PushState]?
    /// Nil: an older Mac, from before plans.
    public var plans: [Plan]?
    /// What the agent is doing in each plan it's writing. No entry: not writing it.
    public var planActivity: [UUID: String]?
    /// What a task can run on, per installed agent. Nil: an older Mac.
    public var models: [AgentKind: [AgentModel]]?

    public init() {}

    /// What turns `old` into this.
    public func changes(since old: RemoteSnapshot) -> [ServerMessage] {
        var messages: [ServerMessage] = []
        if projects != old.projects { messages.append(.projects(projects)) }
        let oldTasks = Dictionary(old.tasks.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        messages += tasks.filter { oldTasks[$0.id] != $0 }.map(ServerMessage.task)
        messages += Set(oldTasks.keys).subtracting(tasks.map(\.id)).map(ServerMessage.taskRemoved)
        let oldChats = Dictionary(old.chats.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        messages += chats.filter { oldChats[$0.id] != $0 }.map(ServerMessage.chat)
        messages += Set(oldChats.keys).subtracting(chats.map(\.id)).map(ServerMessage.chatRemoved)
        for id in Set(pullRequests.keys).union(old.pullRequests.keys) where pullRequests[id] != old.pullRequests[id] {
            messages.append(.pullRequest(taskID: id, pullRequests[id]))
        }
        for key in Set(builds.keys).union(old.builds.keys) where builds[key] != old.builds[key] {
            messages.append(.build(key, builds[key]))
        }
        for kind in Set(usage.keys).union(old.usage.keys) where usage[kind] != old.usage[kind] {
            messages.append(.usage(kind, usage[kind]))
        }
        for id in Set(chatApprovals.keys).union(old.chatApprovals.keys) where chatApprovals[id] != old.chatApprovals[id] {
            messages.append(.chatApproval(projectID: id, chatApprovals[id]))
        }
        if replyingChats != old.replyingChats { messages.append(.replyingChats(replyingChats)) }
        if isOffline != old.isOffline { messages.append(.offline(isOffline ?? false)) }
        if schedules != old.schedules { messages.append(.schedules(schedules ?? [])) }
        if scheduleDraft != old.scheduleDraft { messages.append(.scheduleDraft(scheduleDraft)) }
        if pushStates != old.pushStates { messages.append(.pushStates(pushStates ?? [:])) }
        if plans != old.plans { messages.append(.plans(plans ?? [])) }
        if planActivity != old.planActivity { messages.append(.planActivity(planActivity ?? [:])) }
        if models != old.models { messages.append(.models(models ?? [:])) }
        return messages
    }

    /// Applies a message from `changes(since:)`. Any other message changes nothing.
    public mutating func apply(_ message: ServerMessage) {
        switch message {
        case .snapshot(let snapshot): self = snapshot
        case .projects(let projects): self.projects = projects
        case .task(let task):
            if let index = tasks.firstIndex(where: { $0.id == task.id }) { tasks[index] = task } else { tasks.append(task) }
        case .taskRemoved(let id): tasks.removeAll { $0.id == id }
        case .chat(let chat):
            if let index = chats.firstIndex(where: { $0.id == chat.id }) { chats[index] = chat } else { chats.append(chat) }
        case .chatRemoved(let id): chats.removeAll { $0.id == id }
        case .pullRequest(let id, let pullRequest): pullRequests[id] = pullRequest
        case .build(let key, let build): builds[key] = build
        case .usage(let kind, let usage): self.usage[kind] = usage
        case .chatApproval(let id, let request): chatApprovals[id] = request
        case .replyingChats(let ids): replyingChats = ids
        case .offline(let offline): isOffline = offline
        case .schedules(let schedules): self.schedules = schedules
        case .scheduleDraft(let draft): scheduleDraft = draft
        case .pushStates(let states): pushStates = states
        case .plans(let plans): self.plans = plans
        case .planActivity(let activity): planActivity = activity
        case .models(let models): self.models = models
        case .hello, .reply, .log: break
        }
    }
}

// MARK: - Pairing

/// Where a phone reaches a Mac and what it proves itself with.
public struct Pairing: Codable, Equatable, Sendable {
    public var server: URL
    public var token: String

    public init(server: URL, token: String) {
        self.server = server
        self.token = token
    }

    public init(host: String, port: Int, token: String) {
        self.init(server: URL(string: "https://\(host):\(port)")!, token: token)
    }

    /// What the Mac's QR code holds: `shift-remote://pair?host=…&port=…&token=…`. The Camera app opens it in the phone's app.
    public var link: URL {
        var components = URLComponents()
        components.scheme = "shift-remote"
        components.host = "pair"
        components.queryItems = [.init(name: "host", value: server.host ?? ""), .init(name: "port", value: String(server.port ?? 443)),
                                 .init(name: "token", value: token)]
        return components.url!
    }

    public init?(link: URL) {
        let items = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard link.scheme == "shift-remote", link.host == "pair", let host = value("host"), !host.isEmpty,
              let port = value("port").flatMap(Int.init), let token = value("token"), !token.isEmpty,
              URL(string: "https://\(host):\(port)") != nil else { return nil }
        self.init(host: host, port: port, token: token)
    }

    /// Debug builds: SHIFT_SERVER, `http://127.0.0.1:port?token=…`. scripts/build.sh sets it.
    public init?(shiftServer value: String) {
        guard var components = URLComponents(string: value), components.host != nil,
              let token = components.queryItems?.first(where: { $0.name == "token" })?.value else { return nil }
        components.query = nil
        guard let server = components.url else { return nil }
        self.init(server: server, token: token)
    }

    /// The same URL scheme, host and auth, for another path.
    public func url(path: String, query: [URLQueryItem] = []) -> URL {
        var components = URLComponents(url: server, resolvingAgainstBaseURL: false)!
        components.path = path
        if !query.isEmpty { components.queryItems = query }
        return components.url!
    }

    /// The task's dev server: where the Mac shares it for this kind of connection.
    public func preview(port: Int) -> URL? {
        var components = URLComponents(url: server, resolvingAgainstBaseURL: false)
        components?.port = port
        components?.path = ""
        return components?.url
    }
}

// MARK: - Demo

/// The iPhone app's demo (`iOS/Demo.json`, made by `DemoSnapshotTests` from the Mac's promo data). Its dates are kept as
/// if it was made at the start of 2001 and read back as if it was made now, so "working for 6 minutes" stays true.
extension RemoteSnapshot {
    public func demoData(madeAt made: Date = Date()) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let offset = made.timeIntervalSinceReferenceDate
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.timeIntervalSinceReferenceDate - offset)
        }
        do { return try encoder.encode(self) } catch { preconditionFailure("Wire types encode: \(error)") }
    }

    public static func demo(_ data: Data, now: Date = Date()) -> RemoteSnapshot? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            Date(timeIntervalSinceReferenceDate: try decoder.singleValueContainer().decode(Double.self) + now.timeIntervalSinceReferenceDate)
        }
        return try? decoder.decode(RemoteSnapshot.self, from: data)
    }
}

// MARK: - Several Macs

extension RemoteCommand {
    /// What a command is about: which Mac it goes to, when there are several.
    public enum Subject: Equatable, Sendable {
        case task(Int), project(UUID), schedule(UUID), plan(UUID), log(AgentLog)
    }

    public var subject: Subject {
        switch self {
        case .createTask(let id, _, _, _, _, _, _), .push(let id), .sendChat(let id, _, _), .answerChatApproval(let id, _), .stopChat(let id),
             .newChat(let id), .baseServerURL(let id), .branches(let id), .pull(let id), .fixPullConflict(let id),
             .projectIcon(let id), .searchTasks(let id, _), .createPlan(let id, _, _), .createBranch(let id, _, _),
             .repositoryURL(let id), .renameTag(let id, _, _), .setTagColor(let id, _, _), .deleteTag(let id, _):
            .project(id)
        case .saveSchedule(let schedule): .project(schedule.projectID)
        case .sendPrompt(let id, _, _), .answerApproval(let id, _), .stop(let id), .resume(let id), .rename(let id, _), .merge(let id),
             .delete(let id), .archive(let id), .addTags(let id, _), .removeTag(let id, _), .resolveConflict(let id),
             .conflictedFiles(let id), .pushBranch(let id), .pullRequestURL(let id), .loadChanges(let id), .loadDiff(let id),
             .restartServer(let id), .serverLog(let id), .build(let id, _), .buildLog(let id, _), .changeBase(let id, _),
             .syncBase(let id), .fixSyncConflict(let id), .setAgent(let id, _, _), .setModel(let id, _), .setPermissions(let id, _),
             .setRestartsAfterLimit(let id, _), .loadMergeDiff(let id), .imageVersions(let id, _):
            .task(id)
        case .runScheduleNow(let id), .setSchedulePaused(let id, _), .saveScheduleDraft(let id), .discardScheduleDraft(let id),
             .deleteSchedule(let id):
            .schedule(id)
        case .planText(let id), .savePlanText(let id, _), .revisePlan(let id, _, _), .stopPlan(let id), .deletePlan(let id),
             .approvePlan(let id), .addPlanTags(let id, _), .removePlanTag(let id, _):
            .plan(id)
        case .logBytes(let log, _, _): .log(log)
        }
    }

    /// The same command, with its task ID (if it has one) changed by `change`.
    public func mapTaskID(_ change: (Int) -> Int) -> RemoteCommand {
        switch self {
        case .sendPrompt(let id, let text, let attachments): .sendPrompt(taskID: change(id), text: text, attachments: attachments)
        case .answerApproval(let id, let allow): .answerApproval(taskID: change(id), allow: allow)
        case .stop(let id): .stop(taskID: change(id))
        case .resume(let id): .resume(taskID: change(id))
        case .rename(let id, let title): .rename(taskID: change(id), title: title)
        case .merge(let id): .merge(taskID: change(id))
        case .delete(let id): .delete(taskID: change(id))
        case .archive(let id): .archive(taskID: change(id))
        case .addTags(let id, let tags): .addTags(taskID: change(id), tags: tags)
        case .removeTag(let id, let tag): .removeTag(taskID: change(id), tag: tag)
        case .resolveConflict(let id): .resolveConflict(taskID: change(id))
        case .conflictedFiles(let id): .conflictedFiles(taskID: change(id))
        case .pushBranch(let id): .pushBranch(taskID: change(id))
        case .pullRequestURL(let id): .pullRequestURL(taskID: change(id))
        case .loadChanges(let id): .loadChanges(taskID: change(id))
        case .loadDiff(let id): .loadDiff(taskID: change(id))
        case .restartServer(let id): .restartServer(taskID: change(id))
        case .serverLog(let id): .serverLog(taskID: change(id))
        case .build(let id, let target): .build(taskID: change(id), target: target)
        case .buildLog(let id, let target): .buildLog(taskID: change(id), target: target)
        case .changeBase(let id, let base): .changeBase(taskID: change(id), to: base)
        case .syncBase(let id): .syncBase(taskID: change(id))
        case .fixSyncConflict(let id): .fixSyncConflict(taskID: change(id))
        case .setAgent(let id, let agent, let model): .setAgent(taskID: change(id), agent: agent, model: model)
        case .setModel(let id, let model): .setModel(taskID: change(id), model: model)
        case .setPermissions(let id, let permissions): .setPermissions(taskID: change(id), permissions: permissions)
        case .setRestartsAfterLimit(let id, let restarts): .setRestartsAfterLimit(taskID: change(id), restarts: restarts)
        case .loadMergeDiff(let id): .loadMergeDiff(taskID: change(id))
        case .imageVersions(let id, let path): .imageVersions(taskID: change(id), path: path)
        case .logBytes(.task(let id), let before, let length): .logBytes(log: .task(change(id)), before: before, length: length)
        default: self
        }
    }

    /// Its task ID, if it has one.
    public var taskID: Int? {
        switch subject {
        case .task(let id), .log(.task(let id)): id
        default: nil
        }
    }
}

/// A Mac's task IDs are its own, from 3001 up, so two Macs have the same ones. A client turns each into an ID of its
/// own, negative, and back again in what it sends: views keep using `TaskItem.ID`, and `id < 0` means another Mac's.
/// Each map has a block of its own: a Mac's ID plus the block's start, which keeps its tasks in their order.
/// New on each launch.
@MainActor
public struct TaskIDMap {
    /// Room for each Mac's IDs: far more tasks than one will ever have.
    nonisolated static let blockSize = 1 << 40
    /// Shared by every map in the process, so no two Macs' tasks get the same one. Below the Mac's selection IDs for
    /// the chat (-1), schedules and plans (`UUID.selectionID`, down to -2 - 2^56), so none is ever a task's.
    private static var nextBlock = -(1 << 57)

    private let start: Int

    public init() {
        Self.nextBlock -= Self.blockSize
        start = Self.nextBlock
    }

    public func local(_ remote: Int) -> Int { start + remote }

    /// An ID from another block stays as it is, and a Mac refuses it for being negative.
    public func remote(_ local: Int) -> Int { (start..<start + Self.blockSize).contains(local) ? local - start : local }

    public func mapIn(_ message: ServerMessage) -> ServerMessage {
        switch message {
        case .snapshot(let snapshot): .snapshot(mapIn(snapshot))
        case .task(let task): .task(mapIn(task))
        case .taskRemoved(let id): .taskRemoved(local(id))
        case .pullRequest(let id, let pullRequest): .pullRequest(taskID: local(id), pullRequest)
        case .build(let key, let state): .build(BuildKey(taskID: local(key.taskID), targetID: key.targetID), state)
        case .schedules(let schedules): .schedules(schedules.map { mapIn($0) })
        case .scheduleDraft(let draft): .scheduleDraft(draft.map { mapIn($0) })
        case .plans(let plans): .plans(plans.map { mapIn($0) })
        case .reply(let id, let result, let error): .reply(id: id, result: result.map { mapIn($0) }, error: error)
        case .log(let log, let offset, let data): .log(mapIn(log), offset: offset, data: data)
        default: message
        }
    }

    public func mapIn(_ snapshot: RemoteSnapshot) -> RemoteSnapshot {
        var snapshot = snapshot
        snapshot.tasks = snapshot.tasks.map { mapIn($0) }
        snapshot.pullRequests = Dictionary(snapshot.pullRequests.map { (local($0.key), $0.value) }, uniquingKeysWith: { $1 })
        snapshot.builds = Dictionary(snapshot.builds.map { (BuildKey(taskID: local($0.key.taskID), targetID: $0.key.targetID), $0.value) },
                                     uniquingKeysWith: { $1 })
        snapshot.schedules = snapshot.schedules?.map { mapIn($0) }
        snapshot.scheduleDraft = snapshot.scheduleDraft.map { mapIn($0) }
        snapshot.plans = snapshot.plans?.map { mapIn($0) }
        return snapshot
    }

    func mapIn(_ task: TaskItem) -> TaskItem {
        var task = task
        task.id = local(task.id)
        task.createdBy = task.createdBy.map { local($0) }
        return task
    }

    func mapIn(_ schedule: Schedule) -> Schedule {
        var schedule = schedule
        schedule.createdBy = schedule.createdBy.map { local($0) }
        for index in schedule.runs.indices { schedule.runs[index].taskID = schedule.runs[index].taskID.map { local($0) } }
        return schedule
    }

    func mapIn(_ plan: Plan) -> Plan {
        var plan = plan
        plan.createdBy = plan.createdBy.map { local($0) }
        return plan
    }

    func mapIn(_ result: RemoteResult) -> RemoteResult {
        switch result {
        case .taskID(let id): .taskID(id.map { local($0) })
        case .taskIDs(let ids): .taskIDs(ids.map { local($0) })
        default: result
        }
    }

    func mapIn(_ log: AgentLog) -> AgentLog {
        if case .task(let id) = log { .task(local(id)) } else { log }
    }

    public func mapOut(_ command: RemoteCommand) -> RemoteCommand { command.mapTaskID(remote) }

    public func mapOut(_ log: AgentLog) -> AgentLog {
        if case .task(let id) = log { .task(remote(id)) } else { log }
    }
}

extension TaskItem {
    /// What the task is called by number: its ID on its own Mac.
    public var number: Int { id < -(1 << 57) ? (id % TaskIDMap.blockSize + TaskIDMap.blockSize) % TaskIDMap.blockSize : id }
}
