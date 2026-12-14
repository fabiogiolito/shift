import AVFoundation
import PhotosUI
import ShiftProtocol
import SwiftUI
import UniformTypeIdentifiers

struct ProjectsView: View {
    @Environment(RemoteModel.self) private var model
    @Binding var selection: UUID?
    @State private var showsMacs = false

    var body: some View {
        Group {
            if !model.hasState {
                WaitingForMac()
            } else if model.state.projects.isEmpty {
                EmptyState("No Projects", systemImage: "folder", description: Text("Add a project in Shift on your Mac."))
            } else {
                List(model.state.projects, selection: $selection) { project in
                    NavigationLink(value: project.id) {
                        let tasks = model.tasks(in: project.id)
                        LabeledContent {
                            let waiting = tasks.filter(\.status.needsAttention).count
                            if waiting > 0 { Text(String(waiting)).monospacedDigit().foregroundStyle(.blue) }
                        } label: {
                            HStack(alignment: .firstLineCenter, spacing: 12) {
                                Group {
                                    if case let image?? = model.projectIcons[project.id] {
                                        Image(uiImage: image).resizable().scaledToFit()
                                            .clipShape(RoundedRectangle(cornerRadius: 6))
                                            // Keeps white icons from fusing with the background.
                                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator, lineWidth: 0.5))
                                            // The text's center sits above its x-height; this looks centered.
                                            .offset(y: 2)
                                    } else {
                                        Image(systemName: "folder").font(.system(size: 15)).foregroundStyle(.secondary)
                                    }
                                }
                                .frame(width: 28, height: 28)
                                .alignmentGuide(.firstLineCenter) { $0[VerticalAlignment.center] }
                                VStack(alignment: .leading) {
                                    Text(project.name)
                                        .alignmentGuide(.firstLineCenter) { $0[VerticalAlignment.center] }
                                    Text(Project.summary(of: tasks)).font(.subheadline)
                                        .runningShimmer(tasks.contains { $0.status == .working })
                                    if let machine = model.machineName(projectID: project.id) {
                                        Text(model.link(projectID: project.id) == .online ? machine : "\(machine) is offline")
                                            .font(.footnote).foregroundStyle(.secondary)
                                    }
                                }
                                .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
                            }
                        }
                    }
                    .opacity(model.link(projectID: project.id) == .online ? 1 : 0.5)
                    .task(id: model.link(projectID: project.id)) { await model.loadIcon(projectID: project.id) }
                }
                // Same room under the large title as the task list.
                .contentMargins(.top, 16, for: .scrollContent)
            }
        }
        // None while waiting for the Mac: the message is the whole screen.
        .navigationTitle(model.hasState ? "Projects" : "")
        .toolbar {
            Button("Macs", systemImage: "desktopcomputer") { showsMacs = true }
        }
        .sheet(isPresented: $showsMacs) { MacsView() }
    }
}

/// Before the first snapshot: what the phone is doing about the Mac, and what to check when it can't reach it.
private struct WaitingForMac: View {
    @Environment(RemoteModel.self) private var model

    var body: some View {
        switch model.link {
        case .refused:
            EmptyState("Your Mac Refused This iPhone", systemImage: "lock.laptopcomputer",
                       description: Text("If you revoked it in Shift > Settings > Devices, forget this Mac from the menu and pair again."))
        case .offline:
            EmptyState(title: "Can't Reach Your Mac", systemImage: "laptopcomputer.slash",
                       description: Text("Make sure your Mac is awake with Shift open, and Tailscale is on, on both devices.")) {
                // Its own paragraph, balanced apart from the first.
                BalancedText {
                    Text("Shift connects automatically when your Mac comes online.")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
            }
        case .connecting, .online:
            EmptyState(title: "Connecting to Your Mac", systemImage: "macbook.and.iphone",
                       description: Text("Your projects and tasks will show up here.")) {
                ProgressView()
            }
        }
    }
}

struct TaskListView: View {
    @Environment(RemoteModel.self) private var model
    let projectID: UUID
    @Binding var selection: DetailItem?
    /// Switches project, at the end of the title menu.
    var projectPicker: AnyView?
    @State private var isCreating = false
    @State private var isOpeningSite = false
    @State private var isPulling = false
    /// Files a pull of the base conflicted in, while the user picks what to do.
    @State private var pullConflicts: [String] = []
    @Environment(\.openURL) private var openURL
    @State private var search = ""
    /// Lowercased tag names to show tasks with; empty shows every task.
    @State private var tagFilter: Set<String> = []
    /// What the Mac found the search in: replies and changed files, which the phone doesn't have.
    @State private var macMatches: Set<Int> = []
    @State private var newSchedule: Schedule?
    @State private var managingTags = false
    @State private var showsUsage = false
    @State private var isOpeningGitHub = false
    /// The GitHub mark is a filled circle, drawn at 16pt: this sizes it to sit level with the toolbar's symbols.
    @ScaledMetric(relativeTo: .body) private var githubSize: CGFloat = 23

