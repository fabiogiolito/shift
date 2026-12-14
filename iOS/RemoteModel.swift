import Foundation
import Observation
import Security
import ShiftProtocol
import UIKit
import UserNotifications

/// The Macs' live state as far as the phone knows, and their methods sent to them as commands. A copy of the parts of
/// `AppModel` the views read: nothing is stored, and with a Mac away nothing can be done with its projects.
/// One `ShiftClient` per paired Mac; the views read them merged, as if they were one.
@MainActor
@Observable
final class RemoteModel {
    typealias Link = ShiftClient.Link

    private(set) var clients: [ShiftClient] = []
    /// The sample projects in `Demo.json`, shown with no Mac: for App Review, and to look around before pairing.
    /// Nothing is sent anywhere. Not kept: the next launch is back to pairing.
    private var demo: RemoteSnapshot?
    var isDemo: Bool { demo != nil }
    /// A link opened from a Mac's QR code, until the user agrees to it.
    var proposedPairing: Pairing?
    var lastError: String?
    /// Each project's icon, once asked for. nil inside: it has none.
    private(set) var projectIcons: [UUID: UIImage?] = [:]

    /// A screenshot never changes once taken.
    @ObservationIgnored private var screenshots: [UUID: UIImage] = [:]
    @ObservationIgnored private var attachmentImages: [String: UIImage] = [:]

    /// A notification tapped on: RootView opens it once the task is known, then clears it.
    var openedTask: Int?

    init() {
        notifier.onOpen = { [weak self] in self?.openedTask = $0 }
        #if DEBUG
        // Screenshots for the App Store (scripts/ios-screenshots.sh).
        if ProcessInfo.processInfo.environment["SHIFT_DEMO"] != nil {
            startDemo()
            return
        }
        // scripts/build.sh launches a simulator build at its own Mac build, with no pairing.
        if let server = ProcessInfo.processInfo.environment["SHIFT_SERVER"], let direct = Pairing(shiftServer: server) {
            add(direct)
            return
        }
        #endif
        Keychain.load().forEach { add($0) }
    }

    var isPaired: Bool { !clients.isEmpty }

    /// Every Mac's state as one, as the views read it.
    /// ponytail: merged on every read; cache it if many Macs with many tasks ever make the phone slow.
    var state: RemoteSnapshot {
        if let demo { return demo }
        guard clients.count > 1 else { return clients.first?.state ?? RemoteSnapshot() }
        var merged = RemoteSnapshot()
        for state in clients.map(\.state) {
            merged.projects += state.projects
            merged.tasks += state.tasks
            merged.chats += state.chats
            merged.pullRequests.merge(state.pullRequests) { $1 }
            merged.builds.merge(state.builds) { $1 }
            merged.usage.merge(state.usage) { $1 }
            merged.chatApprovals.merge(state.chatApprovals) { $1 }
            merged.replyingChats.formUnion(state.replyingChats)
            if state.isOffline == true { merged.isOffline = true }
            merged.schedules = (merged.schedules ?? []) + (state.schedules ?? [])
            merged.scheduleDraft = merged.scheduleDraft ?? state.scheduleDraft
            merged.pushStates = (merged.pushStates ?? [:]).merging(state.pushStates ?? [:]) { $1 }
            merged.plans = (merged.plans ?? []) + (state.plans ?? [])
            merged.planActivity = (merged.planActivity ?? [:]).merging(state.planActivity ?? [:]) { $1 }
            // ponytail: one list per agent for every Mac; per Mac if they ever offer different models.
            if let models = state.models { merged.models = (merged.models ?? [:]).merging(models) { $1 } }
        }
        return merged
    }

    /// A snapshot arrived from at least one Mac.
    var hasState: Bool { isDemo || clients.contains(where: \.hasState) }

    /// All the Macs together: online if any is, refused or offline only if every one is.
    var link: Link {
        // Online, so its buttons work; `perform` answers them.
        if isDemo { return .online }
        let links = clients.map(\.link)
        if links.contains(.online) { return .online }
        if links.contains(.connecting) { return .connecting }
        if !links.isEmpty, links.allSatisfy({ $0 == .refused }) { return .refused }
        return .offline
    }

