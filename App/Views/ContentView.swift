import SwiftUI
import AppKit
import ShiftCore

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @State private var selectedProject: Project.ID?
    /// Persisted so the app reopens on the task the user was looking at.
    @AppStorage("selectedTask") private var selectedTask: TaskItem.ID?
    /// The project bar spans the task list and detail columns but not the sidebar. No split view placement
    /// does that, so it's laid over the window's bottom trailing corner, sized from the two columns.
    @State private var listWidth: CGFloat = 0
    @State private var detailWidth: CGFloat = 0
    @State private var barHeight: CGFloat = 0
    /// The selected project, while its folder can't be found.
    @State private var missingProject: Project?

    /// The project a selected row belongs to: a task's, a schedule's or a plan's.
    private func owner(_ id: TaskItem.ID?) -> Project.ID? {
        guard let id else { return nil }
        return model.task(id)?.projectID ?? model.allProjects.first { project in
            model.schedules(in: project.id).contains { $0.selectionID == id } || model.plans(in: project.id).contains { $0.id.selectionID == id }
        }?.id
    }

    var body: some View {
        let project = selectedProject.flatMap(model.project)
        NavigationSplitView {
            ProjectsSidebar(selection: $selectedProject)
                .navigationSplitViewColumnWidth(min: 180, ideal: 220)
        } content: {
            Group {
                if let project {
                    // A new identity per project rebuilds the toolbar items; a reused one keeps the
                    // previous project name's width, truncating or off-centering the new name.
                    TaskListView(project: project, selection: $selectedTask)
                        .toolbar {
                            ToolbarItem(placement: .navigation) {
                                // Lines the name up with the list's section headers.
                                Text(project.name).font(.title3).padding(.leading, 6)
                            }
                                .sharedBackgroundVisibility(.hidden)
                        }
                        .id(project.id)
                } else if model.allProjects.isEmpty {
                    EmptyState("No Projects", systemImage: "folder",
                               description: Text("Add a Git repository with New Project."))
                } else {
                    EmptyState("No Project Selected", systemImage: "sidebar.left")
                }
            }
            // Full column size, so the bar's width is right whatever the column shows.
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaPadding(.bottom, barHeight)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { listWidth = $0 }
            .navigationSplitViewColumnWidth(min: 280, ideal: 360, max: 520)
        } detail: {
            Group {
                if selectedTask == ChatRow.id, let project {
                    ChatView(project: project).id(project.id)
                } else if let selectedTask, let project, model.task(selectedTask)?.projectID == project.id {
                    TaskDetailView(taskID: selectedTask).id(selectedTask)
                } else if let project, let schedule = model.schedules(in: project.id).first(where: { $0.selectionID == selectedTask }) {
                    ScheduleDetailView(scheduleID: schedule.id, selection: $selectedTask).id(schedule.id)
                } else if let project, let plan = model.plans(in: project.id).first(where: { $0.id.selectionID == selectedTask }) {
                    PlanDetailView(planID: plan.id, selection: $selectedTask).id(plan.id)
                } else {
                    EmptyState("No Task Selected", systemImage: "checklist")
                        // An empty detail column gives the toolbar nothing to anchor, and the task list's
                        // toolbar items (the push button) spread to the window's edge. Hold its place.
                        .toolbar {
                            ToolbarItem(placement: .navigation) { Color.clear.frame(width: 1, height: 1) }
                                .sharedBackgroundVisibility(.hidden)
                        }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaPadding(.bottom, barHeight)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { detailWidth = $0 }
        }
        // The project and task names are toolbar items, one per column. With a window title, the detail
        // column's items would be pushed to its trailing edge instead of starting at its leading edge.
        .toolbar(removing: .title)
        .overlay(alignment: .bottomTrailing) {
            if let project {
                // The task on screen, if it's this project's: the bar's right side is its agent, model and permissions.
                ProjectBar(project: project, task: selectedTask.flatMap(model.task).flatMap { $0.projectID == project.id ? $0 : nil },
                           listWidth: listWidth)
                    .overlay(alignment: .top) { Divider() }
                .frame(width: listWidth + detailWidth)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { barHeight = $0 }
            }
        }
        .overlay(alignment: .bottom) {
            if !model.pushProgress.isEmpty { PushProgressPanel(pushes: model.pushProgress).padding(.bottom, barHeight + 12) }
        }
        .frame(minWidth: 960, minHeight: 600)
        // Opens on the selected task's project; otherwise clearing a mismatched project would drop the task,
        // e.g. when a notification click reopens the window on a task in another project.
        .onAppear {
            selectedProject = selectedProject ?? owner(selectedTask) ?? model.sortedProjects.first?.id
            checkFolder()
        }
        .onChange(of: model.allProjects) {
            if selectedProject.flatMap(model.project) == nil { selectedProject = model.sortedProjects.first?.id }
        }
        // A notification click selects a task from outside; follow it to its project.
        .onChange(of: selectedTask) {
            if let projectID = owner(selectedTask) { selectedProject = projectID }
        }
        .onChange(of: selectedProject) {
            // Every project has a chat: it stays selected.
            if selectedTask != ChatRow.id, owner(selectedTask) != selectedProject { selectedTask = nil }
            checkFolder()
        }
        // ⇧⌘[ ⇧⌘] and ⌘[ ⌘]: wrap around, in the order the sidebar and the task list show.
        .focusedSceneValue(\.selectProject) { offset in
            let ids = model.sortedProjects.map(\.id)
            guard !ids.isEmpty else { return }
            let index = selectedProject.flatMap(ids.firstIndex) ?? (offset > 0 ? -1 : 0)
            selectedProject = ids[(index + offset + ids.count) % ids.count]
        }
        .focusedSceneValue(\.selectTask, project.map { project in { offset in
            let ids = TaskListView.rowIDs(model, project: project.id)
            let index = selectedTask.flatMap(ids.firstIndex) ?? (offset > 0 ? -1 : 0)
            selectedTask = ids[(index + offset + ids.count) % ids.count]
        } })
        // ⇧⌘G
        .focusedSceneValue(\.openRepository, project.map { project in {
            Task { if let url = await model.repositoryURL(projectID: project.id) { ExternalApps().openInBrowser(url) } }
        } })
        // ⌥⌘N
        .focusedSceneValue(\.newSchedule, project.flatMap { model.machineName(of: $0.id) == nil ? $0 : nil }.map { project in {
            model.scheduleDraft = model.newSchedule(projectID: project.id)
        } })
        .modifier(ScheduleFormPresenter(selectedProject: $selectedProject, selectedTask: $selectedTask))
        .alert("Something Went Wrong", isPresented: Binding(get: { model.lastError != nil },
                                                           set: { if !$0 { model.lastError = nil } })) {
            Button("OK") {}
        } message: {
            Text(model.lastError ?? "")
        }
        .alert("Allow “\(model.pairRequest?.name ?? "")” to Use Shift on This Mac?",
               isPresented: Binding(get: { model.pairRequest != nil }, set: { _ in })) {
            Button("Allow") { model.answerPairRequest(allow: true) }
            Button("Don't Allow", role: .cancel) { model.answerPairRequest(allow: false) }
        } message: {
            Text("It will see this Mac's projects and can run tasks on it. Revoke it any time in Settings > Devices.")
        }
        .onChange(of: model.pairRequest?.id) { _, id in
            if id != nil { NSApp.requestUserAttention(.criticalRequest) }
        }
        .alert("Can't Find “\(missingProject?.name ?? "")”", isPresented: Binding(get: { missingProject != nil },
                                                                  set: { if !$0 { missingProject = nil } }),
               presenting: missingProject) { project in
            Button("Locate Folder…") { locate(project) }
            Button("Remove Project", role: .destructive) { Task { await model.removeProject(project.id) } }
            Button("Cancel", role: .cancel) {}
        } message: { project in
            Text("Its folder is no longer at \(project.repoPath). If it moved, locate it. Removing the project deletes its tasks; the folder is not touched.")
        }
    }

    private func checkFolder() {
        guard let project = selectedProject.flatMap(model.project), model.machineName(of: project.id) == nil,
              !FileManager.default.fileExists(atPath: project.repoPath) else { return }
        missingProject = project
    }

    private func locate(_ project: Project) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Choose"
        panel.message = "Locate the folder of “\(project.name)”"
        panel.directoryURL = URL(fileURLWithPath: project.repoPath).deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await model.relocateProject(project.id, to: url) }
    }
}

#Preview {
    ContentView().environment(AppModel.preview())
}

/// What is being pushed and how far along each upload is, while a push runs.
private struct PushProgressPanel: View {
    let pushes: [String: Double]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Pushing to Git").font(.headline)
            ForEach(pushes.keys.sorted(), id: \.self) { name in
                let fraction = pushes[name] ?? 0
                // Indeterminate while git is still counting and compressing; a bar once it sends.
                ProgressView(value: fraction > 0 ? fraction : nil) {
                    Text(name).font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
        .padding()
        .frame(width: 320)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
    }
}
