import SwiftUI
import AppKit
import ShiftCore

struct ProjectsSidebar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(SetupFlow.self) private var setup
    @Binding var selection: Project.ID?
    @State private var settingsProject: Project?
    /// A new project's settings, opened once its setup sheet closes: a window shows one sheet at a time.
    @State private var settingsAfterSetup: Project?
    @State private var removingProject: Project?
    @State private var scrolledUnderBar = false
    /// A drag made while sorted by most recent, held until the user agrees to turn sorting off.
    @State private var pendingMove: (source: IndexSet, destination: Int)?

    var body: some View {
        List(selection: $selection) {
            ForEach(model.sortedProjects) { project in
                HStack {
                    Label {
                        VStack(alignment: .leading) {
                            Text(project.name)
                            Text(subtitle(for: project)).font(.subheadline)
                                .runningShimmer(model.tasks(in: project.id).contains { $0.status == .working })
                            // Another Mac's: which one, or that it can't be reached.
                            if let machine = model.machineName(of: project.id) {
                                Text(model.isReachable(projectID: project.id) ? machine : "\(machine) is offline")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    } icon: {
                        ProjectIcon(repoPath: project.repoPath,
                                    version: model.tasks(in: project.id).compactMap(\.mergedAt).max())
                    }
                    if model.memoryWarning(projectID: project.id) {
                        Spacer()
                        // Before the attention badge: macOS counts the tasks' memory as Shift's, so say which project's it is.
                        Button { openWindow(id: MemoryWindow.id) } label: {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                        }
                        .buttonStyle(.borderless)
                        .help("Tasks are using \(MemoryWindow.format(model.memoryUsed(projectID: project.id))) of memory")
                    }
                }
                .padding(.vertical, 5)
                .opacity(model.isReachable(projectID: project.id) ? 1 : 0.5)
                // Tasks waiting on the user; a zero badge is hidden.
                .badge(model.tasks(in: project.id).filter { [.needsInput, .blocked, .conflict, .completed].contains($0.status) }.count)
                // Another Mac's project is changed there.
                .contextMenu { if model.machineName(of: project.id) == nil {
                    OpenInMenu(directory: project.repoURL)
                    if !project.isApp {
                        // Stops the dev servers of its base and its tasks, for their memory.
                        Button(project.serversOff ? "Turn Servers On" : "Turn Servers Off") {
                            var updated = project
                            updated.serversOff.toggle()
                            model.updateProject(updated)
                        }
                    }
                    Button("Settings…") { settingsProject = project }
                    Button("Remove", role: .destructive) { removingProject = project }
                } }
            }
            .onMove { source, destination in
                // Dragging keeps the order on screen as the manual one, so automatic sorting has to go: ask first.
                if model.projectSort != .manual { pendingMove = (source, destination) }
                else { model.moveProjects(from: source, to: destination) }
            }
        }
        .listStyle(.sidebar)
        .contentMargins(.top, 8, for: .scrollContent)
        // A background and divider only once projects scroll under New Project, like the task prompt bar.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Button(action: addProject) { Label("New Project", systemImage: "plus") }
                .buttonStyle(.borderless)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: ProjectBar.height, maxHeight: ProjectBar.height, alignment: .leading)
                .background(scrolledUnderBar ? AnyShapeStyle(.bar) : AnyShapeStyle(.clear))
                .overlay(alignment: .top) { if scrolledUnderBar { Divider() } }
        }
        .onScrollGeometryChange(for: Bool.self) { geo in
            geo.contentOffset.y + geo.containerSize.height - geo.contentInsets.bottom < geo.contentSize.height - 1
        } action: { scrolledUnderBar = $1 }
        .sheet(item: $settingsProject) { ProjectSettingsView(projectID: $0.id) }
        .onChange(of: setup.isPresented) { _, shown in
            if !shown, let project = settingsAfterSetup { settingsAfterSetup = nil; settingsProject = project }
        }
        .onReceive(NotificationCenter.default.publisher(for: .addProject)) { _ in addProject() }
        .alert("Turn off automatic sorting?",
               isPresented: Binding(get: { pendingMove != nil }, set: { if !$0 { pendingMove = nil } })) {
            Button("Turn Off") {
                guard let move = pendingMove else { return }
                model.moveProjects(from: move.source, to: move.destination, shown: model.sortedProjects)
                model.projectSort = .manual
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Projects will keep the order you drag them into. You can turn it back on in Settings.")
        }
        .confirmationDialog("Remove “\(removingProject?.name ?? "")”?",
                            isPresented: Binding(get: { removingProject != nil }, set: { if !$0 { removingProject = nil } }),
                            presenting: removingProject) { project in
            Button("Remove", role: .destructive) { Task { await model.removeProject(project.id) } }
        } message: { _ in
            Text("Its tasks are deleted without merging. The repository itself is not touched.")
        }
    }

    private func subtitle(for project: Project) -> String {
        Project.summary(of: model.tasks(in: project.id)) + (project.serversOff && !project.isApp ? " · Servers off" : "")
    }

    private func addProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Add"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            var initializingGit = false
            if !(await model.isRepository(url)) {
                let alert = NSAlert()
                alert.messageText = "This folder isn't a Git repository."
                alert.informativeText = "Initialize Git to use it with Shift?"
                alert.addButton(withTitle: "Initialize Git")
                alert.addButton(withTitle: "Cancel")
                guard alert.runModal() == .alertFirstButtonReturn else { return }
                initializingGit = true
            }
            let known = Set(model.projects.map(\.id))
            guard let project = await model.addProject(at: url, initializingGit: initializingGit) else { return }
            selection = project.id
            // A new project opens its settings, so permissions and commands can be reviewed first, after the setup
            // sheet if it needs something this Mac doesn't have.
            guard !known.contains(project.id) else { return }
            let steps = await setup.projectSteps(for: url)
            if steps.isEmpty {
                settingsProject = project
            } else {
                settingsAfterSetup = project
                setup.start(steps, isProjectSetup: true)
            }
        }
    }
}

extension Notification.Name {
    /// Opens the folder picker to add a project, from outside the sidebar (the setup sheet's Add Project).
    static let addProject = Notification.Name("addProject")
}