    /// The Mac that has the project.
    func client(projectID: UUID) -> ShiftClient? { clients.first { $0.state.projects.contains { $0.id == projectID } } }

    /// The project's Mac's link.
    func link(projectID: UUID) -> Link { client(projectID: projectID)?.link ?? link }

    /// The project's Mac's name, with more than one Mac paired.
    func machineName(projectID: UUID) -> String? {
        guard clients.count > 1 else { return nil }
        return client(projectID: projectID)?.displayName
    }

    /// Set on launch: shows banners with the app open too, as the Mac does. Asks for permission only from
    /// `allowNotifications()`, after saying why.
    @ObservationIgnored private let notifier = Notifier()
    /// Paired, and never asked or put off: shows why before iOS asks.
    private(set) var offersNotifications = false

    func checkNotifications() async {
        let undecided = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .notDetermined
        offersNotifications = undecided && isPaired && !UserDefaults.standard.bool(forKey: "notificationsDeclined")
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

    /// Adds the Mac, beside the others. Once it says which Mac it is, one already paired with that's still working is
    /// kept instead; one that was refused (revoked) is replaced.
    func pair(_ new: Pairing) {
        demo = nil
        clients.filter { $0.pairing.server == new.server }.forEach(forget)
        let client = add(new)
        save()
        Task { [weak self, weak client] in
            for _ in 0..<100 where client?.machine == nil && client?.link != .refused { try? await Task.sleep(for: .milliseconds(100)) }
            guard let self, let client, let machine = client.machine else { return }
            for other in self.clients where other !== client && other.machine == machine {
                if other.link == .refused {
                    self.forget(other)
                } else {
                    self.forget(client)
                    self.lastError = "This iPhone is already paired with \(client.displayName)."
                    return
                }
            }
        }
    }

    func forget(_ client: ShiftClient) {
        client.disconnect()
        clients.removeAll { $0 === client }
        save()
    }

    @discardableResult
    private func add(_ pairing: Pairing) -> ShiftClient {
        let client = ShiftClient(pairing: pairing, device: UIDevice.current.name)
        client.onTaskChanged = { [weak self, weak client] old, task in
            // ponytail: only while the app runs; iOS suspends it soon after it leaves the screen. Push needs APNs.
            guard let self, let client, let old, task.status.notifies(from: old) else { return }
            let project = client.state.projects.first { $0.id == task.projectID }?.name ?? ""
            self.notifier.notify(title: project, body: "\(task.title) \(task.status.needsAttention ? "needs your attention" : "is ready for review").",
                                 taskID: task.id)
        }
        clients.append(client)
        client.connect()
        return client
    }

    private func save() {
        #if DEBUG
        if ProcessInfo.processInfo.environment["SHIFT_SERVER"] != nil { return }
        #endif
        Keychain.save(clients.map(\.pairing))
    }

    func startDemo() {
        guard let url = Bundle.main.url(forResource: "Demo", withExtension: "json"), let data = try? Data(contentsOf: url) else { return }
        demo = RemoteSnapshot.demo(data)
    }

    /// Back to pairing.
    func endDemo() { demo = nil }

    // MARK: Connection

    /// Coming back to the foreground: don't wait out the delay before the next try.
    func reconnectNow() {
        clients.forEach { $0.reconnectNow() }
    }

    // MARK: Commands

    /// Sends the command to the Mac it's about and shows what went wrong, if anything.
    /// `quietly`: a failure isn't shown, for things the user didn't ask for.
    @discardableResult
    private func perform(_ command: RemoteCommand, quietly: Bool = false) async -> RemoteResult? {
        if isDemo {
            if !quietly { lastError = Self.notInDemo }
            return nil
        }
        guard let client = clients.first(where: { $0.owns(command) }) ?? (clients.count == 1 ? clients.first : nil) else {
            if !quietly { lastError = "That isn't on a Mac this iPhone is connected to." }
            return nil
        }
        let (result, error) = await client.perform(command)
        if let error, !quietly { lastError = error }
        return result
    }

    static let notInDemo = "Not available in the demo. Connect to your Mac to use Shift."

    /// The new task. `agent`, `model` ("" the agent's own default) and `permissions` nil are the project's.
    /// nil if it couldn't be started, having said why.
    func createTask(projectID: UUID, prompt: String, attachments: [String], baseBranch: String? = nil,
                    agent: AgentKind? = nil, model: String? = nil, permissions: AgentPermissions? = nil) async -> Int? {
        guard case .taskID(let id)? = await perform(.createTask(projectID: projectID, prompt: prompt, attachments: attachments, agent: agent,
                                                                baseBranch: baseBranch, model: model, permissions: permissions)) else { return nil }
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
        return client(projectID: projectID)?.pairing.preview(port: port)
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

    // MARK: Agent

    /// The agents installed on the project's Mac, with their models. nil: a Mac too old to say, which can't change them.
    func agentModels(projectID: UUID) -> [AgentKind: [AgentModel]]? {
        isDemo ? state.models : client(projectID: projectID)?.state.models
    }

    /// Its agents' usage, as the project's Mac reads it.
    func usage(projectID: UUID) -> [AgentKind: AgentUsage] {
        (isDemo ? nil : client(projectID: projectID)?.state.usage) ?? state.usage
    }

    func modelName(_ id: String?, for agent: AgentKind, projectID: UUID) -> String {
        guard let id, !id.isEmpty else { return "Default model" }
        return agentModels(projectID: projectID)?[agent]?.first { $0.id == id }?.name ?? id
    }

    func setAgent(taskID: Int, to agent: AgentKind, model modelID: String? = nil) async {
        await perform(.setAgent(taskID: taskID, agent: agent, model: modelID))
    }
    func setModel(taskID: Int, to model: String?) async { await perform(.setModel(taskID: taskID, model: model)) }
    func setPermissions(taskID: Int, to permissions: AgentPermissions) async {
        await perform(.setPermissions(taskID: taskID, permissions: permissions))
    }
    func setRestartsAfterLimit(taskID: Int, _ restarts: Bool) async {
        await perform(.setRestartsAfterLimit(taskID: taskID, restarts: restarts))
    }

    /// When a usage-limited task's limit resets, as the Mac reckons it: its agent's usage, or else the agent's message.
    /// May be in the past; nil when nothing says when.
    func limitResetsAt(_ task: TaskItem) -> Date? {
        guard task.isUsageLimited else { return nil }
        return usage(projectID: task.projectID)[task.agent]?.limitResetsAt
            ?? task.blockedReason.flatMap { TaskItem.limitReset(in: $0, after: task.prompts.last?.date ?? task.createdAt) }
    }

    // MARK: Project

    /// False if it couldn't be made, having said why.
    func createBranch(projectID: UUID, name: String, from source: String) async -> Bool {
        await perform(.createBranch(projectID: projectID, name: name, from: source)) != nil
    }

    /// The project's GitHub page. nil if it has none, having said so.
    func repositoryURL(projectID: UUID) async -> URL? {
        guard case .url(let url)? = await perform(.repositoryURL(projectID: projectID)) else { return nil }
        return url
    }

    func renameTag(projectID: UUID, _ tag: String, to name: String) async { await perform(.renameTag(projectID: projectID, tag: tag, to: name)) }
    func setTagColor(projectID: UUID, _ tag: String, _ color: TagColor) async {
        await perform(.setTagColor(projectID: projectID, tag: tag, color: color))
    }
    func deleteTag(projectID: UUID, _ tag: String) async { await perform(.deleteTag(projectID: projectID, tag: tag)) }

    /// False if it wasn't saved, having said why.
    func saveSchedule(_ schedule: Schedule) async -> Bool { await perform(.saveSchedule(schedule)) != nil }
    func deleteSchedule(_ id: UUID) async { await perform(.deleteSchedule(scheduleID: id)) }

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

    /// What merging the task into its base would do now, conflict markers and all.
    func mergeDiff(taskID: Int) async -> [FileDiff]? {
        guard case .diff(let files)? = await perform(.loadMergeDiff(taskID: taskID)) else { return nil }
        return files
    }

    /// The files it conflicts in with its base. Empty if it can't be had.
    func conflictedFiles(taskID: Int) async -> [String] {
        guard case .files(let files)? = await perform(.conflictedFiles(taskID: taskID), quietly: true) else { return [] }
        return files
    }

    /// A changed image as it was on the base and as it is now; nil for a side that doesn't exist. nil if it can't be had.
    func imageVersions(taskID: Int, path: String) async -> (before: UIImage?, after: UIImage?)? {
        guard case .images(let before, let after)? = await perform(.imageVersions(taskID: taskID, path: path), quietly: true) else { return nil }
        return (before.flatMap(UIImage.init(data:)), after.flatMap(UIImage.init(data:)))
    }

    /// Saves an image on the project's Mac. Its path there goes in a prompt's `attachments`.
    func upload(_ data: Data, name: String, projectID: UUID?) async throws -> String {
        guard let client = projectID.flatMap(client(projectID:)) ?? clients.first else { throw URLError(.notConnectedToInternet) }
        return try await client.upload(data, name: name)
    }

    /// Fetches the project's icon from the Mac, once. A Mac too old to send it leaves the folder.
    func loadIcon(projectID: UUID) async {
        guard projectIcons[projectID] == nil, case .data(let data)? = await perform(.projectIcon(projectID: projectID), quietly: true) else { return }
        projectIcons[projectID] = data.flatMap { UIImage(data: $0, scale: 2) }
    }

    /// A task's screenshot, fetched from the Mac once. nil if it can't be had.
    func image(_ shot: TaskScreenshot) async -> UIImage? {
        if let image = screenshots[shot.id] { return image }
        guard let image = await image(at: Wire.screenshotsPath, name: (shot.path as NSString).lastPathComponent) else { return nil }
        screenshots[shot.id] = image
        return image
    }

    /// An attached picture, by its path on the Mac, fetched once. nil if it isn't one, or the Mac doesn't serve it.
    func image(attachment path: String) async -> UIImage? {
        if let image = attachmentImages[path] { return image }
        guard let image = await image(at: Wire.attachmentsPath, name: (path as NSString).lastPathComponent) else { return nil }
        attachmentImages[path] = image
        return image
    }

    /// From whichever Mac has it. ponytail: asks each in turn; pass the Mac along if many Macs make it slow.
    private func image(at path: String, name: String) async -> UIImage? {
        for client in clients where client.link == .online {
            if let data = await client.download(path: path, name: name), let image = UIImage(data: data) { return image }
        }
        return nil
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
        client(projectID: task.projectID)?.previewURL(task)
    }

    // MARK: Transcripts

    private func client(log: AgentLog) -> ShiftClient? {
        clients.first { $0.owns(.logBytes(log: log, before: nil, length: 0)) } ?? clients.first
    }

    /// See `ShiftClient.openLog`.
    func openLog(_ log: AgentLog, agent: AgentKind, fromEnd: Bool = false) -> LogStream? {
        client(log: log)?.openLog(log, agent: agent, fromEnd: fromEnd)
    }

    func loadEarlier(_ log: AgentLog) async { await client(log: log)?.loadEarlier(log) }

    func closeLog(_ log: AgentLog) { client(log: log)?.closeLog(log) }
}

/// The pairings are passwords: they stay on this device, and are readable once the phone was unlocked.
private enum Keychain {
    private static let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                               kSecAttrService as String: "com.fabiogiolito.shift.pairing"]

    /// Every Mac paired with. Before several Macs, the item held one pairing.
    static func load() -> [Pairing] {
        var result: CFTypeRef?
        let search = query.merging([kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]) { $1 }
        guard SecItemCopyMatching(search as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return [] }
        return Wire.decode([Pairing].self, from: data) ?? Wire.decode(Pairing.self, from: data).map { [$0] } ?? []
    }

    static func save(_ pairings: [Pairing]) {
        SecItemDelete(query as CFDictionary)
        guard !pairings.isEmpty else { return }
        let item = query.merging([kSecValueData as String: Wire.encode(pairings),
                                  kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { $1 }
        SecItemAdd(item as CFDictionary, nil)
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