    var body: some View {
        let all = model.tasks(in: projectID).sorted { $0.id > $1.id }
        let tasks = all.filter(shows)
        // The Mac's sections, in its order: Review, Tasks, Plans, Scheduled, Recently Closed (its last ten).
        let review = tasks.filter { $0.status == .completed || $0.status == .conflict }
        let running = tasks.filter { [.working, .needsInput, .blocked].contains($0.status) }
        let closed = Array(tasks.filter(\.status.isClosed)
            .sorted { ($0.mergedAt ?? .distantPast) > ($1.mergedAt ?? .distantPast) }.prefix(10))
        let project = model.state.projects.first { $0.id == projectID }
        let schedules = model.schedules(in: projectID)
        let allPlans = model.plans(in: projectID)
        let plans = allPlans.filter(shows)
        let tagNames: [String] = project?.tagNames ?? []
        List(selection: $selection) {
            Group {
                if let project { Section { ChatRow(project: project) } }
                if !review.isEmpty {
                    Section("Review") { ForEach(review) { TaskRow(task: $0) } }
                }
                if !running.isEmpty {
                    Section("Tasks") { ForEach(running) { TaskRow(task: $0) } }
                }
                if !plans.isEmpty {
                    Section("Plans") { ForEach(plans) { PlanRow(plan: $0) } }
                }
                if !schedules.isEmpty {
                    Section("Scheduled") { ForEach(schedules) { ScheduleRow(schedule: $0) } }
                }
                if !closed.isEmpty {
                    Section("Recently Closed") {
                        ForEach(closed) { TaskRow(task: $0) }
                    }
                }
            }
            // Room around a row's content, so the selection's highlight doesn't hug it.
            .listRowInsets(EdgeInsets(top: 16, leading: 20, bottom: 16, trailing: 16))
        }
        // Room between the large title and the first group.
        .contentMargins(.top, 16, for: .scrollContent)
        // Hidden under the title until the list is pulled down: it starts scrolled just past the search field.
        // The tag filter sits at the end of the field: SwiftUI has no place beside it.
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .automatic))
        .background(HideSearchOnAppear(accessory: project.map { AnyView(filterMenu($0).labelStyle(.iconOnly)) }))
        .task(id: search) { await searchMac() }
        .onChange(of: tagNames) { _, names in tagFilter.formIntersection(names.map { $0.lowercased() }) }
        .overlay {
            if tasks.isEmpty && plans.isEmpty && !(all.isEmpty && allPlans.isEmpty) {
                EmptyState("No Matching Tasks", systemImage: "line.3.horizontal.decrease.circle",
                           description: Text(search.isEmpty ? "No tasks have the chosen tags." : "No tasks match the search."))
            } else if tasks.isEmpty && plans.isEmpty && schedules.isEmpty {
                EmptyState(title: "No Tasks", systemImage: "tray", description: Text("Start one here or in Shift on your Mac.")) {
                    Button("New Task") { isCreating = true }.buttonStyle(.borderedProminent)
                }
            }
        }
        .navigationTitle(project?.name ?? "Tasks")
        .toolbar {
            // Push and preview act on the project, so they share a capsule; a new task is its own thing.
            ToolbarItemGroup {
                // There whenever the project has a remote: one menu to pull from it and push to it, with the count of
                // commits its merged tasks left to push.
                if let push = model.state.pushStates?[projectID], let project {
                    Menu {
                        Button("Pull from \(push.remote)/\(project.baseBranch)", systemImage: "arrow.down") {
                            isPulling = true
                            Task { pullConflicts = await model.pull(projectID: projectID); isPulling = false }
                        }
                        .disabled(isPulling || push.isPushing)
                        Button(push.unpushed == 0 ? "Push to \(push.remote): nothing to push" : push.title, systemImage: "arrow.up") {
                            Task { await model.push(projectID: projectID) }
                        }
                        .disabled(push.unpushed == 0 || push.isPushing || isPulling)
                    } label: {
                        HStack(spacing: 4) {
                            if isPulling || push.isPushing { ProgressView() } else { Image("github").resizable().scaledToFit().frame(width: githubSize, height: githubSize) }
                            if push.unpushed > 0 { Text(String(push.unpushed)).monospacedDigit() }
                        }
                    }
                    .accessibilityLabel(push.unpushed > 0 ? "\(push.remote), \(push.unpushed) to push" : push.remote)
                }
                if let project, !project.isApp {
                    Button(action: openSite) {
                        if isOpeningSite { ProgressView() } else { Label("Open \(project.baseBranch)", systemImage: "globe") }
                    }
                    .disabled(isOpeningSite)
                }
            }
            ToolbarSpacer(.fixed)
            ToolbarItem { Button("New Task", systemImage: "plus") { isCreating = true } }
        }
        // The project's own actions, in its title's menu: the toolbar has no room left on a phone.
        .toolbarTitleMenu {
            if let project { projectActions(project) }
            if let projectPicker {
                Divider()
                projectPicker
            }
        }
        .sheet(item: $newSchedule) { ScheduleForm(draft: $0, isNew: true) }
        .sheet(isPresented: $managingTags) { TagsView(projectID: projectID) }
        .sheet(isPresented: $showsUsage) {
            if let project { UsageView(projectID: projectID, agent: project.defaultAgent) }
        }
        .alert("Pulling \(project?.baseBranch ?? "") conflicts",
               isPresented: Binding(get: { !pullConflicts.isEmpty }, set: { if !$0 { pullConflicts = [] } })) {
            Button("Fix with Agent") { Task { await model.fixPullConflict(projectID: projectID) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Conflicting files:\n\(pullConflicts.joined(separator: "\n"))\n\nNothing was changed. A new task's agent can merge the remote's \(project?.baseBranch ?? "") and resolve it, then you merge that task.")
        }
        .navigationDestination(isPresented: $isCreating) { NewTaskView(projectID: projectID) }
        #if DEBUG
        // SHIFT_OPEN `…,new`: the new task screen, for screenshots.
        .onAppear { if ProcessInfo.processInfo.environment["SHIFT_OPEN"]?.split(separator: ",").contains("new") == true { isCreating = true } }
        #endif
    }

    private func searchMac() async {
        guard !search.trimmingCharacters(in: .whitespaces).isEmpty else { return macMatches = [] }
        // Waits for typing to pause: the Mac reads every task's log to answer.
        try? await Task.sleep(for: .milliseconds(300))
        guard !Task.isCancelled, let found = await model.searchTasks(projectID: projectID, query: search) else { return }
        macMatches = found
    }

    private func shows(_ task: TaskItem) -> Bool {
        let tagged = tagFilter.isEmpty || (task.tags ?? []).contains { tagFilter.contains($0.lowercased()) }
        return tagged && (task.matches(search) || macMatches.contains(task.id))
    }

    private func shows(_ plan: Plan) -> Bool {
        let tagged = tagFilter.isEmpty || (plan.tags ?? []).contains { tagFilter.contains($0.lowercased()) }
        let query = search.trimmingCharacters(in: .whitespaces)
        return tagged && (query.isEmpty || plan.title.localizedStandardContains(query))
    }

    private func filterMenu(_ project: Project) -> some View {
        Menu {
            if project.tagNames.isEmpty {
                Text("No tags. Hold a task to tag it.")
            }
            ForEach(project.tagNames, id: \.self) { name in
                Toggle(isOn: Binding { tagFilter.contains(name.lowercased()) } set: {
                    if $0 { tagFilter.insert(name.lowercased()) } else { tagFilter.remove(name.lowercased()) }
                }) {
                    Label { Text(name) } icon: {
                        Image(systemName: "circle.fill").foregroundStyle(project.color(ofTag: name).color)
                    }
                }
            }
            if !tagFilter.isEmpty {
                Divider()
                Button("Clear", role: .destructive) { tagFilter = [] }
            }
        } label: {
            Label("Filter", systemImage: tagFilter.isEmpty ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
        }
        // Stays open, so several tags can be picked in one go.
        .menuActionDismissBehavior(.disabled)
        .accessibilityLabel("Filter by tag")
    }

    /// What the Mac has for the project in its menus: a new schedule, its tags, its agents' usage, its GitHub page.
    @ViewBuilder private func projectActions(_ project: Project) -> some View {
        let online = model.link(projectID: projectID) == .online
        Section {
            Button("New Schedule…", systemImage: "calendar.badge.plus") { newSchedule = Schedule.blank(in: project) }
                .disabled(!online)
            Button("Tags…", systemImage: "tag") { managingTags = true }
                .disabled(!online || project.tagNames.isEmpty)
            if model.usage(projectID: projectID).values.contains(where: { !$0.windows.isEmpty }) {
                Button("Usage Limits", systemImage: "gauge.with.dots.needle.33percent") { showsUsage = true }
            }
            Button("Open on GitHub", systemImage: "arrow.up.right.square") {
                isOpeningGitHub = true
                Task {
                    if let url = await model.repositoryURL(projectID: projectID) { openURL(url) }
                    isOpeningGitHub = false
                }
            }
            .disabled(!online || isOpeningGitHub)
        }
    }

    private func openSite() {
        isOpeningSite = true
        Task {
            if let url = await model.baseURL(projectID: projectID) { openURL(url) }
            isOpeningSite = false
        }
    }
}

/// Pinned to the top of the list, like on the Mac.
private struct ChatRow: View {
    @Environment(RemoteModel.self) private var model
    let project: Project

    var body: some View {
        NavigationLink(value: DetailItem.chat(project.id)) {
            LabeledContent {
                if model.state.chatApprovals[project.id] != nil {
                    Image(systemName: "hand.raised.fill").foregroundStyle(.blue).accessibilityLabel("Waiting for you")
                } else if model.state.replyingChats.contains(project.id) {
                    ProgressView()
                }
            } label: {
                Label("Chat", systemImage: "bubble.left.and.text.bubble.right")
            }
        }
    }
}

/// The project's one conversation with its agent. Not a task.
struct ChatView: View {
    @Environment(RemoteModel.self) private var model
    let project: Project
    @State private var stream: LogStream?
    @State private var confirmingNew = false
    @State private var scroll = ScrollPosition(edge: .bottom)
    /// Scrolled back from the newest message: new ones don't pull the view down.
    @State private var scrolledUp = false
    /// The top is in view, with more of the chat before it to load.
    @State private var showsTop = false

    var body: some View {
        let chat = model.chat(projectID: project.id)
        let replying = model.state.replyingChats.contains(project.id)
        let draft: Schedule? = model.scheduleDraft(projectID: project.id)
        ScrollView {
            messages(chat: chat, replying: replying, draft: draft)
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        // Only on open: anchored at the bottom, growth would move the text while scrolled back to read it.
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .scrollPosition($scroll)
        // On send, the new message and "Working…" in view.
        .onChange(of: chat?.prompts.count) { withAnimation { scroll.scrollTo(edge: .bottom) } }
        .onChange(of: replying) { if replying { withAnimation { scroll.scrollTo(edge: .bottom) } } }
        // Follows whatever arrives, unless scrolled back to read: the log loading on open too, which can come in
        // pieces and lay out late, so it opens on the newest message.
        // Back to where the earlier part was loaded: the next part before it, holding still what was at the top.
        .task(id: showsTop ? stream?.start : nil) {
            guard showsTop, let stream, let chat else { return }
            let before = stream.turns.count
            await model.loadEarlier(.chat(chat.id))
            // The turn that was first, now after those added. Its id changed: the log was read again from earlier.
            let added = stream.turns.count - before
            if scrolledUp, added > 0, added < stream.turns.count {
                scroll.scrollTo(id: "turn-\(stream.turns[added].id)", anchor: .top)
            }
        }
        .onScrollGeometryChange(for: [CGFloat].self) { geo in
            [geo.contentSize.height, geo.contentSize.height + geo.contentInsets.bottom - geo.visibleRect.maxY]
        } action: { old, new in
            if !scrolledUp && new[0] > old[0] {
                scroll.scrollTo(edge: .bottom)
            } else {
                // Even a little: scrolled back to read what's arriving, it holds still.
                scrolledUp = new[1] > 20
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .overlay {
            if chat == nil {
                EmptyState("Chat About \(project.name)", systemImage: "bubble.left.and.text.bubble.right",
                           description: Text("Ask about any task and plan with the agent. It can start tasks, follow them and merge them when you ask."))
            }
        }
        .safeAreaBar(edge: .bottom) {
            PromptBar(placeholder: "Ask or tell the agent anything…", commands: [.task, .schedule], projectID: project.id) {
                await model.sendChat(projectID: project.id, text: $0, attachments: $1)
            }
        }
        .navigationTitle("Chat")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if replying {
                Button("Stop", systemImage: "stop.fill") { Task { await model.stopChat(projectID: project.id) } }
            }
            Button("New Chat", systemImage: "square.and.pencil") { confirmingNew = true }.disabled(chat == nil)
        }
        .confirmationDialog("Start a new chat?", isPresented: $confirmingNew) {
            Button("New Chat", role: .destructive) { Task { await model.newChat(projectID: project.id) } }
        } message: {
            Text("This conversation is deleted, and the agent won't remember it.")
        }
        // A first message and New Chat both change which log this is.
        .task(id: chat?.id) {
            stream = chat.flatMap { model.openLog(.chat($0.id), agent: $0.agent ?? project.defaultAgent, fromEnd: true) }
        }
        .onChange(of: chat?.id) { old, _ in
            if let old { model.closeLog(.chat(old)) }
        }
        .onDisappear {
            if let chat { model.closeLog(.chat(chat.id)) }
        }
    }

    private func messages(chat: ProjectChat?, replying: Bool, draft: Schedule?) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            if let stream, stream.start > 0 {
                ProgressView().frame(maxWidth: .infinity)
                    .onScrollVisibilityChange(threshold: 0.01) { showsTop = $0 }
            }
            // Until the newest part of the log arrives, its prompts alone would show, all at the end.
            if chat != nil, stream?.isLoaded != true {
                ProgressView().frame(maxWidth: .infinity)
            } else {
                Conversation(prompts: chat?.prompts ?? [], turns: stream?.turns ?? [], isWhole: stream?.start ?? 0 == 0)
            }
            if let request = model.state.chatApprovals[project.id] {
                Label { Text(.init("Wants to \(request)")) } icon: { Image(systemName: "hand.raised.fill") }
                    .foregroundStyle(.blue)
                HStack {
                    Button("Allow") { Task { await model.answerChatApproval(projectID: project.id, allow: true) } }
                        .buttonStyle(.borderedProminent)
                    Button("Deny", role: .destructive) { Task { await model.answerChatApproval(projectID: project.id, allow: false) } }
                        .buttonStyle(.bordered)
                }
            } else if replying {
                Label { Text(model.state.isOffline == true ? TaskItem.offlineActivity : "Working…") } icon: { ProgressView() }.foregroundStyle(.secondary)
            }
            // What the chat drafted, last: under its reply, to save from here.
            if let draft { ScheduleDraftCard(draft: draft) }
        }
    }
}

/// The first prompt, and then the task it started, in place: going back from it leads to the list.
private struct NewTaskView: View {
    @Environment(RemoteModel.self) private var model
    let projectID: UUID
    @State private var taskID: Int?
    /// Sent `/plan …`: the plan, shown in place as a task would be.
    @State private var planID: UUID?
    /// The branch it starts from, if not the project's.
    @State private var base: String?
    @State private var branches: [String] = []
    /// Sent `/schedule …`: the chat drafts it, and the schedule form opens on the Mac.
    @State private var showsChat = false
    /// The task's own agent, model ("" the agent's default) and permissions, if picked; nil: the project's.
    @State private var agent: AgentKind?
    @State private var modelID: String?
    @State private var permissions: AgentPermissions?
    @State private var namingBranch = false
    @State private var branchName = ""

    var body: some View {
        // The Mac's reply can come just ahead of the task itself.
        if let taskID, model.task(taskID) != nil {
            TaskDetailView(taskID: taskID)
        } else if let planID, model.plan(planID) != nil {
            PlanDetailView(planID: planID)
        } else if showsChat, let project = model.state.projects.first(where: { $0.id == projectID }) {
            ChatView(project: project)
        } else {
            Color.clear
                .safeAreaBar(edge: .bottom) {
                    PromptBar(placeholder: "What should it do?", focusesOnAppear: true, commands: [.plan, .schedule],
                              accessory: AnyView(HStack(spacing: 0) { agentMenu; branchMenu }), projectID: projectID) { text, attachments in
                        // As on the Mac: a plan to review before any task, drafted from the idea; blank without one.
                        if let idea = Prompt.command("plan", text) {
                            planID = await model.createPlan(projectID: projectID, idea: idea, attachments: attachments)
                            return planID != nil
                        }
                        // As on the Mac: the words go to the project chat, whose agent asks what's missing and opens the
                        // schedule form there. Alone, it would open an empty form on the Mac, out of sight: it needs words.
                        if let words = Prompt.command("schedule", text) {
                            guard !words.isEmpty else { return false }
                            showsChat = await model.sendChat(projectID: projectID, text: text, attachments: attachments)
                            return showsChat
                        }
                        taskID = await model.createTask(projectID: projectID, prompt: text, attachments: attachments, baseBranch: base,
                                                        agent: agent, model: modelID, permissions: permissions)
                        return taskID != nil
                    }
                }
                .navigationTitle("New Task")
                .navigationBarTitleDisplayMode(.inline)
                .task(id: model.link) {
                    if model.link == .online { branches = await model.branches(projectID: projectID) }
                }
                .alert("New Branch", isPresented: $namingBranch) {
                    TextField("Name", text: $branchName).autocorrectionDisabled().textInputAutocapitalization(.never)
                    Button("Create") { createBranch() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("From \(base ?? project?.baseBranch ?? ""). New tasks start from it.")
                }
        }
    }

    private var project: Project? { model.state.projects.first { $0.id == projectID } }

    @ViewBuilder private var agentMenu: some View {
        if let project {
            let agent = agent ?? project.defaultAgent
            AgentMenu(projectID: projectID, agent: agent, modelID: modelID ?? project.models[agent] ?? "",
                      permissions: permissions ?? project.permissions) { kind, id in
                self.agent = kind
                modelID = id
            } onPermissions: { permissions = $0 }
        }
    }

    private func createBranch() {
        let name = branchName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let project else { return }
        let source = base ?? project.baseBranch
        Task {
            if await model.createBranch(projectID: projectID, name: name, from: source) {
                branches = await model.branches(projectID: projectID)
                base = name
            }
        }
    }

    @ViewBuilder private var branchMenu: some View {
        if let project = model.state.projects.first(where: { $0.id == projectID }) {
            let current = base ?? project.baseBranch
            Menu {
                // The current one is always offered, so the picker is valid before branches load.
                Picker("Starts From", selection: Binding(get: { current }, set: { base = $0 })) {
                    ForEach(branches.contains(current) ? branches : [current] + branches, id: \.self) { Text($0) }
                }
                Divider()
                Button("New Branch…", systemImage: "plus") { branchName = ""; namingBranch = true }
                    .disabled(model.link(projectID: projectID) != .online)
            } label: {
                HStack(spacing: 4) {
                    Image("Branch")
                    Text(current).lineLimit(1)
                }
                .font(.subheadline)
                .foregroundStyle(Color.secondary)
                .padding(.horizontal, 6)
                .frame(height: 30)
            }
            .accessibilityLabel("Starts from \(current)")
        }
    }
}

private struct TaskRow: View {
    let task: TaskItem
    @Environment(RemoteModel.self) private var model
    @Environment(\.openURL) private var openURL
    @State private var log: TaskLog?
    @State private var renaming = false
    @State private var addingTag = false
    @State private var confirmingDelete = false
    @State private var text = ""
    @State private var newSchedule: Schedule?

    var body: some View {
        NavigationLink(value: DetailItem.task(task.id)) {
            HStack(alignment: .firstLineCenter, spacing: 12) {
                StatusIcon(status: task.status, size: 18, pullRequestOpen: model.state.pullRequests[task.id]?.state == .open,
                           mergedByPullRequest: task.mergedPullRequest != nil, paused: task.isUsageLimited)
                    .alignmentGuide(.firstLineCenter) { $0[VerticalAlignment.center] }
                VStack(alignment: .leading, spacing: 2) {
                    // A title can wrap: center on its first line, a little above the baseline.
                    Text(task.title).lineLimit(2).lineSpacing(-2) // Not .lineHeight(.tight): it clips g, p and y.
                        .alignmentGuide(.firstLineCenter) { $0[.firstTextBaseline] - 6 }
                    if task.tags?.isEmpty == false { TaskTags(tags: task.tags, project: model.state.projects.first { $0.id == task.projectID }) }
                    Text(task.status == .working ? (model.state.isOffline == true ? TaskItem.offlineActivity : nil) ?? task.activity ?? task.status.label : task.status.label)
                        .font(.footnote).foregroundStyle(.secondary).lineLimit(model.state.isOffline == true ? 2 : 1)
                }
            }
        }
        .contextMenu { if model.link == .online { menu } }
        .sheet(item: $log) { LogSheet(log: $0, taskID: task.id) }
        .sheet(item: $newSchedule) { ScheduleForm(draft: $0, isNew: true) }
        .alert("Rename Task", isPresented: $renaming) {
            TextField("Name", text: $text)
            Button("Rename") { Task { await model.rename(taskID: task.id, to: text) } }
            Button("Cancel", role: .cancel) {}
        }
        .alert("New Tag", isPresented: $addingTag) {
            TextField("Name", text: $text)
            Button("Add") { Task { await model.addTags(taskID: task.id, text) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Separate several tags with commas.")
        }
        .confirmationDialog("Delete “\(task.title)”?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete Task", role: .destructive) { Task { await model.delete(taskID: task.id) } }
        } message: {
            Text("Its changes are discarded without merging.")
        }
    }

    /// What its status offers, as in the task, then the Mac's context menu, without what only works there (Open In).
    @ViewBuilder private var menu: some View {
        let project = model.state.projects.first { $0.id == task.projectID }
        if let project {
            ForEach(model.actions(for: task, in: project, openURL: openURL), id: \.title) { action in
                Button(action.title, systemImage: action.systemImage) { Task { await action.run() } }
            }
        }
        if model.canPreview(task) {
            Button("Preview", systemImage: "safari") { Task { if let url = await model.startPreview(taskID: task.id) { openURL(url) } } }
        }
        if task.status == .working || task.approvalRequest != nil {
            Button("Stop", systemImage: "stop.fill") { Task { await model.stop(taskID: task.id) } }
        }
        if task.canResume {
            Button("Resume", systemImage: "play.fill") { Task { await model.resume(taskID: task.id) } }
        }
        Divider()
        if !task.status.isClosed, let project {
            if project.runsApp {
                Button("App Log", systemImage: "doc.text") { log = .app }
            }
            if project.isApp {
                let built = project.targets.filter { $0.kind != .run }
                let title = { (target: BuildTarget) in built.count > 1 ? "Build Log: \(target.name)" : "Build Log" }
                ForEach(built) { target in
                    Button(title(target), systemImage: "hammer") { log = .build(target.id, title: title(target)) }
                }
            }
            Button("Archive Task", systemImage: "archivebox") { Task { await model.archive(taskID: task.id) } }
        }
        if let project {
            Menu("Tags", systemImage: "tag") {
                ForEach(project.tagNames, id: \.self) { name in
                    Toggle(name, isOn: Binding {
                        task.tags?.contains { $0.caseInsensitiveCompare(name) == .orderedSame } == true
                    } set: { on in
                        Task { on ? await model.addTags(taskID: task.id, name) : await model.removeTag(taskID: task.id, name) }
                    })
                }
                Button("New Tag…", systemImage: "plus") { text = ""; addingTag = true }
            }
        }
        if let project, !task.prompts.isEmpty {
            Button("Create Schedule from This…", systemImage: "calendar.badge.plus") { newSchedule = Schedule.draft(from: task, in: project) }
        }
        Button("Rename Task…", systemImage: "pencil") { text = task.title; renaming = true }
        Button("Delete Task…", systemImage: "trash", role: .destructive) { confirmingDelete = true }
    }
}

/// The project's tags, as the Mac's tag list: rename one, change its color, or take it off every task and plan.
private struct TagsView: View {
    @Environment(RemoteModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let projectID: UUID
    @State private var renaming: String?
    @State private var newName = ""
    @State private var deleting: String?

    var body: some View {
        let project = model.state.projects.first { $0.id == projectID }
        NavigationStack {
            List {
                ForEach(project?.tagNames ?? [], id: \.self) { tag in
                    HStack {
                        Menu {
                            Picker("Color", selection: Binding { project?.color(ofTag: tag) ?? .gray } set: { color in
                                Task { await model.setTagColor(projectID: projectID, tag, color) }
                            }) {
                                ForEach(TagColor.allCases, id: \.self) { color in
                                    Label { Text(color.rawValue.capitalized) } icon: {
                                        Image(systemName: "circle.fill").foregroundStyle(color.color)
                                    }
                                    .tag(color)
                                }
                            }
                        } label: {
                            Image(systemName: "circle.fill").foregroundStyle((project?.color(ofTag: tag) ?? .gray).color)
                                .frame(width: 30, height: 30)
                        }
                        .accessibilityLabel("Color of \(tag)")
                        Text(tag)
                        Spacer()
                        let count = model.tasks(in: projectID).filter { $0.has(tag) }.count
                            + model.plans(in: projectID).filter { ($0.tags ?? []).contains { $0.caseInsensitiveCompare(tag) == .orderedSame } }.count
                        Text(String(count)).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .contentShape(.rect)
                    .onTapGesture { newName = tag; renaming = tag }
                    .swipeActions {
                        Button("Delete", systemImage: "trash", role: .destructive) { deleting = tag }
                        Button("Rename", systemImage: "pencil") { newName = tag; renaming = tag }
                    }
                    .contextMenu {
                        Button("Rename…", systemImage: "pencil") { newName = tag; renaming = tag }
                        Button("Delete…", systemImage: "trash", role: .destructive) { deleting = tag }
                    }
                }
            }
            .overlay {
                if project?.tagNames.isEmpty != false {
                    EmptyState("No Tags", systemImage: "tag", description: Text("Hold a task to tag it."))
                }
            }
            .navigationTitle("Tags")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done", systemImage: "checkmark") { dismiss() } }
            .disabled(model.link(projectID: projectID) != .online)
            .alert("Rename “\(renaming ?? "")”", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Name", text: $newName)
                Button("Rename") { if let tag = renaming { Task { await model.renameTag(projectID: projectID, tag, to: newName) } } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Every task and plan with it changes. A name the project already has merges the two.")
            }
            .confirmationDialog("Delete “\(deleting ?? "")”?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                                titleVisibility: .visible) {
                Button("Delete Tag", role: .destructive) { if let tag = deleting { Task { await model.deleteTag(projectID: projectID, tag) } } }
            } message: {
                Text("It comes off every task and plan in the project.")
            }
        }
    }
}

private extension TaskItem {
    func has(_ tag: String) -> Bool { (tags ?? []).contains { $0.caseInsensitiveCompare(tag) == .orderedSame } }
}

/// A task's App Log or a Build Log, from its context menu.
private enum TaskLog: Hashable, Identifiable {
    case app
    case build(UUID, title: String)
    var id: Self { self }
    var title: String {
        switch self {
        case .app: "App Log"
        case .build(_, let title): title
        }
    }
}

private struct LogSheet: View {
    @Environment(RemoteModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let log: TaskLog
    let taskID: Int
    @State private var text: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(text.map { $0.isEmpty ? "No output." : $0 } ?? "Loading…")
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            // The latest output, where errors are, is at the end.
            .defaultScrollAnchor(.bottom)
            .navigationTitle(log.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let text, !text.isEmpty { ShareLink(item: text) }
                Button("Done", systemImage: "checkmark") { dismiss() }
            }
        }
        .task {
            text = switch log {
            case .app: await model.serverLog(taskID: taskID) ?? ""
            case .build(let target, _): await model.buildLog(taskID: taskID, target: target) ?? ""
            }
        }
    }
}

struct TaskDetailView: View {
    @Environment(RemoteModel.self) private var model
    @Environment(\.openURL) private var openURL
    let taskID: Int
    @State private var stream: LogStream?
    @State private var startingPreview = false
    @State private var changes: DiffSummary?
    @State private var openPrompt: Prompt?
    @State private var scroll = ScrollPosition(edge: .top)
    @State private var height: CGFloat = 0

    var body: some View {
        if let task = model.task(taskID) {
            let responses = TranscriptTurn.responses(to: task.prompts, in: stream?.turns ?? [])
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text(task.title).font(.title3.bold())
                    if let about = task.summary ?? task.description { MarkdownText(text: about) }
                    if task.tags?.isEmpty == false { TaskTags(tags: task.tags, project: model.state.projects.first { $0.id == task.projectID }, large: true) }
                    TaskStatusView(task: task)
                    TaskOrigin(task: task)
                    let project = model.state.projects.first { $0.id == task.projectID }
                    if let shots = task.screenshots, !shots.isEmpty { ScreenshotsRow(shots: shots.reversed()) }
                    if let changes, !changes.files.isEmpty {
                        ChangesRow(taskID: taskID, changes: changes, conflicts: task.status == .conflict,
                                   base: project.map(task.base(in:)) ?? "")
                    }
                    // As on the Mac: the main action, then the preview, each as wide as its label.
                    let hasActions = project.map { !model.actions(for: task, in: $0, openURL: openURL).isEmpty } ?? false
                    if hasActions || model.canPreview(task) {
                        HStack {
                            if hasActions, let project { TaskActions(task: task, project: project) }
                            if model.canPreview(task) {
                                Button("Preview", systemImage: "safari") {
                                    startingPreview = true
                                    Task {
                                        if let url = await model.startPreview(taskID: taskID) { openURL(url) }
                                        startingPreview = false
                                    }
                                }
                                .buttonStyle(.glass)
                                .disabled(startingPreview)
                            }
                        }
                    }
                    PromptList(prompts: task.prompts) { openPrompt = $0 }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollPosition($scroll)
            .onChange(of: task.prompts.count) { scroll.scrollTo(edge: .top) }
            .scrollDismissesKeyboard(.interactively)
            .safeAreaBar(edge: .bottom) {
                if ResponsePanel.shows(task) {
                    ResponsePanel(task: task, maxHeight: height * 0.5)
                        .id([task.question, task.blockedReason])
                } else if !task.status.isClosed {
                    PromptBar(projectID: task.projectID) { await model.sendPrompt(taskID: taskID, text: $0, attachments: $1) }
                }
            }
            // Measured outside the bottom bar, as on the Mac.
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if task.status == .working || task.approvalRequest != nil {
                    Button("Stop", systemImage: "stop.fill") { Task { await model.stop(taskID: taskID) } }
                }
                // As the Mac's footer: for the task's next prompt.
                if !task.status.isClosed, let project = model.state.projects.first(where: { $0.id == task.projectID }) {
                    AgentMenu(projectID: task.projectID, agent: task.agent, modelID: task.model ?? "",
                              permissions: task.permissions ?? project.permissions, keepsAgent: task.status == .working,
                              showsName: false) { kind, id in
                        Task {
                            if kind != task.agent { await model.setAgent(taskID: taskID, to: kind, model: id) }
                            else { await model.setModel(taskID: taskID, to: id.isEmpty ? nil : id) }
                        }
                    } onPermissions: { permissions in
                        Task { await model.setPermissions(taskID: taskID, to: permissions) }
                    }
                    .disabled(model.link(projectID: task.projectID) != .online)
                }
            }
            .sheet(item: $openPrompt) { prompt in
                PromptResponseView(prompt: prompt, turns: responses[prompt.id] ?? [], task: task)
            }
            .task(id: taskID) {
                stream = model.openLog(.task(taskID), agent: task.agent)
            }
            // As on the Mac, and again once the Mac is back.
            .task(id: [task.status == .completed || task.status == .conflict, model.link == .online]) {
                let shows = (task.status == .completed || task.status == .conflict) && model.link == .online
                changes = shows ? await model.changes(taskID: taskID) : nil
            }
            .onDisappear { model.closeLog(.task(taskID)) }
        } else {
            EmptyState("Task Not Found", systemImage: "questionmark.folder", description: Text("It was deleted on your Mac."))
        }
    }
}

/// The schedule that started the task, and the task whose agent created it, each opening it.
private struct TaskOrigin: View {
    @Environment(RemoteModel.self) private var model
    let task: TaskItem

    var body: some View {
        let schedule = task.scheduleID.flatMap(model.schedule)
        let parent = task.createdBy.flatMap(model.task)
        if schedule != nil || parent != nil {
            VStack(alignment: .leading, spacing: 8) {
                if let schedule {
                    NavigationLink(value: ScheduleLink(id: schedule.id)) {
                        Label("Started by the schedule “\(schedule.title)” \(Schedule.shortDate(task.createdAt))", systemImage: schedule.symbol)
                    }
                }
                if let parent {
                    NavigationLink(value: parent.id) {
                        Label("Created by #\(parent.number) \(parent.title)", systemImage: "arrow.turn.down.right")
                            .lineLimit(1)
                    }
                }
            }
            .font(.subheadline)
        }
    }
}

/// Opens a schedule inside the detail column, from a task it started.
struct ScheduleLink: Hashable {
    let id: UUID
}

/// What the task is waiting for, and the way to answer it.
private struct TaskStatusView: View {
    @Environment(RemoteModel.self) private var model
    let task: TaskItem

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let request = task.approvalRequest {
                Label { Text(.init("Wants to \(request)")) } icon: { Image(systemName: "hand.raised.fill") }
                    .foregroundStyle(.blue)
                HStack {
                    Button("Allow") { Task { await model.answerApproval(taskID: task.id, allow: true) } }
                        .buttonStyle(.borderedProminent)
                    Button("Deny", role: .destructive) { Task { await model.answerApproval(taskID: task.id, allow: false) } }
                        .buttonStyle(.bordered)
                }
            } else if task.status == .working {
                Label { Text((model.state.isOffline == true ? TaskItem.offlineActivity : nil) ?? task.activity ?? "Working…") } icon: { ProgressView() }
                    .foregroundStyle(.secondary)
            } else if task.status == .conflict {
                Label("It doesn't merge cleanly into its base.", systemImage: "checkmark.circle.fill").foregroundStyle(.orange)
            } else if task.status == .archived {
                Text("Archived. Nothing was merged; any changes stay on its branch, \(task.branch).").foregroundStyle(.secondary)
            } else if task.status == .merged, let project = model.state.projects.first(where: { $0.id == task.projectID }) {
                Text("Merged into \(task.base(in: project))").foregroundStyle(.secondary)
            }
            if task.canResume {
                Button("Resume") { Task { await model.resume(taskID: task.id) } }.buttonStyle(.borderedProminent)
            }
        }
    }
}

/// The bottom bar of a task waiting on the user, in place of the prompt bar, as on the Mac:
/// what the agent asks or couldn't do, its suggested replies to pick one of, and "Something else" to write one.
private struct ResponsePanel: View {
    @Environment(RemoteModel.self) private var model
    let task: TaskItem
    /// The tallest the panel gets before its content scrolls.
    let maxHeight: CGFloat

    /// Index into the options; `options.count` is "Something else". Nothing is chosen at first.
    @State private var choice: Int?
    @State private var isSending = false
    @State private var contentHeight: CGFloat = 0

    /// Approvals keep their Allow and Deny in the status, above.
    static func shows(_ task: TaskItem) -> Bool {
        task.approvalRequest == nil && (task.status == .blocked || (task.status == .needsInput && task.question != nil))
    }

    private var options: [String] { task.options ?? [] }
    private var placeholder: String {
        task.isUsageLimited ? "Queue a message for when it resumes…" : task.status == .blocked ? "Give instructions…" : "Answer…"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(task.isSignedOut ? TaskItem.signedOutReason(task.agent)
                         : task.isUsageLimited ? "Paused until the limit resets"
                         : task.status == .blocked ? "Couldn't continue" : "The agent needs a decision")
                        .font(.subheadline).foregroundStyle(.secondary)
                    MarkdownText(text: task.isSignedOut ? "Sign in again on your Mac, and this task continues where it stopped."
                                 : task.question ?? task.blockedReason ?? "")
                    if task.isUsageLimited { LimitReset(task: task) }
                }
                if task.isSignedOut {
                    // Nothing reaches a signed-out agent.
                } else if options.isEmpty {
                    answerField
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(options.indices, id: \.self) { row($0, options[$0]) }
                        row(options.count, "Something else")
                    }
                    if choice == options.count {
                        answerField
                    } else {
                        Button(action: sendChoice) {
                            Text(isSending ? "Sending…" : "Send").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glassProminent)
                        .controlSize(.large)
                        .disabled(choice == nil || isSending || model.link != .online)
                    }
                }
            }
            .padding(16)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: maxHeight > 0 ? min(contentHeight, maxHeight) : contentHeight)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
        // Blue or red like the task's status icon: the task is waiting on this.
        .overlay(RoundedRectangle(cornerRadius: 24).strokeBorder(task.statusColor, lineWidth: 1.5))
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    private func row(_ index: Int, _ title: String) -> some View {
        Button { choice = index } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: choice == index ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(choice == index ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                Text(title).foregroundStyle(.primary).multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 8)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(choice == index ? .isSelected : [])
    }

