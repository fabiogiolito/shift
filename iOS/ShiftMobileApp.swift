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
    /// The project whose tasks are listed. Nil on a narrow screen while the project list shows.
    @State private var projectID: UUID?
    /// The last project picked, for a wide screen to list when none is picked.
    @AppStorage("lastProject") private var lastProject = ""
    /// What the task list has open in the detail column.
    @State private var selection: DetailItem?
    /// What was opened from inside it, such as a schedule's run or a plan's parent task.
    @State private var detailPath = NavigationPath()
    @State private var columns = NavigationSplitViewVisibility.doubleColumn
    @State private var compactColumn = NavigationSplitViewColumn.sidebar

    #if DEBUG
    /// SHIFT_OPEN, to reach a screen without taps (screenshots): `project=<id>,schedule=<id>,plan=<id>,chat=<project id>,task=<number>`, in order `new` after a project: its new task screen.
    private func openDebugPath() {
        for item in (ProcessInfo.processInfo.environment["SHIFT_OPEN"] ?? "").split(separator: ",") {
            let parts = item.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "project": if let id = UUID(uuidString: parts[1]) { projectID = id; compactColumn = .content }
            case "schedule": if let id = UUID(uuidString: parts[1]) { selection = .schedule(id) }
            case "plan": if let id = UUID(uuidString: parts[1]) { selection = .plan(id) }
            case "task": if let id = Int(parts[1]) { if selection == nil { selection = .task(id) } else { detailPath.append(id) } }
            case "chat": if let id = UUID(uuidString: parts[1]) { selection = .chat(id) }
            default: break
            }
        }
        if selection != nil { compactColumn = .detail }
    }
    #endif

    var body: some View {
        Group {
            if !model.isPaired && !model.isDemo {
                PairingView()
            } else {
                // A stack, not a safe area inset: the navigation bar ignores an inset and ends up under the banner.
                VStack(spacing: 0) {
                    LinkBanner()
                    split
                }
                #if DEBUG
                .task { openDebugPath() }
                #endif
                // A tapped notification: its task, over its project. Waits for the task to arrive after a cold launch.
                .onChange(of: model.openedTask.flatMap(model.task)?.projectID, initial: true) { _, projectID in
                    guard let projectID, let taskID = model.openedTask else { return }
                    self.projectID = projectID
                    selection = .task(taskID)
                    compactColumn = .detail
                    model.openedTask = nil
                }
                .onChange(of: projectID) { if let projectID { lastProject = projectID.uuidString } }
            }
        }
        .task(id: model.isPaired) { await model.checkNotifications() }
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

    /// The picked project, or on a wide screen, where the task list always shows, the last one picked or the first.
    private var currentProject: Project? {
        let projects = model.state.projects
        return projects.first { $0.id == projectID }
            ?? projects.first { $0.id.uuidString == lastProject }
            ?? projects.first
    }

    /// The project picked from the projects list or the title menu. Another project closes what's open, which isn't in it.
    private var pickedProject: Binding<UUID?> {
        Binding { projectID } set: {
            if $0 != nil, $0 != currentProject?.id { selection = nil }
            projectID = $0
        }
    }

    /// Projects, their tasks, and a task. A narrow screen (an iPhone, a folded iPhone Duo) stacks them; a wide one
    /// (an unfolded iPhone Duo, an iPad) shows the tasks beside the task, with the projects one tap away.
    /// The system moves between the two as the device folds, rotates or resizes, keeping what's open.
    private var split: some View {
        NavigationSplitView(columnVisibility: $columns, preferredCompactColumn: $compactColumn) {
            ProjectsView(selection: pickedProject)
        } content: {
            if let project = currentProject {
                TaskListView(projectID: project.id, selection: $selection, projectPicker: AnyView(
                    Picker("Project", selection: Binding { project.id } set: { pickedProject.wrappedValue = $0 }) {
                        ForEach(model.state.projects) { Text($0.name).tag($0.id) }
                    }))
                    .id(project.id)
            }
        } detail: {
            NavigationStack(path: $detailPath) {
                Group {
                    switch selection {
                    case .task(let id): TaskDetailView(taskID: id)
                    case .chat(let id): ChatDestination(projectID: id)
                    case .plan(let id): PlanDetailView(planID: id)
                    case .schedule(let id): ScheduleDetailView(scheduleID: id)
                    case nil: EmptyState("No Task Selected", systemImage: "checklist", description: Text("Pick a task to see it here."))
                    }
                }
                .id(selection) // Fresh state for each item picked.
                .navigationDestination(for: Int.self) { TaskDetailView(taskID: $0) }
                .navigationDestination(for: ScheduleLink.self) { ScheduleDetailView(scheduleID: $0.id) }
            }
            .onChange(of: selection) { detailPath = NavigationPath() }
        }
        // A narrow screen doesn't push the detail column for the task list's selection by itself: show it, and
        // forget the selection on the way back, so the same row opens again.
        .onChange(of: selection) { if selection != nil { compactColumn = .detail } }
        .onChange(of: compactColumn) { if sizeClass == .compact, compactColumn != .detail { selection = nil } }
    }
}

