import ShiftProtocol
import SwiftUI

@main
struct ShiftMobileApp: App {
    @State private var model = RemoteModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .onOpenURL { model.open(link: $0) }
                .onChange(of: scenePhase) { if scenePhase == .active { model.reconnectNow() } }
        }
    }
}

struct RootView: View {
    @Environment(RemoteModel.self) private var model
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var path = NavigationPath()
    /// Wide screens (an unfolded iPhone Duo, an iPad): the project the sidebar lists, and what the detail column shows.
    @AppStorage("sidebarProject") private var sidebarProject = ""
    @State private var detailPath = NavigationPath()

    #if DEBUG
    /// SHIFT_OPEN, to reach a screen without taps (screenshots): `project=<id>,schedule=<id>,plan=<id>,chat=<project id>,task=<number>`, in order.
    /// On a wide screen the project goes to the sidebar, and the rest to the detail column.
    private func openDebugPath() {
        var path = NavigationPath()
        for item in (ProcessInfo.processInfo.environment["SHIFT_OPEN"] ?? "").split(separator: ",") {
            let parts = item.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "project":
                if let id = UUID(uuidString: parts[1]) {
                    if sizeClass == .regular { sidebarProject = id.uuidString } else { path.append(id) }
                }
            case "schedule": if let id = UUID(uuidString: parts[1]) { path.append(ScheduleLink(id: id)) }
            case "plan": if let id = UUID(uuidString: parts[1]) { path.append(PlanLink(id: id)) }
            case "task": if let id = Int(parts[1]) { path.append(id) }
            case "chat": if let id = UUID(uuidString: parts[1]) { path.append(ChatLink(projectID: id)) }
            default: break
            }
        }
        if sizeClass == .regular { detailPath = path } else { self.path = path }
    }
    #endif

    var body: some View {
        Group {
            if model.pairing == nil {
                PairingView()
            } else {
                // A stack, not a safe area inset: the navigation bar ignores an inset and ends up under the banner.
                VStack(spacing: 0) {
                    LinkBanner()
                    if sizeClass == .regular { split } else { stack }
                }
                #if DEBUG
                .task { openDebugPath() }
                #endif
                // A tapped notification: its task, over its project. Waits for the task to arrive after a cold launch.
                .onChange(of: model.openedTask.flatMap(model.task)?.projectID, initial: true) { _, projectID in
                    guard let projectID, let taskID = model.openedTask else { return }
                    path = NavigationPath([projectID])
                    path.append(taskID)
                    sidebarProject = projectID.uuidString
                    detailPath = NavigationPath([taskID])
                    model.openedTask = nil
                }
                // Folding keeps the project on screen: the open task can't be carried between the two layouts.
                .onChange(of: sizeClass) {
                    if sizeClass == .compact { path = NavigationPath(currentProject.map { [$0.id] } ?? []) }
                }
            }
        }
        .task(id: model.pairing == nil) { await model.checkNotifications() }
        .sheet(isPresented: Binding(get: { model.offersNotifications }, set: { if !$0 { model.declineNotifications() } })) {
            NotificationsOffer()
        }
        .alert("Pair with this Mac?", isPresented: Binding(get: { model.proposedPairing != nil }, set: { if !$0 { model.proposedPairing = nil } })) {
            Button("Pair") {
                if let pairing = model.proposedPairing { model.pair(pairing) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Only pair if you just scanned this code in Shift on your own Mac: \(model.proposedPairing?.server.host ?? "")")
        }
        .alert("Couldn't do that", isPresented: Binding(get: { model.lastError != nil }, set: { if !$0 { model.lastError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.lastError ?? "")
        }
    }

    /// The sidebar's project: the one last picked, or the first.
    private var currentProject: Project? {
        model.state.projects.first { $0.id.uuidString == sidebarProject } ?? model.state.projects.first
    }

    private var stack: some View {
        NavigationStack(path: $path) {
            ProjectsView()
                .navigationDestination(for: UUID.self) { TaskListView(projectID: $0) }
                .destinations()
        }
    }

    /// Tasks in the sidebar, under a switcher for the project; the task beside them.
    private var split: some View {
        NavigationSplitView {
            if let project = currentProject {
                TaskListView(projectID: project.id)
                    .id(project.id)
                    .safeAreaBar(edge: .top) {
                        ProjectSwitcher(project: project, selection: Binding { project.id } set: {
                            sidebarProject = $0.uuidString
                            detailPath = NavigationPath()
                        })
                    }
                    // The switcher names the project.
                    .toolbar(removing: .title)
            } else {
                ProjectsView()
            }
        } detail: {
            NavigationStack(path: $detailPath) {
                EmptyState("No Task Selected", systemImage: "sidebar.left", description: Text("Pick a task in the sidebar."))
                    // What the sidebar opens sits right over this placeholder: nothing to go back to.
                    .destinations(hidesBack: detailPath.count <= 1)
            }
        }
    }
}

private extension View {
    /// Where a task, plan, schedule or chat link goes, in either layout.
    func destinations(hidesBack: Bool = false) -> some View {
        navigationDestination(for: Int.self) { TaskDetailView(taskID: $0).navigationBarBackButtonHidden(hidesBack) }
            .navigationDestination(for: ScheduleLink.self) { ScheduleDetailView(scheduleID: $0.id).navigationBarBackButtonHidden(hidesBack) }
            .navigationDestination(for: PlanLink.self) { PlanDetailView(planID: $0.id).navigationBarBackButtonHidden(hidesBack) }
            .navigationDestination(for: ChatLink.self) { ChatDestination(projectID: $0.projectID).navigationBarBackButtonHidden(hidesBack) }
    }
}

private struct ChatDestination: View {
    @Environment(RemoteModel.self) private var model
    let projectID: UUID

    var body: some View {
        if let project = model.state.projects.first(where: { $0.id == projectID }) { ChatView(project: project) }
    }
}

/// Picks the project the sidebar lists. Also holds what the project list's menu does on a narrow screen.
private struct ProjectSwitcher: View {
    @Environment(RemoteModel.self) private var model
    let project: Project
    @Binding var selection: UUID
    @State private var confirmingForget = false

    var body: some View {
        Menu {
            Picker("Project", selection: $selection) {
                ForEach(model.state.projects) { project in
                    let waiting = model.tasks(in: project.id).filter(\.status.needsAttention).count
                    Text(project.name)
                        .badge(waiting)
                        .tag(project.id)
                }
            }
            Divider()
            Button("Forget This Mac", systemImage: "xmark.circle", role: .destructive) { confirmingForget = true }
        } label: {
            HStack {
                Text(project.name).font(.title2.bold()).foregroundStyle(.primary).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.footnote.bold()).foregroundStyle(.secondary)
                Spacer()
            }
            .contentShape(.rect)
        }
        .tint(.primary)
        .accessibilityLabel("Project: \(project.name)")
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .confirmationDialog("Forget this Mac?", isPresented: $confirmingForget) {
            Button("Forget", role: .destructive) { model.forget() }
        } message: {
            Text("To connect again you'll need a new code from Shift on your Mac.")
        }
    }
}

/// Why Shift wants notifications, before iOS asks: a "Don't Allow" there can only be undone in Settings.
private struct NotificationsOffer: View {
    @Environment(RemoteModel.self) private var model

    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "bell.badge")
                .font(.system(size: 56))
                .foregroundStyle(.tint)
            Text("Know when a task needs you")
                .font(.title2.bold())
                .multilineTextAlignment(.center)
            Text("Shift tells you when a task on your Mac is ready for review or waiting on an answer, so you don't have to keep checking.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Spacer()
            Button {
                Task { await model.allowNotifications() }
            } label: {
                Text("Allow Notifications").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            Button("Not Now") { model.declineNotifications() }
        }
        .padding(24)
        .presentationDetents([.medium])
        .interactiveDismissDisabled()
    }
}

/// Says so whenever the Mac can't be reached, and what's on screen is as of the last time it could.
private struct LinkBanner: View {
    @Environment(RemoteModel.self) private var model

    var body: some View {
        switch model.link {
        case .online: EmptyView()
        case .connecting: banner("Connecting to your Mac…", "antenna.radiowaves.left.and.right")
        case .offline: banner("Mac offline. Reconnecting…", "wifi.slash")
        case .refused: banner("Your Mac refused this iPhone. Pair it again if you revoked it.", "lock.slash")
        }
    }

    private func banner(_ text: String, _ symbol: String) -> some View {
        Label(text, systemImage: symbol)
            .font(.footnote)
            .frame(maxWidth: .infinity)
            .padding(8)
            .background(.bar)
    }
}

private struct PairingView: View {
    @Environment(RemoteModel.self) private var model
    @State private var link = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label("On your Mac, open Shift and choose Shift > Settings > Devices > Pair iPhone.", systemImage: "1.circle")
                    Label("Point this iPhone's Camera at the code, and open the link it finds.", systemImage: "2.circle")
                    Label("Both need Tailscale, signed in to the same account.", systemImage: "3.circle")
                }
                Section("Or paste the link") {
                    TextField("shift-remote://…", text: $link)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit(openLink)
                    Button("Pair", action: openLink).disabled(link.isEmpty)
                }
            }
            .navigationTitle("Connect to Your Mac")
        }
    }

    private func openLink() {
        if let url = URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines)) { model.open(link: url) }
    }
}
