import Foundation
import Observation
import Security
import ShiftProtocol
import UIKit
import UserNotifications

/// The Mac's live state as far as the phone knows, and its methods sent to the Mac as commands. A copy of the parts of
/// `AppModel` the views read: nothing is stored, and with the Mac away nothing can be done.
@MainActor
@Observable
final class RemoteModel {
    enum Link: Equatable {
        case connecting, online, offline
        /// The Mac said no: this phone was revoked, or the Mac doesn't know yet who owns it.
        case refused
    }

    private(set) var state = RemoteSnapshot()
    private(set) var link = Link.connecting
    /// A snapshot arrived at least once since pairing, so `state` means something.
    private(set) var hasState = false
    private(set) var pairing: Pairing?
    /// Showing the sample projects in `Demo.json`, with no Mac: for App Review, and to look around before pairing.
    /// Nothing is sent anywhere. Not kept: the next launch is back to pairing.
    private(set) var isDemo = false
    /// A link opened from the Mac's QR code, until the user agrees to it.
    var proposedPairing: Pairing?
    var lastError: String?
    /// Each project's icon, once asked for. nil inside: it has none.
    private(set) var projectIcons: [UUID: UIImage?] = [:]

    @ObservationIgnored private var run: Task<Void, Never>?
    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    @ObservationIgnored private var nextID = 1
    @ObservationIgnored private var waiting: [Int: CheckedContinuation<(RemoteResult?, String?), Never>] = [:]
    @ObservationIgnored private var streams: [AgentLog: LogStream] = [:]
    /// A screenshot never changes once taken.
    @ObservationIgnored private var screenshots: [UUID: UIImage] = [:]
    @ObservationIgnored private var attachmentImages: [String: UIImage] = [:]

    /// A notification tapped on: RootView opens it once the task is known, then clears it.
    var openedTask: Int?

    init() {
        notifier.onOpen = { [weak self] in self?.openedTask = $0 }
        #if DEBUG
        // Screenshots for the App Store (scripts/ios-screenshots.sh).
        if ProcessInfo.processInfo.environment["SHIFT_DEMO"] != nil { startDemo(); return }
        // scripts/build.sh launches a simulator build at its own Mac build, with no pairing.
        if let server = ProcessInfo.processInfo.environment["SHIFT_SERVER"], let direct = Pairing(shiftServer: server) {
            pairing = direct
            connect()
            return
        }
        #endif
        pairing = Keychain.load()
        if pairing != nil { connect() }
    }

    /// Set on launch: shows banners with the app open too, as the Mac does. Asks for permission only from
    /// `allowNotifications()`, after saying why.
    @ObservationIgnored private let notifier = Notifier()
    /// Paired, and never asked or put off: shows why before iOS asks.
    private(set) var offersNotifications = false

    func checkNotifications() async {
        let undecided = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .notDetermined
        offersNotifications = undecided && pairing != nil && !UserDefaults.standard.bool(forKey: "notificationsDeclined")
    }