    private var answerField: some View {
        PromptBar(placeholder: placeholder, focusesOnAppear: !options.isEmpty, inset: false, projectID: task.projectID) {
            await model.sendPrompt(taskID: task.id, text: $0, attachments: $1)
        }
    }

    private func sendChoice() {
        guard let choice, choice < options.count else { return }
        isSending = true
        Task {
            if await model.sendPrompt(taskID: task.id, text: options[choice]) { self.choice = nil }
            isSending = false
        }
    }
}

/// A usage-limited task: a countdown to the reset, whether it restarts by itself then, and Continue Task once it has
/// reset (or when nothing says when), as on the Mac.
private struct LimitReset: View {
    @Environment(RemoteModel.self) private var model
    let task: TaskItem
    @State private var showsUsage = false

    var body: some View {
        let restarts = task.staysPausedAfterLimit != true
        // Re-read every few seconds: the reset passing changes it.
        TimelineView(.periodic(from: .now, by: 5)) { _ in
            let resetsAt = model.limitResetsAt(task)
            let waits = resetsAt.map { $0 > .now } == true
            VStack(alignment: .leading, spacing: 10) {
                if let resetsAt, waits {
                    HStack(spacing: 4) {
                        Text(restarts ? "Restarts automatically in" : "Limit resets in")
                        Text(timerInterval: Date.now...max(resetsAt, .now), countsDown: true).monospacedDigit()
                    }
                } else {
                    Text(restarts && resetsAt != nil ? "Limit has reset, restarting…" : "Continue once the limit has reset.")
                }
                Toggle("Restart task automatically", isOn: Binding(get: { restarts }, set: { on in
                    Task { await model.setRestartsAfterLimit(taskID: task.id, on) }
                }))
                .foregroundStyle(.primary)
                HStack {
                    if !waits && !(restarts && resetsAt != nil) {
                        Button("Continue Task") { Task { await model.resume(taskID: task.id) } }.buttonStyle(.borderedProminent)
                    }
                    // Another agent isn't held by this one's limit: the task goes on there now.
                    let agents = model.agentModels(projectID: task.projectID) ?? [:]
                    let others = AgentKind.allCases.filter { $0 != task.agent && agents[$0] != nil }
                    if !others.isEmpty {
                        Menu("Continue with") {
                            ForEach(others) { other in
                                Section {
                                    Button("Default model") { Task { await model.setAgent(taskID: task.id, to: other, model: "") } }
                                    ForEach(agents[other] ?? []) { option in
                                        Button(option.name) { Task { await model.setAgent(taskID: task.id, to: other, model: option.id) } }
                                    }
                                } header: {
                                    Label(other.displayName, image: other.icon)
                                }
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                    if model.usage(projectID: task.projectID)[task.agent]?.windows.isEmpty == false {
                        Button("Usage Limits") { showsUsage = true }.buttonStyle(.bordered)
                    }
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .disabled(model.link(projectID: task.projectID) != .online)
        }
        .sheet(isPresented: $showsUsage) { UsageView(projectID: task.projectID, agent: task.agent) }
    }
}

/// A `/command` the + menu offers: `/plan`, `/schedule`, `/task`.
struct PromptCommand {
    let name: String
    let title: String
    let systemImage: String

    static let plan = PromptCommand(name: "plan", title: "New Plan", systemImage: "doc.text")
    static let schedule = PromptCommand(name: "schedule", title: "New Schedule", systemImage: "calendar.badge.clock")
    static let task = PromptCommand(name: "task", title: "New Task", systemImage: "plus.square")
}

struct PromptBar: View {
    @Environment(RemoteModel.self) private var model
    var placeholder = "Ask for changes…"
    var focusesOnAppear = false
    /// False inside the response panel: no margins of its own.
    var inset = true
    /// Offered in the + menu, under Photos and Files: each starts the message with its `/command`.
    var commands: [PromptCommand] = []
    /// Beside Send. With one, the text has the full width and the buttons go on a row under it.
    var accessory: AnyView?
    /// Whose Mac attachments are sent to.
    var projectID: UUID?
    /// False if it didn't go through: what was written stays.
    let onSend: (_ text: String, _ attachments: [String]) async -> Bool
    @State private var text = ""
    @State private var showsPhotos = false
    @State private var showsFiles = false
    @State private var picked: [PhotosPickerItem] = []
    @State private var images: [PromptImage] = []
    @State private var viewing: PromptImage?
    @State private var isSending = false
    @State private var isTall = false
    @State private var isExpanded = false

    static let controlSize: CGFloat = 30

    private var canSend: Bool { (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !images.isEmpty) && !isSending && model.link == .online }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !images.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            ForEach(images) { image in
                                Button { viewing = image } label: {
                                    Group {
                                        if let picture = image.image {
                                            Image(uiImage: picture).resizable().scaledToFill()
                                        } else {
                                            VStack(spacing: 2) {
                                                Image(systemName: "doc").font(.title3)
                                                Text(image.file?.name ?? "").font(.caption2).lineLimit(1).padding(.horizontal, 4)
                                            }
                                            .foregroundStyle(Color.secondary)
                                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                                            .background(.fill.tertiary)
                                        }
                                    }
                                    .frame(width: 56, height: 56)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                }
                                .accessibilityLabel(image.file?.name ?? "Attached picture")
                            }
                        }
                        .padding(.horizontal, 4)
                    }
                    .scrollIndicators(.hidden)
                    .padding(.top, 3)
                    // New pictures go at the end; bring the latest one into view.
                    .onChange(of: images.count) { old, new in
                        if new > old, let last = images.last { withAnimation { proxy.scrollTo(last.id, anchor: .trailing) } }
                    }
                }
            }
            if let accessory {
                // The text has the full width here: leave the expand button room at its end.
                textView.padding(.trailing, isTall ? Self.controlSize : 0).padding(.horizontal, 6).padding(.top, 2)
                    .overlay(alignment: .topTrailing) { expandButton }
                HStack(spacing: 8) {
                    addMenu
                    Spacer()
                    accessory
                    sendButton
                }
            } else {
                // At the bottom, and all as tall as one line of text: centered on a single line, and level with the last of several.
                HStack(alignment: .bottom, spacing: 8) {
                    addMenu
                    textView
                    sendButton
                }
                // Over the send button's column.
                .overlay(alignment: .topTrailing) { expandButton }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        // The same glass everywhere, so the answer field looks like the prompt bar.
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 22))
        .padding(.horizontal, inset ? 16 : 0)
        .padding(.bottom, inset ? 8 : 0)
        .animation(.default, value: images)
        .photosPicker(isPresented: $showsPhotos, selection: $picked, matching: .any(of: [.images, .videos]))
        .onChange(of: picked) {
            guard !picked.isEmpty else { return }
            let items = picked
            picked = []
            Task {
                for item in items {
                    if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
                        if let movie = try? await item.loadTransferable(type: PickedMovie.self), let video = await PromptImage.video(movie.url) {
                            images.append(video)
                        } else {
                            model.lastError = "Couldn't attach that video. Videos have to come to under 50 MB once they're made smaller, so try a shorter one."
                        }
                    } else if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                        images.append(PromptImage(image: image))
                    }
                }
            }
        }
        .fileImporter(isPresented: $showsFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            for url in (try? result.get()) ?? [] {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                guard let data = try? Data(contentsOf: url) else { continue }
                images.append(PromptImage(image: UIImage(data: data), file: (url.lastPathComponent, data)))
            }
        }
        .sheet(isPresented: $isExpanded) {
            VStack(alignment: .trailing, spacing: 12) {
                Button("Collapse", systemImage: "arrow.up.right.and.arrow.down.left") { isExpanded = false }
                    .labelStyle(.iconOnly)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color.primary)
                    .frame(width: 44, height: 44)
                PromptTextView(placeholder: placeholder, text: $text, focusesOnAppear: true, maxLines: nil) { pasted in
                    images += pasted.map { PromptImage(image: $0) }
                }
                .padding(.horizontal, 8)
                sendButton
            }
            .padding(16)
        }
        .sheet(item: $viewing) { image in
            PromptImageViewer(image: image.image, name: image.file?.name) { images.removeAll { $0.id == image.id } }
        }
    }

    private var addMenu: some View {
        AddMenu(commands: commands, text: $text, showsPhotos: $showsPhotos, showsFiles: $showsFiles).equatable()
    }

    private var textView: some View {
        PromptTextView(placeholder: placeholder, text: $text, focusesOnAppear: focusesOnAppear) { pasted in
            images += pasted.map { PromptImage(image: $0) }
        }
        .onGeometryChange(for: Bool.self) { $0.size.height > UIFont.preferredFont(forTextStyle: .body).lineHeight * 2.5 } action: { isTall = $0 }
        .padding(.vertical, 4)
    }

    /// Three lines or more: open the text in a sheet.
    @ViewBuilder private var expandButton: some View {
        if isTall {
            Button("Expand", systemImage: "arrow.down.left.and.arrow.up.right") { isExpanded = true }
                .labelStyle(.iconOnly)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Color.secondary)
                .frame(width: Self.controlSize, height: Self.controlSize)
        }
    }

    private var sendButton: some View {
        Button("Send", systemImage: isSending ? "ellipsis.circle.fill" : "arrow.up.circle.fill") {
            isExpanded = false
            send()
        }
        .labelStyle(.iconOnly)
        .font(.system(size: Self.controlSize - 2))
        .frame(width: Self.controlSize, height: Self.controlSize)
        .disabled(!canSend)
    }

    private func send() {
        isSending = true
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        Task {
            defer { isSending = false }
            do {
                var paths: [String] = []
                for image in images {
                    if let file = image.file {
                        paths.append(try await model.upload(file.data, name: file.name, projectID: projectID))
                        continue
                    }
                    // JPEG whatever the library holds: agents can't read HEIC.
                    guard let jpeg = image.image?.jpegData(compressionQuality: 0.8) else { continue }
                    paths.append(try await model.upload(jpeg, name: "photo.jpg", projectID: projectID))
                }
                if await onSend(text, paths) {
                    text = ""
                    images = []
                }
            } catch {
                model.lastError = "Couldn't send the attachments to your Mac: \(error.localizedDescription)"
            }
        }
    }
}

