import SwiftUI
import ShiftCore

/// The row pinned to the top of the task list.
struct ChatRow: View {
    /// What selects the chat in the task list's selection: no task has this id.
    static let id: TaskItem.ID = -1

    let replying: Bool
    /// The agent waits for the user to allow something.
    var waiting = false

    var body: some View {
        // Same icon square and spacing as TaskRow's title line, so the icons and text line up down the list.
        HStack(spacing: 6) {
            Image(systemName: "bubble.left.and.text.bubble.right")
                .resizable().scaledToFit()
                .frame(width: 14, height: 14)
                .foregroundStyle(.secondary)
            Text("Chat")
            Spacer()
            if waiting {
                Image(systemName: "hand.raised.fill").foregroundStyle(.blue)
            } else if replying {
                ProgressView().controlSize(.small)
            }
        }
    }
}

/// The project's one conversation, oldest first and scrolled to the newest. Not a task.
struct ChatView: View {
    @Environment(AppModel.self) private var model
    let project: Project
    @State private var reader: TranscriptReader?
    @State private var turns: [TranscriptTurn] = []
    /// The log was read once. Until then every prompt would look unanswered.
    @State private var loaded = false
    /// What the project's folder has checked out, which is what the agent works on.
    @State private var branch: String?
    @State private var confirmingNew = false
    /// Scrolled back from the newest message: shows the button that jumps down.
    @State private var scrolledUp = false
    /// At the newest message: what arrives scrolls into view. Scrolled back even a little, the text holds still.
    @State private var following = true

    private let bottom = "bottom"

    private func scrollDown(_ proxy: ScrollViewProxy) {
        proxy.scrollTo(bottom, anchor: .bottom)
        DispatchQueue.main.async { proxy.scrollTo(bottom, anchor: .bottom) }
    }