    func allowNotifications() async {
        offersNotifications = false
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    func declineNotifications() {
        offersNotifications = false
        UserDefaults.standard.set(true, forKey: "notificationsDeclined")
    }

    // MARK: Pairing

    func open(link url: URL) {
        if let pairing = Pairing(link: url) { proposedPairing = pairing } else { lastError = "That isn't a pairing code from Shift." }
    }

    func pair(_ new: Pairing) {
        Keychain.save(new)
        reset(to: new)
        connect()
    }

    func forget() {
        Keychain.delete()
        reset(to: nil)
    }

    func startDemo() {
        guard let url = Bundle.main.url(forResource: "Demo", withExtension: "json"), let data = try? Data(contentsOf: url),
              let demo = RemoteSnapshot.demo(data) else { return }
        reset(to: nil)
        state = demo
        hasState = true
        // Online, so its buttons work; `perform` answers them.
        link = .online
        isDemo = true
    }

    /// Back to pairing.
    func endDemo() { reset(to: nil) }

    private func reset(to new: Pairing?) {
        isDemo = false
        run?.cancel()
        socket?.cancel()
        pairing = new
        state = RemoteSnapshot()
        hasState = false
        streams = [:]
        link = .connecting
    }

    // MARK: Connection

    /// Coming back to the foreground: don't wait out the delay before the next try.
    func reconnectNow() {
        if pairing != nil, link != .online { connect() }
    }

    private func connect() {
        run?.cancel()
        socket?.cancel()
        run = Task { [weak self] in
            var delay = 1.0
            while !Task.isCancelled, let self, let pairing = self.pairing {
                if await self.session(pairing) { delay = 1 }
                guard !Task.isCancelled else { return }
                try? await Task.sleep(for: .seconds(delay))
                delay = min(delay * 2, 15)
            }
        }
    }

    /// One connection, until it's over. True if it got as far as hearing from the Mac.
    private func session(_ pairing: Pairing) async -> Bool {
        var request = URLRequest(url: pairing.url(path: Wire.socketPath))
        request.setValue("Bearer \(pairing.token)", forHTTPHeaderField: "Authorization")
        let socket = URLSession.shared.webSocketTask(with: request)
        socket.maximumMessageSize = Wire.maxMessage
        socket.resume()
        self.socket = socket
        let watchdog = Task { [weak socket] in await Self.watch(socket) }
        defer {
            watchdog.cancel()
            socket.cancel()
            waiting.values.forEach { $0.resume(returning: (nil, "Lost the connection to your Mac.")) }
            waiting = [:]
        }
        var heard = false
        while true {
            do {
                let received = try await socket.receive()
                if !heard {
                    heard = true
                    link = .online
                    send(.hello(version: Wire.version, device: UIDevice.current.name))
                    for (log, stream) in streams where stream.isOpen { Task { await follow(log, stream) } }
                }
                let data = switch received {
                case .string(let text): Data(text.utf8)
                case .data(let data): data
                @unknown default: Data()
                }
                // Whatever this version doesn't know is skipped.
                if let message = Wire.decode(ServerMessage.self, from: data) { await handle(message) }
            } catch {
                guard self.socket === socket else { return heard } // Replaced by a newer one.
                link = (socket.response as? HTTPURLResponse)?.statusCode == 401 ? .refused : .offline
                return heard
            }
        }
    }

    /// A phone on a train can lose the Mac without anything saying so.
    private static func watch(_ socket: URLSessionWebSocketTask?) async {
        let answered = Flag()
        while (try? await Task.sleep(for: .seconds(15))) != nil, let socket {
            guard answered.take() else { return socket.cancel(with: .goingAway, reason: nil) }
            socket.sendPing { error in if error == nil { answered.set() } }
        }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = true
        func set() { lock.withLock { value = true } }
        func take() -> Bool { lock.withLock { defer { value = false }; return value } }
    }

    private func handle(_ message: ServerMessage) async {
        switch message {
        case .hello: break
        case .reply(let id, let result, let error):
            waiting.removeValue(forKey: id)?.resume(returning: (result, error))
        case .log(let log, let offset, let data):
            await streams[log]?.received(data, at: offset)
        case .snapshot:
            state.apply(message)
            hasState = true
        case .task(let task):
            let old = self.task(task.id)?.status
            state.apply(message)
            // ponytail: only while the app runs; iOS suspends it soon after it leaves the screen. Push needs APNs.
            if let old, task.status.notifies(from: old) {
                let project = state.projects.first { $0.id == task.projectID }?.name ?? ""
                notifier.notify(title: project, body: "\(task.title) \(task.status.needsAttention ? "needs your attention" : "is ready for review").", taskID: task.id)
            }
        default:
            state.apply(message)
        }
    }

    private func send(_ message: ClientMessage) {
        socket?.send(.string(String(decoding: Wire.encode(message), as: UTF8.self))) { _ in }
    }

    // MARK: Commands

    /// Sends the command and shows what went wrong, if anything.
    @discardableResult
    /// `quietly`: a failure isn't shown, for things the user didn't ask for.
    private func perform(_ command: RemoteCommand, quietly: Bool = false) async -> RemoteResult? {
        if isDemo {
            if !quietly { lastError = Self.notInDemo }
            return nil
        }
        guard link == .online else {
            if !quietly { lastError = "Your Mac is offline." }
            return nil
        }
        let id = nextID
        nextID += 1
        let (result, error) = await withCheckedContinuation { continuation in
            waiting[id] = continuation
            send(.command(CommandRequest(id: id, command: command)))
        }
        if let error, !quietly { lastError = error }
        return result
    }

    static let notInDemo = "Not available in the demo. Connect to your Mac to use Shift."

    /// The new task, with the project's default agent. nil if it couldn't be started, having said why.
    func createTask(projectID: UUID, prompt: String, attachments: [String], baseBranch: String? = nil) async -> Int? {
        guard case .taskID(let id)? = await perform(.createTask(projectID: projectID, prompt: prompt, attachments: attachments, agent: nil,
                                                                baseBranch: baseBranch)) else { return nil }
        if id == nil { lastError = "Your Mac couldn't start this task." }
        return id
    }

    /// False if it didn't get through.
    @discardableResult
    func sendPrompt(taskID: Int, text: String, attachments: [String] = []) async -> Bool {
        await perform(.sendPrompt(taskID: taskID, text: text, attachments: attachments)) != nil
    }

    func answerApproval(taskID: Int, allow: Bool) async { await perform(.answerApproval(taskID: taskID, allow: allow)) }
    func stop(taskID: Int) async { await perform(.stop(taskID: taskID)) }
    func resume(taskID: Int) async { await perform(.resume(taskID: taskID)) }

    /// False if it didn't get through.
    @discardableResult
    func sendChat(projectID: UUID, text: String, attachments: [String] = []) async -> Bool {
        await perform(.sendChat(projectID: projectID, text: text, attachments: attachments)) != nil
    }

    func answerChatApproval(projectID: UUID, allow: Bool) async { await perform(.answerChatApproval(projectID: projectID, allow: allow)) }
    func stopChat(projectID: UUID) async { await perform(.stopChat(projectID: projectID)) }
    func newChat(projectID: UUID) async { await perform(.newChat(projectID: projectID)) }

    /// The run's task, nil if it couldn't start (its run log says why).
    func runScheduleNow(_ id: UUID) async -> Int? {
        guard case .taskID(let taskID)? = await perform(.runScheduleNow(scheduleID: id)) else { return nil }
        return taskID
    }

    func setSchedulePaused(_ id: UUID, _ paused: Bool) async { await perform(.setSchedulePaused(scheduleID: id, paused: paused)) }
    func saveScheduleDraft(_ id: UUID) async { await perform(.saveScheduleDraft(scheduleID: id)) }
    func discardScheduleDraft(_ id: UUID) async { await perform(.discardScheduleDraft(scheduleID: id)) }

    /// The new plan, drafted by the agent from `idea` (blank without one). nil if it couldn't be made, having said why.
    func createPlan(projectID: UUID, idea: String, attachments: [String]) async -> UUID? {
        guard case .planID(let id)? = await perform(.createPlan(projectID: projectID, idea: idea, attachments: attachments)) else { return nil }
        if id == nil { lastError = "Your Mac couldn't make this plan." }
        return id
    }

    /// The document as it is on the Mac now. nil if it couldn't be had.
    func planText(_ id: UUID) async -> String? {
        guard case .text(let text)? = await perform(.planText(planID: id), quietly: true) else { return nil }
        return text
    }

    func savePlanText(_ id: UUID, _ text: String) async { await perform(.savePlanText(planID: id, text: text)) }
    /// False if it didn't get through.
    @discardableResult
    func revisePlan(_ id: UUID, text: String, attachments: [String]) async -> Bool {
        await perform(.revisePlan(planID: id, text: text, attachments: attachments)) != nil
    }
    func stopPlan(_ id: UUID) async { await perform(.stopPlan(planID: id)) }
    func deletePlan(_ id: UUID) async { await perform(.deletePlan(planID: id)) }
    /// The task implementing it.
    func approvePlan(_ id: UUID) async -> Int? {
        guard case .taskID(let taskID)? = await perform(.approvePlan(planID: id)) else { return nil }
        return taskID
    }
    func addTags(planID: UUID, _ tags: String) async { await perform(.addPlanTags(planID: planID, tags: tags)) }
    func removeTag(planID: UUID, _ tag: String) async { await perform(.removePlanTag(planID: planID, tag: tag)) }

    /// A new schedule the Mac has filled in for this project (the chat drafted it), waiting to be saved.
    func scheduleDraft(projectID: UUID) -> Schedule? {
        guard let draft = state.scheduleDraft, draft.projectID == projectID, schedule(draft.id) == nil else { return nil }
        return draft
    }

    /// The project's base branch as this phone reaches it, once its server answers on the Mac.
    func baseURL(projectID: UUID) async -> URL? {
        guard case .url(let url?)? = await perform(.baseServerURL(projectID: projectID)), let port = url.port else { return nil }
        return pairing?.preview(port: port)
    }

    /// Whether the task has a dev server to preview. Servers start on demand, so a stopped one counts.
    func canPreview(_ task: TaskItem) -> Bool {
        guard !isDemo, !task.status.isClosed, let project = state.projects.first(where: { $0.id == task.projectID }) else { return false }
        return !project.isApp && !project.serversOff
    }

    /// The task's dev server, started first if it was stopped, as the Mac's server button does.
    /// Up to 30 seconds for it to answer; nil if it doesn't.
    func startPreview(taskID: Int) async -> URL? {
        if task(taskID)?.serverPID == nil { await perform(.restartServer(taskID: taskID)) }
        for _ in 0..<30 {
            if let url = task(taskID).flatMap(previewURL) {
                var request = URLRequest(url: url, timeoutInterval: 2)
                request.httpMethod = "HEAD"
                if (try? await URLSession.shared.data(for: request)) != nil { return url }
            }
            try? await Task.sleep(for: .seconds(1))
        }
        lastError = "The server didn't start. Its log is on your Mac."
        return nil
    }

    func merge(taskID: Int) async { await perform(.merge(taskID: taskID)) }
    func rename(taskID: Int, to title: String) async { await perform(.rename(taskID: taskID, title: title)) }
    func delete(taskID: Int) async { await perform(.delete(taskID: taskID)) }
    func archive(taskID: Int) async { await perform(.archive(taskID: taskID)) }
    func addTags(taskID: Int, _ tags: String) async { await perform(.addTags(taskID: taskID, tags: tags)) }
    func removeTag(taskID: Int, _ tag: String) async { await perform(.removeTag(taskID: taskID, tag: tag)) }

    func serverLog(taskID: Int) async -> String? {
        guard case .text(let text)? = await perform(.serverLog(taskID: taskID)) else { return nil }
        return text
    }

    func buildLog(taskID: Int, target: UUID) async -> String? {
        guard case .text(let text)? = await perform(.buildLog(taskID: taskID, target: target)) else { return nil }
        return text
    }
    func push(taskID: Int) async { await perform(.pushBranch(taskID: taskID)) }
    func push(projectID: UUID) async { await perform(.push(projectID: projectID)) }
    func resolveConflict(taskID: Int) async { await perform(.resolveConflict(taskID: taskID)) }
    func changeBase(taskID: Int, to base: String) async { await perform(.changeBase(taskID: taskID, to: base)) }
    func fixSyncConflict(taskID: Int) async { await perform(.fixSyncConflict(taskID: taskID)) }

    /// The files it conflicts in; empty if it worked or failed (that says why).
    func syncBase(taskID: Int) async -> [String] {
        guard case .files(let files)? = await perform(.syncBase(taskID: taskID)) else { return [] }
        return files
    }

    /// The files it conflicts in; empty if it worked or failed (that says why).
    func pull(projectID: UUID) async -> [String] {
        guard case .files(let files)? = await perform(.pull(projectID: projectID)) else { return [] }
        return files
    }

    func fixPullConflict(projectID: UUID) async -> Int? {
        guard case .taskID(let id)? = await perform(.fixPullConflict(projectID: projectID)) else { return nil }
        return id
    }

    /// The page to open it on, with the branch pushed.
    func pullRequestURL(taskID: Int) async -> URL? {
        guard case .url(let url)? = await perform(.pullRequestURL(taskID: taskID)) else { return nil }
        return url
    }

    /// Nothing to say if it fails, as from a Mac too old to know the command: the picker offers just the current base.
    func branches(projectID: UUID) async -> [String] {
        let earlier = lastError
        defer { lastError = earlier }
        guard case .files(let branches)? = await perform(.branches(projectID: projectID)) else { return [] }
        return branches
    }

    func changes(taskID: Int) async -> DiffSummary? {
        guard case .changes(let changes)? = await perform(.loadChanges(taskID: taskID), quietly: isDemo) else { return nil }
        return changes
    }

    func diff(taskID: Int) async -> [FileDiff]? {
        guard case .diff(let files)? = await perform(.loadDiff(taskID: taskID)) else { return nil }
        return files
    }

    /// Saves an image on the Mac. Its path there goes in a prompt's `attachments`.
    func upload(_ data: Data, name: String) async throws -> String {
        if isDemo { throw URLError(.notConnectedToInternet) }
        guard let pairing else { throw URLError(.notConnectedToInternet) }
        var request = URLRequest(url: pairing.url(path: Wire.attachmentsPath, query: [.init(name: "name", value: name)]))
        request.httpMethod = "POST"
        request.setValue("Bearer \(pairing.token)", forHTTPHeaderField: "Authorization")
        let (body, response) = try await URLSession.shared.upload(for: request, from: data)
        guard (response as? HTTPURLResponse)?.statusCode == 200, let uploaded = Wire.decode(AttachmentUploaded.self, from: body) else {
            throw URLError(.badServerResponse)
        }
        return uploaded.path
    }

    /// Fetches the project's icon from the Mac, once. A Mac too old to send it leaves the folder.
    func loadIcon(projectID: UUID) async {
        guard projectIcons[projectID] == nil, case .data(let data)? = await perform(.projectIcon(projectID: projectID), quietly: true) else { return }
        projectIcons[projectID] = data.flatMap { UIImage(data: $0, scale: 2) }
    }

    /// A task's screenshot, fetched from the Mac once. nil if it can't be had.
    func image(_ shot: TaskScreenshot) async -> UIImage? {
        if let image = screenshots[shot.id] { return image }
        guard let pairing else { return nil }
        let name = (shot.path as NSString).lastPathComponent
        var request = URLRequest(url: pairing.url(path: Wire.screenshotsPath, query: [.init(name: "name", value: name)]))
        request.setValue("Bearer \(pairing.token)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200, let image = UIImage(data: data) else { return nil }
        screenshots[shot.id] = image
        return image
    }

    /// An attached picture, by its path on the Mac, fetched once. nil if it isn't one, or the Mac doesn't serve it.
    func image(attachment path: String) async -> UIImage? {
        if let image = attachmentImages[path] { return image }
        guard let pairing else { return nil }
        let name = (path as NSString).lastPathComponent
        var request = URLRequest(url: pairing.url(path: Wire.attachmentsPath, query: [.init(name: "name", value: name)]))
        request.setValue("Bearer \(pairing.token)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200, let image = UIImage(data: data) else { return nil }
        attachmentImages[path] = image
        return image
    }

    // MARK: Queries

    func tasks(in projectID: UUID) -> [TaskItem] { state.tasks.filter { $0.projectID == projectID } }
    func task(_ id: Int) -> TaskItem? { state.tasks.first { $0.id == id } }
    /// Soonest next run first, as on the Mac; paused and finished ones last, by title.
    func schedules(in projectID: UUID) -> [Schedule] {
        (state.schedules ?? []).filter { $0.projectID == projectID }
            .sorted { ($0.nextRun() ?? .distantFuture, $0.title) < ($1.nextRun() ?? .distantFuture, $1.title) }
    }
    /// The tasks the Mac finds `query` in, its agent's replies and changed files included. nil: a Mac from before search.
    func searchTasks(projectID: UUID, query: String) async -> Set<Int>? {
        guard case .taskIDs(let ids)? = await perform(.searchTasks(projectID: projectID, query: query), quietly: true) else { return nil }
        return Set(ids)
    }
    func schedule(_ id: UUID) -> Schedule? { state.schedules?.first { $0.id == id } }
    /// Newest first, as on the Mac.
    func plans(in projectID: UUID) -> [Plan] {
        (state.plans ?? []).filter { $0.projectID == projectID }.sorted { $0.createdAt > $1.createdAt }
    }
    func plan(_ id: UUID) -> Plan? { state.plans?.first { $0.id == id } }
    /// What the agent is doing while it writes the plan. nil: it isn't.
    func planActivity(_ id: UUID) -> String? { state.planActivity?[id] }
    func chat(projectID: UUID) -> ProjectChat? { state.chats.first { $0.projectID == projectID } }

    /// The task's dev server, while it runs.
    func previewURL(_ task: TaskItem) -> URL? {
        guard let port = task.port, task.serverPID != nil else { return nil }
        return pairing?.preview(port: port)
    }

    // MARK: Transcripts

    /// Starts following the log, from where the phone last got to. Kept for next time: the parser holds the conversation.
    /// `fromEnd`: the first time, only its last part (`LogStream.window`), as a long chat's log is tens of megabytes
    /// the phone would have to fetch and read before showing the newest reply. `loadEarlier` reads back from there.
    func openLog(_ log: AgentLog, agent: AgentKind, fromEnd: Bool = false) -> LogStream {
        let stream = streams[log] ?? LogStream(agent: agent, fromEnd: fromEnd)
        streams[log] = stream
        stream.isOpen = true
        if link == .online { Task { await follow(log, stream) } }
        return stream
    }

    private func follow(_ log: AgentLog, _ stream: LogStream) async {
        if !stream.isLoaded {
            guard !stream.isFetching else { return } // Its fetch subscribes when done.
            stream.isFetching = true
            defer { stream.isFetching = false }
            let reply = await perform(.logBytes(log: log, before: nil, length: LogStream.window), quietly: true)
            if case .logBytes(let start, let data)? = reply {
                await stream.began(at: start, with: data)
            } else if link == .online {
                stream.began() // A Mac from before `logBytes`: the whole log, as before.
            } else {
                return // Tried again on reconnecting.
            }
        }
        if stream.isOpen, link == .online { send(.subscribe(log: log, from: stream.offset)) }
    }

    /// The window before what the stream has, if there is one.
    func loadEarlier(_ log: AgentLog) async {
        guard let stream = streams[log], stream.isLoaded, stream.start > 0, !stream.isFetching else { return }
        stream.isFetching = true
        defer { stream.isFetching = false }
        if case .logBytes(let start, let data)? = await perform(.logBytes(log: log, before: stream.start, length: LogStream.window),
                                                                quietly: true) {
            await stream.prepend(data, at: start)
        }
    }

    func closeLog(_ log: AgentLog) {
        streams[log]?.isOpen = false
        if link == .online { send(.unsubscribe(log: log)) }
    }
}

/// A log coming in from the Mac, read as a conversation with the same parser the Mac uses.
@MainActor
@Observable
final class LogStream {
    /// What a chat shows first, and loads more of at a time: a few turns of a Claude Code log.
    static let window = 1 << 20

    private(set) var turns: [TranscriptTurn] = []
    /// What it has of the log arrived: until then `turns` would show a part of it, or nothing.
    private(set) var isLoaded: Bool
    /// Where what it has of the log starts. Above 0: there's more before it.
    private(set) var start: UInt64 = 0
    @ObservationIgnored fileprivate var isOpen = false
    @ObservationIgnored fileprivate var isFetching = false
    @ObservationIgnored fileprivate private(set) var offset: UInt64 = 0
    @ObservationIgnored private var shown = 0
    @ObservationIgnored private var isFromStart = false
    @ObservationIgnored private let parser: Parser

    /// Off the main thread: a long log is a lot of JSON. Each answer is numbered, so a late one doesn't replace a newer.
    private actor Parser {
        private let agent: AgentKind
        private var parser: TranscriptParser
        private var count = 0
        /// The log from where the phone started reading it, to read again with what comes before. nil: from its start.
        private var kept: Data?

        init(agent: AgentKind) {
            self.agent = agent
            parser = TranscriptParser(agent: agent)
        }

        func feed(_ data: Data) -> (Int, [TranscriptTurn])? {
            kept?.append(data)
            guard parser.feed(data) else { return nil }
            count += 1
            return (count, parser.turns)
        }

        /// Reads it all again, `earlier` first, from `start`.
        /// ponytail: reads everything it has again each time; a parser that can start earlier if scrolling far back is slow.
        func prepend(_ earlier: Data, at start: UInt64) -> (Int, [TranscriptTurn]) {
            let all = earlier + (kept ?? Data())
            kept = all
            parser = TranscriptParser(agent: agent)
            // Cut inside a line: what's before the first newline is half of it.
            let whole = start == 0 ? all : all.firstIndex(of: 0x0A).map { Data(all[($0 + 1)...]) } ?? Data()
            _ = parser.feed(whole)
            count += 1
            return (count, parser.turns)
        }
    }

    fileprivate init(agent: AgentKind, fromEnd: Bool) {
        parser = Parser(agent: agent)
        isLoaded = !fromEnd
    }

    /// The log from its start, streamed whole by a Mac from before `logBytes`. Loaded once it has caught up: a chunk
    /// shorter than the Mac's (`received`), or nothing new for a second (an empty log, or one ending on a chunk's end).
    /// Until then the chat would show its prompts alone, then jump about as the rest arrives.
    fileprivate func began() {
        isFromStart = true
        Task { [weak self] in
            var last = UInt64.max
            while let self, !self.isLoaded, self.offset != last {
                last = self.offset
                try? await Task.sleep(for: .seconds(1))
            }
            self?.isLoaded = true
        }
    }

    /// Its last part, from `start`.
    fileprivate func began(at start: UInt64, with data: Data) async {
        offset = start + UInt64(data.count)
        await prepend(data, at: start)
        isLoaded = true
    }

    fileprivate func prepend(_ data: Data, at start: UInt64) async {
        show(await parser.prepend(data, at: start))
        self.start = start
    }

    fileprivate func received(_ data: Data, at start: UInt64) async {
        // Left over from before a reconnect, or already seen.
        guard start == offset else { return }
        offset += UInt64(data.count)
        if let new = await parser.feed(data) { show(new) }
        // The Mac's `RemoteServer.logChunk`: it sends less only at the log's end.
        if isFromStart, data.count < 256 << 10 { isLoaded = true }
    }

    private func show(_ new: (Int, [TranscriptTurn])) {
        guard new.0 > shown else { return }
        shown = new.0
        turns = new.1.filter { !$0.blocks.isEmpty || !$0.promptIDs.isEmpty || $0.text != nil }
    }
}

/// The pairing is a password: it stays on this device, and is readable once the phone was unlocked.
private enum Keychain {
    private static let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                               kSecAttrService as String: "com.fabiogiolito.shift.pairing"]

    static func load() -> Pairing? {
        var result: CFTypeRef?
        let search = query.merging([kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]) { $1 }
        guard SecItemCopyMatching(search as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return Wire.decode(Pairing.self, from: data)
    }

    static func save(_ pairing: Pairing) {
        delete()
        let item = query.merging([kSecValueData as String: Wire.encode(pairing),
                                  kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { $1 }
        SecItemAdd(item as CFDictionary, nil)
    }

    static func delete() {
        SecItemDelete(query as CFDictionary)
    }
}

/// Local notifications for task changes heard over the socket.
private final class Notifier: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    /// Called with the task id when the user taps a notification.
    @MainActor var onOpen: ((Int) -> Void)?

    override init() {
        super.init()
        let center = UNUserNotificationCenter.current()
        center.delegate = self
    }

    /// One per task: a newer one replaces the older.
    func notify(title: String, body: String, taskID: Int) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = ["taskID": taskID]
        let id = "task-\(taskID)"
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: [id])
        center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let taskID = response.notification.request.content.userInfo["taskID"] as? Int else { return }
        await MainActor.run { onOpen?(taskID) }
    }
}