/// A picture, or a file from Files (sent as is, under its own name).
private struct PromptImage: Identifiable, Equatable {
    let id = UUID()
    var image: UIImage?
    var file: (name: String, data: Data)?

    static func == (a: Self, b: Self) -> Bool { a.id == b.id }

    /// A video from the library, made 720p MP4 so it fits the Mac's 50 MB limit, with its first frame to show. nil if it can't be, or still doesn't fit.
    // ponytail: 50 MB cap (RemoteListener.maxUpload) holds about a minute at 720p; raise it there for longer clips.
    static func video(_ url: URL) async -> PromptImage? {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: out)
        }
        let asset = AVURLAsset(url: url)
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPreset1280x720),
              (try? await export.export(to: out, as: .mp4)) != nil,
              let data = try? Data(contentsOf: out), data.count <= 50 << 20 else { return nil }
        let frames = AVAssetImageGenerator(asset: AVURLAsset(url: out))
        frames.appliesPreferredTrackTransform = true
        let frame = try? await frames.image(at: .zero).image
        return PromptImage(image: frame.map(UIImage.init(cgImage:)), file: ("video.mp4", data))
    }
}

/// A video picked from the library, copied out of the picker's temporary file.
private struct PickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(received.file.pathExtension)
            try FileManager.default.copyItem(at: received.file, to: copy)
            return Self(url: copy)
        }
    }
}