    var body: some View {
        let chat = model.chat(projectID: project.id)
        let replying = model.isReplying(projectID: project.id)
        ScrollViewReader { proxy in
            ScrollView {
                // Lazy, and anchored at the bottom: only the turns in view are built, newest first. A long chat's
                // replies otherwise took seconds to show.
                LazyVStack(alignment: .leading, spacing: 24) {
                    ForEach(turns) { turn in
                        TurnView(turn: turn, prompts: chat?.prompts.filter { turn.promptIDs.contains($0.id) } ?? [], reader: reader).equatable()
                    }
                    // Sent, and not in the log yet or waiting for the agent to take them.
                    if loaded {
                        let shown = Set(turns.flatMap(\.promptIDs))
                        ForEach(chat?.prompts.filter { !shown.contains($0.id) } ?? []) { PromptBubble(prompt: $0) }
                    }
                    if let error = model.chatErrors[project.id] {
                        Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).textSelection(.enabled)
                    }
                    Color.clear.frame(height: 1).id(bottom)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(TaskDetailView.margin)
            }
            // Opens on the newest message, but growth doesn't pull the view: following does that, only at the bottom.
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            // On send, and again once the bar grows its "Working…" row, after the safe area takes it in.
            .onChange(of: chat?.prompts.count) { scrollDown(proxy) }
            .onChange(of: replying) { if replying { scrollDown(proxy) } }
            // Follows the reply as it arrives, unless scrolled back to read. Growing doesn't count as scrolling back.
            .onScrollGeometryChange(for: [CGFloat].self) { geo in
                [geo.contentSize.height, geo.contentSize.height + geo.contentInsets.bottom - geo.visibleRect.maxY]
            } action: { old, new in
                if following && new[0] > old[0] {
                    scrollDown(proxy)
                } else {
                    following = new[1] < 20
                    scrolledUp = new[1] > 100
                }
            }
            .overlay(alignment: .bottom) {
                if scrolledUp {
                    Button("Scroll to Bottom", systemImage: "arrow.down") {
                        withAnimation { proxy.scrollTo(bottom, anchor: .bottom) }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .controlSize(.large)
                    .padding(.bottom, 8)
                    .transition(.opacity)
                }
            }
            .animation(.default, value: scrolledUp)
            .overlay {
                if chat == nil {
                    EmptyState("Chat About \(project.name)", systemImage: "bubble.left.and.text.bubble.right",
                               description: Text("Ask about any task, open or merged, and plan with the agent. It can start tasks, follow them and tell you how they went, merge them when you ask, and change the project's settings. It can also work in the project's folder, like switch branches, pull, push or release. It has the project's permissions."))
                }
            }
        }
        .safeAreaBar(edge: .bottom) {
            VStack(alignment: .trailing, spacing: 8) {
                if let request = model.chatApprovalRequest(projectID: project.id) {
                    approval(request)
                }
                // In the bar, not the transcript: Stop has to stay reachable when scrolled back through the conversation.
                if replying {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(model.isOffline ? TaskItem.offlineActivity : "Working…").foregroundStyle(.secondary)
                        Spacer()
                        Button("Stop", systemImage: "stop.fill") { model.stopChat(projectID: project.id) }.buttonStyle(.glass)
                    }
                    .padding(.leading, TaskDetailView.margin - 12)
                }
                PromptField(placeholder: "Ask or tell the agent anything…", focusOnAppear: true, draftKey: "chat \(project.id)", commands: [.task, .plan, .schedule]) {
                    model.sendChat(projectID: project.id, text: $0, attachments: $1)
                }
            }
            .padding(12)
        }
        .scrollEdgeEffectStyle(.hard, for: .top)
        .scrollEdgeEffectStyle(.soft, for: .bottom)
        .toolbar {
            ToolbarItem {
                Text("Chat").font(.title3).padding(.leading, TaskDetailView.margin - TaskDetailView.toolbarInset)
            }
            .sharedBackgroundVisibility(.hidden)
            ToolbarSpacer(.flexible)
            if let branch {
                ToolbarItem {
                    BranchButton(branch: branch, help: "The branch checked out in the project's folder, which the agent works on. Click to copy it.")
                }
                .sharedBackgroundVisibility(.hidden)
            }
            ToolbarItem(placement: .primaryAction) {
                Button("New Chat", systemImage: "square.and.pencil") { confirmingNew = true }
                    .disabled(chat == nil)
                    .help("Start a new conversation")
            }
        }
        // The project's folder and its base branch's server, for ⇧⌘T, ⇧⌘E, ⇧⌘O, ⌘R and ⇧⌘C.
        // Not for another Mac's project: its folder is there.
        .focusedSceneValue(\.openInTerminal, model.machineName(of: project.id) != nil ? nil : OpenInMenu.terminal().map { terminal in {
            ExternalApps().open(project.repoURL, withApp: terminal)
        } })
        .focusedSceneValue(\.openInFinder, model.machineName(of: project.id) != nil ? nil : { ExternalApps().open(project.repoURL, in: .finder) })
        .focusedSceneValue(\.openInEditor, model.machineName(of: project.id) != nil ? nil : OpenInMenu.editor().map { editor in
            TitledAction(title: "Open in \(ExternalApps().name(of: editor))") { ExternalApps().open(project.repoURL, withApp: editor) }
        })
        .focusedSceneValue(\.openPreview, project.isApp ? nil : TitledAction(title: "Open \(project.baseBranch) in Browser") {
            Task { if let url = await model.baseBrowserURL(projectID: project.id) { ExternalApps().openInBrowser(url) } }
        })
        .focusedSceneValue(\.copyPreviewLink, project.isApp ? nil : {
            Task { if let url = await model.baseBrowserURL(projectID: project.id) { copyToPasteboard(url.absoluteString) } }
        })
        .confirmationDialog("Start a new chat?", isPresented: $confirmingNew) {
            Button("New Chat", role: .destructive) {
                Task {
                    await model.newChat(projectID: project.id)
                    reader = nil
                    turns = []
                }
            }
        } message: {
            Text("This conversation is deleted, and the agent won't remember it.")
        }
        // The whole log the first time, then what's added, often: this is the reply arriving.
        .task(id: "\(String(describing: chat?.id))\(replying)") {
            if reader == nil { reader = model.chatTranscript(projectID: project.id) }
            repeat {
                if let new = await reader?.update() { turns = new }
                loaded = true
                guard replying else { break }
                try? await Task.sleep(for: .milliseconds(300))
            } while !Task.isCancelled
        }
        .onAppearAndActivate(id: "\(project.id)\(replying)") { branch = await model.checkedOutBranch(projectID: project.id) }
    }

    /// What the agent wants to do, like a task's response panel.
    private func approval(_ request: String) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("The agent wants to").font(.subheadline).foregroundStyle(.secondary)
                Text(MarkdownText.inline(request, scale: 1))
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("Deny") { model.answerChatApproval(projectID: project.id, allow: false) }.buttonStyle(.glass)
            Button("Allow") { model.answerChatApproval(projectID: project.id, allow: true) }.buttonStyle(.glassProminent)
        }
        .padding(16)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
    }
}