/// What a row in the task list opens in the detail column. The list selects it: links to it from anywhere else
/// wouldn't reach the detail column.
enum DetailItem: Hashable {
    case task(Int)
    case chat(UUID)
    case plan(UUID)
    case schedule(UUID)
}

private struct ChatDestination: View {
    @Environment(RemoteModel.self) private var model
    let projectID: UUID

    var body: some View {
        if let project = model.state.projects.first(where: { $0.id == projectID }) { ChatView(project: project) }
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
        if !model.isDemo {
            status
        } else if !Self.inScreenshots {
            HStack {
                Label("Demo. Connect to your Mac to use Shift.", systemImage: "play.rectangle")
                Spacer()
                Button("Connect") { model.endDemo() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            .font(.footnote)
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(.bar)
        }
    }

    /// The App Store screenshots (scripts/ios-screenshots.sh) show the demo without saying so.
    #if DEBUG
    private static let inScreenshots = ProcessInfo.processInfo.environment["SHIFT_DEMO"] != nil
    #else
    private static let inScreenshots = false
    #endif

    @ViewBuilder private var status: some View {
        // Before anything arrived, the projects screen itself says what's going on.
        switch model.hasState ? model.link : .online {
        case .online: EmptyView()
        case .connecting: banner(model.clients.count > 1 ? "Connecting to your Macs…" : "Connecting to your Mac…", "antenna.radiowaves.left.and.right")
        case .offline: banner(model.clients.count > 1 ? "Macs offline. Reconnecting…" : "Mac offline. Reconnecting…", "wifi.slash")
        case .refused: banner(model.clients.count > 1 ? "Your Macs refused this iPhone. Pair again if you revoked it."
                              : "Your Mac refused this iPhone. Pair it again if you revoked it.", "lock.slash")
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

struct PairingView: View {
    @Environment(RemoteModel.self) private var model

    var body: some View {
        // Centered, scrolling only when large text makes it taller than the screen.
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 28) {
                    Image(systemName: "macbook.and.iphone")
                        .font(.system(size: 72, weight: .light))
                        .foregroundStyle(.tint)
                    BalancedText {
                        Text(model.isPaired ? "Add a Mac" : "Connect to your Mac")
                            .font(.largeTitle.bold())
                            .multilineTextAlignment(.center)
                    }
                    VStack(alignment: .leading, spacing: 16) {
                        step("1.circle.fill", "Install **Tailscale** on your Mac and this iPhone, and sign in to the same account on both. It's free.")
                        step("2.circle.fill", "On your Mac, open Shift, then **Settings > Devices** and click **Pair iPhone or Mac**.")
                        step("3.circle.fill", "Point this iPhone's Camera at the code on your Mac and open the link it finds.")
                    }
                    Link("Get Tailscale (Free)", destination: URL(string: "https://apps.apple.com/app/tailscale/id1470499037")!)
                        .buttonStyle(.bordered)
                    PasteButton(payloadType: String.self) { strings in
                        if let link = strings.first, let url = URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines)) {
                            Task { @MainActor in model.open(link: url) }
                        }
                    }
                    .labelStyle(.titleAndIcon)
                    .buttonBorderShape(.capsule)
                    if !model.isPaired {
                        // For App Review, and to look around before setting up the Mac.
                        Button("Try the Demo") { model.startDemo() }
                    }
                }
                .padding(32)
                .frame(maxWidth: 480)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private func step(_ symbol: String, _ text: LocalizedStringKey) -> some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: symbol).foregroundStyle(.tint)
        }
        .font(.body)
    }
}

/// The Macs this iPhone is paired with, each with its own connection.
struct MacsView: View {
    @Environment(RemoteModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var adding = false
    @State private var forgetting: ShiftClient?

    var body: some View {
        NavigationStack {
            List {
                ForEach(model.clients, id: \.pairing.server) { client in
                    LabeledContent(client.displayName, value: Self.status(client.link))
                        .swipeActions { Button("Forget", role: .destructive) { forgetting = client } }
                        .contextMenu { Button("Forget", systemImage: "trash", role: .destructive) { forgetting = client } }
                }
                Button("Add Mac", systemImage: "plus") { adding = true }
            }
            .navigationTitle("Macs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .sheet(isPresented: $adding) { PairingView() }
            // A link opened while adding: the root's alert asks, under this sheet.
            .onChange(of: model.proposedPairing) { if model.proposedPairing != nil { adding = false; dismiss() } }
            .confirmationDialog("Forget \(forgetting?.displayName ?? "this Mac")?",
                                isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } })) {
                Button("Forget", role: .destructive) { if let forgetting { model.forget(forgetting) } }
            } message: {
                Text("Its projects leave this iPhone. To connect again you'll need a new code from Shift on that Mac.")
            }
        }
    }

    static func status(_ link: ShiftClient.Link) -> String {
        switch link {
        case .online: "Online"
        case .connecting: "Connecting…"
        case .offline: "Offline"
        case .refused: "Revoked"
        }
    }
}