/// A picture, large: one about to be sent, which can be removed, or one already sent. Swipe down or Close to go back.
private struct PromptImageViewer: View {
    let image: UIImage?
    var name: String?
    var onRemove: (() -> Void)?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if let image {
                    ZoomableImage(image: image)
                } else {
                    ContentUnavailableView(name ?? "File", systemImage: "doc")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close", systemImage: "xmark") { dismiss() }
                    }
                    if let onRemove {
                        ToolbarItem(placement: .destructiveAction) {
                            Button("Remove", systemImage: "trash", role: .destructive) {
                                onRemove()
                                dismiss()
                            }
                        }
                    }
                }
        }
    }
}

/// A picture fitted to its space: pinch to zoom and pan, double-tap to zoom in or back out. A scroll view, so
/// inside a paging view it only pans while zoomed in, and pages otherwise.
private struct ZoomableImage: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> ZoomingScrollView { ZoomingScrollView() }

    func updateUIView(_ view: ZoomingScrollView, context: Context) {
        guard view.imageView.image !== image else { return }
        view.imageView.image = image
        view.setNeedsLayout()
    }
}

final class ZoomingScrollView: UIScrollView, UIScrollViewDelegate {
    let imageView = UIImageView()
    private var fittedSize = CGSize.zero

    init() {
        super.init(frame: .zero)
        delegate = self
        maximumZoomScale = 6
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        addSubview(imageView)
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let image = imageView.image, image.size.width > 0, image.size.height > 0, bounds.width > 0 else { return }
        let fit = min(bounds.width / image.size.width, bounds.height / image.size.height)
        let size = CGSize(width: image.size.width * fit, height: image.size.height * fit)
        if size != fittedSize { // A new picture, or new room (rotation): start over, fitted.
            fittedSize = size
            zoomScale = 1
            imageView.frame = CGRect(origin: .zero, size: size)
            contentSize = size
        }
        // Centered while smaller than the view.
        let x = max(0, (bounds.width - contentSize.width) / 2), y = max(0, (bounds.height - contentSize.height) / 2)
        let inset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
        if contentInset != inset { contentInset = inset }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) { setNeedsLayout() }

    @objc private func doubleTapped(_ tap: UITapGestureRecognizer) {
        if zoomScale > minimumZoomScale {
            setZoomScale(minimumZoomScale, animated: true)
        } else {
            let point = tap.location(in: imageView), scale: CGFloat = 3
            let size = CGSize(width: bounds.width / scale, height: bounds.height / scale)
            zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), animated: true)
        }
    }
}

/// The + menu, in a view of its own that only updates when its commands change: rebuilt while it's open (the chat
/// streaming in, the keyboard going), a menu's items flash when tapped but do nothing, which took several taps.
private struct AddMenu: View, Equatable {
    let commands: [PromptCommand]
    @Binding var text: String
    @Binding var showsPhotos: Bool
    @Binding var showsFiles: Bool

    static func == (a: Self, b: Self) -> Bool { a.commands.map(\.name) == b.commands.map(\.name) }

    var body: some View {
        Menu {
            Button("Photos", systemImage: "photo.on.rectangle") { present($showsPhotos) }
            Button("Files", systemImage: "folder") { present($showsFiles) }
            if !commands.isEmpty {
                Section {
                    ForEach(commands, id: \.name) { command in
                        Button(command.title, systemImage: command.systemImage) { start(command) }
                    }
                }
            }
        } label: {
            Image(systemName: "plus")
                .foregroundStyle(Color.secondary) // .secondary alone would be a shade of the tint.
                .frame(width: PromptBar.controlSize, height: PromptBar.controlSize)
                .accessibilityLabel("Add")
        }
    }

    /// After the menu has gone: presenting while it's still closing is dropped, which took several taps.
    // ponytail: fixed delay, tied to the menu's close animation.
    private func present(_ shows: Binding<Bool>) {
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            shows.wrappedValue = true
        }
    }

    /// `/name ` in front of what's written, in place of any command already there.
    private func start(_ command: PromptCommand) {
        var rest = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let other = commands.first(where: { Prompt.command($0.name, rest) != nil }) {
            rest = Prompt.command(other.name, rest) ?? rest
        }
        text = "/\(command.name) " + rest
    }
}

/// A text field that also takes pasted pictures, which SwiftUI's doesn't. Grows to `maxLines`, then scrolls;
/// with none, it fills the space it's given.
private struct PromptTextView: UIViewRepresentable {
    let placeholder: String
    @Binding var text: String
    let focusesOnAppear: Bool
    var maxLines: Int? = 6
    let onPasteImages: ([UIImage]) -> Void

    final class TextView: UITextView {
        var onPasteImages: ([UIImage]) -> Void = { _ in }
        let placeholderLabel = UILabel()

        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            if action == #selector(paste(_:)), UIPasteboard.general.hasImages { return true }
            return super.canPerformAction(action, withSender: sender)
        }

        /// Scrolls once the text is taller than the field: decided here, from the field's real size, as SwiftUI
        /// also measures it at other widths. Turning scrolling on leaves the offset at the top, so the line being
        /// typed would sit below the edge: bring the caret into view; turning it off goes back to the top.
        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.width > 0, bounds.height > 0 else { return }
            let fitting = sizeThatFits(CGSize(width: bounds.width, height: .greatestFiniteMagnitude)).height
            let scrolls = fitting > bounds.height + 1
            guard isScrollEnabled != scrolls else { return }
            isScrollEnabled = scrolls
            // Set straight away: scrollRangeToVisible would slide the line in.
            var offset: CGFloat = 0
            if scrolls {
                let caret = caretRect(for: selectedTextRange?.end ?? endOfDocument)
                offset = min(max(caret.maxY - bounds.height, 0), fitting - bounds.height)
            }
            contentOffset = CGPoint(x: 0, y: offset)
        }

        // Following the caret as it types, a text view animates its scroll: the new line slides in. It should just be there.
        override func setContentOffset(_ contentOffset: CGPoint, animated: Bool) {
            super.setContentOffset(contentOffset, animated: false)
        }

        override func scrollRectToVisible(_ rect: CGRect, animated: Bool) {
            super.scrollRectToVisible(rect, animated: false)
        }

        override func paste(_ sender: Any?) {
            if UIPasteboard.general.hasImages, let images = UIPasteboard.general.images, !images.isEmpty {
                onPasteImages(images)
            } else {
                super.paste(sender)
            }
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: PromptTextView
        init(_ parent: PromptTextView) { self.parent = parent }

        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text
            (textView as? TextView)?.placeholderLabel.isHidden = !textView.text.isEmpty
            if textView.isScrollEnabled { textView.scrollRangeToVisible(textView.selectedRange) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> TextView {
        let view = TextView()
        view.delegate = context.coordinator
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.isScrollEnabled = false
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let label = view.placeholderLabel
        label.text = placeholder
        label.font = view.font
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .placeholderText
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: view.frameLayoutGuide.leadingAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: view.frameLayoutGuide.trailingAnchor),
            label.topAnchor.constraint(equalTo: view.frameLayoutGuide.topAnchor),
        ])
        if focusesOnAppear { DispatchQueue.main.async { view.becomeFirstResponder() } }
        return view
    }

    func updateUIView(_ view: TextView, context: Context) {
        context.coordinator.parent = self
        view.onPasteImages = onPasteImages
        if view.text != text { view.text = text }
        view.placeholderLabel.text = placeholder
        view.placeholderLabel.isHidden = !text.isEmpty
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView view: TextView, context: Context) -> CGSize? {
        let width = proposal.width ?? 200
        let measure = { (textView: UITextView) in textView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height }
        let fitting = measure(view)
        guard let maxLines else { return CGSize(width: width, height: proposal.height.flatMap { $0.isFinite ? $0 : nil } ?? fitting) }
        // As tall as `maxLines` lines really are: laid out, a line is taller than the font's lineHeight.
        Self.probe.font = view.font
        Self.probe.text = Array(repeating: "X", count: maxLines).joined(separator: "\n")
        let height = min(fitting, measure(Self.probe))
        return CGSize(width: width, height: ceil(height))
    }

    /// Measures how tall `maxLines` lines are, set up as the field is.
    private static let probe: UITextView = {
        let view = UITextView()
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        return view
    }()
}

struct TaskAction {
    let title: String
    let systemImage: String
    let run: () async -> Void
}

extension RemoteModel {
    /// What a task's status offers, its main action first: the detail's buttons and the list's context menu.
    func actions(for task: TaskItem, in project: Project, openURL: OpenURLAction) -> [TaskAction] {
        let id = task.id, model = self
        let pullRequest = state.pullRequests[id]
        let view = pullRequest.map { pullRequest in
            TaskAction(title: "View Pull Request #\(pullRequest.number)", systemImage: PullRequest.symbol()) { openURL(pullRequest.url) }
        }
        let viewing = view.map { [$0] } ?? []
        switch task.status {
        case .completed:
            let merge = TaskAction(title: "Merge into \(task.base(in: project))", systemImage: "arrow.triangle.merge") { await model.merge(taskID: id) }
            if pullRequest?.state == .open {
                let push = TaskAction(title: "Push Changes", systemImage: "arrow.up") { await model.push(taskID: id) }
                return [merge] + (pullRequest?.hasNewWork == true ? [push] : []) + viewing
            }
            // Its squashed commit is on the base by now, so a new one would repeat that work. On the Mac, which can re-sync first.
            if pullRequest?.state == .merged { return [merge] + viewing }
            let open = TaskAction(title: "Open Pull Request", systemImage: PullRequest.symbol()) {
                if let url = await model.pullRequestURL(taskID: id) { openURL(url) }
            }
            return [merge, open] + viewing
        case .conflict:
            return [TaskAction(title: "Resolve", systemImage: "wrench.and.screwdriver") { await model.resolveConflict(taskID: id) }] + viewing
        default:
            return []
        }
    }
}

/// The status's main action, the rest under the button beside it, as in the Mac's split button.
/// Merging and pull requests name the branch they go to, and that menu changes it.
private struct TaskActions: View {
    @Environment(RemoteModel.self) private var model
    @Environment(\.openURL) private var openURL
    let task: TaskItem
    let project: Project
    @State private var isBusy = false
    @State private var branches: [String] = []
    @State private var newBase: String?
    @State private var syncConflicts: [String] = []

    private var actions: [TaskAction] { model.actions(for: task, in: project, openURL: openURL) }

    var body: some View {
        if let main = actions.first {
            let base = task.base(in: project)
            // As on the Mac, a split button: a tap does the main action; holding it offers the rest.
            Menu {
                ForEach(actions.dropFirst(), id: \.title) { action in
                    Button(action.title, systemImage: action.systemImage) { perform(action) }
                }
                Divider()
                Button("Merge in latest from base branch", systemImage: "arrow.down") {
                    isBusy = true
                    Task { syncConflicts = await model.syncBase(taskID: task.id); isBusy = false }
                }
                // The current base is always offered, so the picker is valid before branches load.
                Picker("Base Branch", selection: Binding(get: { base }, set: { if $0 != base { newBase = $0 } })) {
                    ForEach(branches.contains(base) ? branches : [base] + branches, id: \.self) { Text($0) }
                }
                .pickerStyle(.menu)
            } label: {
                Text(main.title)
            } primaryAction: {
                perform(main)
            }
            .menuStyle(.button)
            .buttonStyle(.glassProminent)
            .disabled(isBusy || model.link != .online)
            .task(id: model.link) {
                if model.link == .online { branches = await model.branches(projectID: project.id) }
            }
            .confirmationDialog("Change the base to \(newBase ?? "")?",
                                isPresented: Binding(get: { newBase != nil }, set: { if !$0 { newBase = nil } }),
                                titleVisibility: .visible) {
                Button("Change Base") {
                    if let newBase { Task { await model.changeBase(taskID: task.id, to: newBase) } }
                }
            } message: {
                Text("Its own commits move onto \(newBase ?? ""), without what \(base) has, and Merge puts them there. If they conflict, the agent resolves it.")
            }
            .alert("Updating from \(base) conflicts",
                   isPresented: Binding(get: { !syncConflicts.isEmpty }, set: { if !$0 { syncConflicts = [] } })) {
                Button("Fix with Agent") { Task { await model.fixSyncConflict(taskID: task.id) } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Conflicting files:\n\(syncConflicts.joined(separator: "\n"))\n\nNothing was changed. The agent can merge and resolve it.")
            }
        }
    }

    private func perform(_ action: TaskAction) {
        isBusy = true
        Task {
            await action.run()
            isBusy = false
        }
    }
}

private struct ChangesRow: View {
    let taskID: Int
    let changes: DiffSummary
    /// It doesn't merge cleanly: the diff can show the merge into its base instead.
    let conflicts: Bool
    let base: String

    var body: some View {
        NavigationLink {
            ChangesView(taskID: taskID, changes: changes, conflicts: conflicts, base: base)
        } label: {
            HStack(spacing: 6) {
                Text("\(changes.files.count) \(changes.files.count == 1 ? "file" : "files") changed").foregroundStyle(.secondary)
                Text("+\(changes.additions)").foregroundStyle(.green)
                Text("-\(changes.deletions)").foregroundStyle(.red)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .font(.subheadline)
            .monospacedDigit()
        }
        .buttonStyle(.plain)
    }
}

/// Every changed file's diff on one page, each under a heading with its stats. A changed image shows as it was and as
/// it is. A task that conflicts can show Merge Preview instead: what merging into its base would do, conflicts marked.
private struct ChangesView: View {
    @Environment(RemoteModel.self) private var model
    let taskID: Int
    let changes: DiffSummary
    let conflicts: Bool
    let base: String
    @State private var diffs: [FileDiff]?
    @State private var showingMerge = false
    /// The files that conflict with the base, marked in Merge Preview.
    @State private var conflicted: [String] = []

    var body: some View {
        Group {
            if let diffs, !diffs.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                        ForEach(diffs) { diff in
                            Section {
                                if !showingMerge && diff.change.isImage {
                                    DiffImages(taskID: taskID, change: diff.change).padding(.bottom, 16)
                                } else {
                                    FileDiffBody(diff: diff).padding(.bottom, 16)
                                }
                            } header: {
                                FileChangeRow(change: diff.change, conflicts: showingMerge && conflicted.contains(diff.change.path))
                                    .padding(.horizontal)
                                    .padding(.vertical, 10)
                                    .background(.bar)
                            }
                        }
                    }
                }
            } else if diffs == nil {
                ProgressView()
            } else {
                EmptyState("No Diff", systemImage: "doc",
                           description: Text(showingMerge ? "Merging would not change \(base)." : "Couldn't load the changes."))
            }
        }
        .navigationTitle(showingMerge ? "Merging into \(base)" : "\(changes.files.count) \(changes.files.count == 1 ? "File" : "Files") Changed")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if conflicts {
                ToolbarItem(placement: .bottomBar) {
                    Picker("Show", selection: $showingMerge) {
                        Text("Changes").tag(false)
                        Text("Merge Preview").tag(true)
                    }
                    .pickerStyle(.segmented)
                }
            }
        }
        .task(id: showingMerge) {
            diffs = nil
            diffs = await (showingMerge ? model.mergeDiff(taskID: taskID) : model.diff(taskID: taskID)) ?? []
        }
        .task { if conflicts { conflicted = await model.conflictedFiles(taskID: taskID) } }
    }
}

/// A changed image: the new one if added, the old one if deleted, both if changed. A tap opens one full screen.
private struct DiffImages: View {
    @Environment(RemoteModel.self) private var model
    let taskID: Int
    let change: FileChange
    @State private var versions: (before: UIImage?, after: UIImage?)?
    @State private var loaded = false
    @State private var open: UIImage?

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            if let versions {
                if let before = versions.before { thumbnail(before, label: versions.after == nil ? nil : "Before") }
                if let after = versions.after { thumbnail(after, label: versions.before == nil ? nil : "After") }
                if versions.before == nil && versions.after == nil { unavailable }
            } else if loaded {
                unavailable
            } else {
                ProgressView()
            }
        }
        .padding(.horizontal)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: change) {
            versions = await model.imageVersions(taskID: taskID, path: change.path)
            loaded = true
        }
        .fullScreenCover(item: Binding(get: { open.map(IdentifiedImage.init) }, set: { open = $0?.image })) { shown in
            NavigationStack {
                ZoomableImage(image: shown.image)
                    .navigationTitle((change.path as NSString).lastPathComponent)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("Done", systemImage: "xmark") { open = nil } }
            }
        }
    }

    private var unavailable: some View {
        Text("Binary file, no diff to show.").font(.footnote).foregroundStyle(.secondary)
    }

    private func thumbnail(_ image: UIImage, label: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { open = image } label: {
                Image(uiImage: image).resizable().scaledToFit()
                    .frame(maxWidth: 160, maxHeight: 160)
                    .background(Color(.secondarySystemBackground))
                    .clipShape(.rect(cornerRadius: 8))
                    .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.separator) }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label.map { "\($0), \((change.path as NSString).lastPathComponent)" } ?? (change.path as NSString).lastPathComponent)
            if let label { Text(label).font(.caption).foregroundStyle(.secondary) }
        }
    }
}

private struct IdentifiedImage: Identifiable {
    let image: UIImage
    var id: ObjectIdentifier { ObjectIdentifier(image) }
}

extension FileChange {
    /// Shown as pictures rather than a diff.
    var isImage: Bool { UTType(filenameExtension: (path as NSString).pathExtension)?.conforms(to: .image) == true }
}

private struct FileChangeRow: View {
    let change: FileChange
    var conflicts = false

    var body: some View {
        HStack(spacing: 8) {
            if conflicts {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityLabel("Conflicts")
            }
            VStack(alignment: .leading, spacing: 2) {
                Text((change.path as NSString).lastPathComponent).fontWeight(.semibold).lineLimit(1)
                let folder = (change.path as NSString).deletingLastPathComponent
                if !folder.isEmpty {
                    Text(folder).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                }
            }
            Spacer(minLength: 8)
            if change.kind != .modified {
                Text(change.kind.rawValue.capitalized).font(.caption).foregroundStyle(.secondary)
            }
            if change.isBinary {
                Text("Binary").font(.caption).foregroundStyle(.secondary)
            } else {
                Text("+\(change.additions)").foregroundStyle(.green)
                Text("-\(change.deletions)").foregroundStyle(.red)
            }
        }
        .font(.subheadline)
        .monospacedDigit()
    }
}

/// Most recent first, as on the Mac. A tap opens them full screen, to swipe through.
private struct ScreenshotsRow: View {
    let shots: [TaskScreenshot]
    @State private var open: TaskScreenshot?

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(shots) { shot in
                    Button { open = shot } label: {
                        ScreenshotImage(shot: shot, fill: true)
                            .frame(width: 120, height: 75, alignment: .top)
                            .clipShape(.rect(cornerRadius: 8))
                            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.separator) }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Screenshot of \(shot.page)")
                }
            }
        }
        .scrollIndicators(.never)
        .fullScreenCover(item: $open) { ScreenshotViewer(shots: shots, selection: $0.id) }
    }
}

private struct ScreenshotViewer: View {
    let shots: [TaskScreenshot]
    @State var selection: UUID
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            TabView(selection: $selection) {
                ForEach(shots) { ScreenshotImage(shot: $0, fill: false).tag($0.id) }
            }
            .tabViewStyle(.page(indexDisplayMode: shots.count > 1 ? .automatic : .never))
            .navigationTitle(shots.first { $0.id == selection }?.page ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done", systemImage: "xmark") { dismiss() } }
        }
    }
}

/// One file's hunks, scrolling sideways for long lines.
private struct FileDiffBody: View {
    let diff: FileDiff
    /// So short lines still color the full width.
    @State private var width: CGFloat = 0

    var body: some View {
        if diff.change.isBinary || diff.hunks.isEmpty {
            Text(diff.change.isBinary ? "Binary file, no diff to show." : "No changes to show.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding()
        } else {
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(diff.hunks.enumerated()), id: \.offset) { _, hunk in
                        Text(hunk.header)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .frame(minWidth: width, maxWidth: .infinity, alignment: .leading)
                            .background(Color(.secondarySystemBackground))
                        ForEach(Array(hunk.lines.enumerated()), id: \.offset) { _, line in
                            Text((line.kind == .added ? "+ " : line.kind == .removed ? "− " : "  ") + line.text)
                                .padding(.horizontal, 8)
                                .frame(minWidth: width, maxWidth: .infinity, alignment: .leading)
                                .background(line.kind == .added ? Color.green.opacity(0.15)
                                            : line.kind == .removed ? Color.red.opacity(0.15) : Color.clear)
                        }
                    }
                }
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .fixedSize(horizontal: true, vertical: false)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        }
    }
}

private struct ScreenshotImage: View {
    @Environment(RemoteModel.self) private var model
    let shot: TaskScreenshot
    let fill: Bool
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                if fill { Image(uiImage: image).resizable().scaledToFill() } else { ZoomableImage(image: image) }
            } else {
                Color(.secondarySystemBackground)
            }
        }
        .task(id: shot.id) { image = await model.image(shot) }
    }
}

/// Most recent on top, each opening what the agent did about it.
private struct PromptList: View {
    let prompts: [Prompt]
    let onOpen: (Prompt) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ForEach(prompts.reversed()) { prompt in
                Button { onOpen(prompt) } label: {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 6) {
                            if !prompt.text.isEmpty {
                                Text(prompt.text).lineLimit(2).multilineTextAlignment(.leading)
                            }
                            if !prompt.attachments.isEmpty {
                                HStack(spacing: 6) { ForEach(prompt.attachments.prefix(4), id: \.self) { AttachmentThumbnail(path: $0, size: 40) } }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .padding(12)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .opacity(prompt.isPending ? 0.6 : 1)
                if prompt.id != prompts.first?.id { Divider().padding(.leading, 12) }
            }
        }
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12))
    }
}

/// A prompt, and what the agent did about it. Fills in as the agent works.
private struct PromptResponseView: View {
    let prompt: Prompt
    let turns: [TranscriptTurn]
    let task: TaskItem
    @Environment(RemoteModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var scroll = ScrollPosition(edge: .top)
    @State private var atBottom = true

    private struct Extent: Equatable { var height: CGFloat; var below: CGFloat }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    PromptBubble(prompt: prompt)
                    ForEach(turns) { TurnView(turn: $0) }
                    if turns.isEmpty {
                        if task.status == .working {
                            Label { Text((model.state.isOffline == true ? TaskItem.offlineActivity : nil) ?? task.activity ?? "Working…") } icon: { ProgressView() }.foregroundStyle(.secondary)
                        } else {
                            Text("No response to show.").foregroundStyle(.secondary)
                        }
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollPosition($scroll)
            // Was at the very bottom and more arrived: stays there. Otherwise, whether it's at the bottom now.
            .onScrollGeometryChange(for: Extent.self) { geo in
                Extent(height: geo.contentSize.height, below: geo.contentSize.height + geo.contentInsets.bottom - geo.visibleRect.maxY)
            } action: { old, new in
                if old.below <= 4 && new.height > old.height {
                    scroll.scrollTo(edge: .bottom)
                } else {
                    atBottom = new.below <= 4
                }
            }
            .overlay(alignment: .bottom) {
                if !atBottom {
                    Button("Scroll to Bottom", systemImage: "arrow.down") { withAnimation { scroll.scrollTo(edge: .bottom) } }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.glass)
                        .buttonBorderShape(.circle)
                        .controlSize(.large)
                        .padding(.bottom, 8)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .animation(.default, value: atBottom)
            .navigationTitle("Response")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("Close", systemImage: "xmark") { dismiss() }
            }
        }
    }
}

/// The prompts in order, each with what the agent did about it.
private struct Conversation: View {
    let prompts: [Prompt]
    let turns: [TranscriptTurn]
    /// The turns are the whole log, not its last part.
    var isWhole = true

    var body: some View {
        let answered = Set(turns.flatMap(\.promptIDs))
        ForEach(turns) { turn in
            TurnView(turn: turn, prompts: prompts.filter { turn.promptIDs.contains($0.id) }).id("turn-\(turn.id)")
        }
        // Not reached the agent yet, or from a log that doesn't say. With only the log's last part, the ones before it
        // are answered further back: only those after the last answered one.
        let last = prompts.lastIndex { answered.contains($0.id) }
        let unanswered = prompts.indices.filter { index in
            !answered.contains(prompts[index].id) && (isWhole || last.map { index > $0 } ?? prompts[index].isPending)
        }.map { prompts[$0] }
        ForEach(unanswered) { PromptBubble(prompt: $0).opacity($0.isPending ? 0.6 : 1) }
    }
}

private struct TurnView: View {
    let turn: TranscriptTurn
    var prompts: [Prompt] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let note = turn.note { Label(note, systemImage: "info.circle").font(.footnote).foregroundStyle(.secondary) }
            ForEach(prompts) { PromptBubble(prompt: $0) }
            if let text = turn.text { Text(text).font(.footnote).foregroundStyle(.secondary).lineLimit(3) }
            if let done = turn.answer {
                // Done: the work folds away under one line, leaving the answer.
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 12) { ForEach(done.work) { SectionView(section: $0) } }
                        .padding(.top, 12)
                } label: {
                    Text(TranscriptTurn.summary(of: done.work)).font(.footnote).foregroundStyle(.secondary)
                }
                SectionView(section: done.answer)
            } else {
                ForEach(turn.sections) { SectionView(section: $0) }
            }
        }
    }
}

private struct PromptBubble: View {
    let prompt: Prompt

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !prompt.text.isEmpty { Text(prompt.text).textSelection(.enabled) }
            if !prompt.attachments.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) { ForEach(prompt.attachments, id: \.self) { AttachmentThumbnail(path: $0, size: 64, opens: true) } }
                }
                .scrollIndicators(.hidden)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12)) // What a group box has here.
    }
}

/// An attached picture, fetched from the Mac; with `opens`, tapping it shows it large. Anything it can't show as
/// one is its file name.
private struct AttachmentThumbnail: View {
    @Environment(RemoteModel.self) private var model
    let path: String
    let size: CGFloat
    var opens = false
    @State private var image: UIImage?
    @State private var loaded = false
    @State private var viewing = false

    var body: some View {
        Group {
            if let image {
                let thumbnail = Image(uiImage: image).resizable().scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(.rect(cornerRadius: 8))
                    .accessibilityLabel("Attached picture")
                if opens {
                    Button { viewing = true } label: { thumbnail }
                        .buttonStyle(.plain)
                        .sheet(isPresented: $viewing) { PromptImageViewer(image: image) }
                } else {
                    thumbnail
                }
            } else if loaded {
                Label((path as NSString).lastPathComponent, systemImage: "paperclip").font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            } else {
                Color(.tertiarySystemFill).frame(width: size, height: size).clipShape(.rect(cornerRadius: 8))
            }
        }
        .task(id: path) {
            image = await model.image(attachment: path)
            loaded = true
        }
    }
}

private struct SectionView: View {
    let section: TranscriptSection

    var body: some View {
        switch section {
        case .message(_, let text): MarkdownText(text: text)
        case .steps(_, let steps):
            DisclosureGroup {
                ForEach(steps) { StepRow(step: $0) }
            } label: {
                Text(TranscriptStep.summary(steps)).font(.footnote).foregroundStyle(.secondary)
            }
        case .error(_, let text) where TaskItem.isUsageLimit(text): Label(text, systemImage: "pause.circle.fill").foregroundStyle(.orange)
        case .error(_, let text): Label(text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
        case .approval(_, let summary):
            Label { Text(.init("Asked to \(summary)")) } icon: { Image(systemName: "hand.raised.fill") }.foregroundStyle(.blue)
        }
    }
}

private struct StepRow: View {
    let step: TranscriptStep

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(step.title).font(.footnote).foregroundStyle(step.failure == nil ? Color.secondary : .red)
            if !step.preview.isEmpty {
                Text(step.preview).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(12).textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}


extension VerticalAlignment {
    /// The middle of a row's first line of text, for an icon beside a title and subtitle.
    enum FirstLineCenter: AlignmentID {
        static func defaultValue(in d: ViewDimensions) -> CGFloat { d[VerticalAlignment.center] }
    }
    static let firstLineCenter = VerticalAlignment(FirstLineCenter.self)
}
/// Scrolls the list just past the navigation bar's search field, as Mail does, so a small pull shows it.
/// SwiftUI's own scroll position doesn't move a list shorter than the screen; the scroll view underneath does.
/// iOS 26 folds the large title away with the search field. Also puts `accessory` at the end of the field.
private struct HideSearchOnAppear: UIViewRepresentable {
    var accessory: AnyView?

    func makeUIView(context: Context) -> UIView { Probe() }
    func updateUIView(_ view: UIView, context: Context) { (view as? Probe)?.accessory = accessory }

    private final class Probe: UIView {
        private var found = false
        private var host: UIHostingController<AnyView>?
        var accessory: AnyView? { didSet { place() } }
        private weak var field: UISearchTextField?

        /// Hosts the accessory as the search field's right view, once the field is found.
        private func place() {
            guard let field else { return }
            guard let accessory else { field.rightView = nil; host = nil; return }
            if let host { host.rootView = accessory; host.view.sizeToFit(); return }
            let host = UIHostingController(rootView: accessory)
            host.sizingOptions = .intrinsicContentSize
            host.view.backgroundColor = .clear
            host.view.sizeToFit()
            self.host = host
            field.rightView = host.view
            field.rightViewMode = .always
        }
        private var observation: NSKeyValueObservation?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil, !found else { return }
            find(tries: 20)
        }

        /// Tries again until the search field is laid out in the navigation bar.
        private func find(tries: Int) {
            guard tries > 0, !found else { return }
            // Under the title, above the list: iOS 26 otherwise moves it to the bottom toolbar in a split view's column.
            if let item = Self.searchItem(from: self), item.preferredSearchBarPlacement != .stacked {
                item.searchBarPlacementAllowsToolbarIntegration = false
                item.preferredSearchBarPlacement = .stacked
            }
            guard let bar = Self.searchItem(from: self)?.searchController?.searchBar, bar.frame.height > 0,
                  let list = window.flatMap(Self.list) else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.find(tries: tries - 1) }
                return
            }
            found = true
            field = bar.searchTextField
            place()
            list.alwaysBounceVertical = true
            // From the insets as they are when it's set: they grow once the search field joins the navigation bar,
            // and shrink once it's hidden, where that folds the large title too (an iPad's column). There, an offset
            // kept from before would leave the first row under the title.
            let hide = {
                let hidden = -list.adjustedContentInset.top + bar.frame.height
                if !list.isTracking, list.contentOffset.y != hidden { list.setContentOffset(CGPoint(x: 0, y: hidden), animated: false) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                hide()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: hide)
                // The tasks arriving from the Mac reload the list, which goes back to the top: hide it again,
                // until the list is touched or a few seconds have passed.
                self?.observation = list.observe(\.contentSize) { _, _ in DispatchQueue.main.async(execute: hide) }
                list.panGestureRecognizer.addTarget(self as Any, action: #selector(Probe.stop))
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self?.stop() }
            }
        }

        @objc private func stop() { observation = nil }

        private static func searchItem(from view: UIView) -> UINavigationItem? {
            var responder: UIResponder? = view
            while let current = responder {
                if let item = (current as? UIViewController)?.navigationItem, item.searchController != nil { return item }
                responder = current.next
            }
            return nil
        }

        /// The list: the one under the navigation bar, which insets it.
        private static func list(in view: UIView) -> UIScrollView? {
            if let list = view as? UICollectionView, list.adjustedContentInset.top > 0, !list.isHidden { return list }
            for sub in view.subviews { if let found = list(in: sub) { return found } }
            return nil
        }
    }
}
