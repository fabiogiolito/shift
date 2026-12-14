import SwiftUI
import ShiftCore

/// The bottom bar of a task waiting on the user: what the agent asks, wants to do or couldn't do, and the ways to answer.
struct ResponsePanel: View {
    @Environment(AppModel.self) private var model
    @Environment(SetupFlow.self) private var setup
    @Environment(\.textScale) private var textScale
    let task: TaskItem
    /// The tallest the panel gets before its content scrolls.
    let maxHeight: CGFloat

    /// Index into the options; `options.count` is "Something else". Nothing is chosen at first.
    @State private var choice: Int?
    @State private var text = ""
    @State private var attachments: [URL] = []
    @State private var contentHeight: CGFloat = 0
    @FocusState private var choicesFocused: Bool
    @FocusedValue(\.editingNewTask) private var editingNewTask

    /// Every task that needs the user gets the panel instead of the plain prompt field.
    static func shows(_ task: TaskItem) -> Bool {
        task.status == .blocked || (task.status == .needsInput && (task.question != nil || task.approvalRequest != nil))
    }

    private var options: [String] { task.options ?? [] }
    private var hasChoices: Bool { !options.isEmpty && task.approvalRequest == nil }
    private var somethingElse: Bool { choice == options.count }
    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var reply: String? {
        guard let choice else { return nil }
        return choice < options.count ? options[choice] : (trimmed.isEmpty && attachments.isEmpty ? nil : trimmed)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    message.frame(maxWidth: .infinity, alignment: .leading)
                    trailingActions
                }
                if task.isUsageLimited { limitReset }
                // Nothing reaches a signed-out agent: Sign In is the way on.
                if task.isSignedOut {
                } else if hasChoices {
                    choices
                } else {
                    PromptField(placeholder: placeholder, focusOnAppear: true, draftKey: "task \(task.id)", commands: [.tag]) { model.sendPrompt(taskID: task.id, text: $0, attachments: $1) }
                }
            }
            .padding(16)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: min(contentHeight, maxHeight))
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
        // Blue, red or orange like the task's status icon: the task is waiting on this.
        .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(task.statusColor, lineWidth: 1.5))
        .padding(12)
    }

    private var label: String {
        if task.approvalRequest != nil { "The agent wants to" }
        else if task.isSignedOut { "Signed out of \(task.agent.displayName)" }
        else if task.isUsageLimited { "Paused until the limit resets" }
        else if task.status == .blocked { "Couldn't continue" }
        else { "The agent needs a decision" }
    }

    private var placeholder: String {
        if task.approvalRequest != nil { "Or tell the agent something else…" }
        else if task.isUsageLimited { "Queue a message for when it resumes…" }
        else if task.status == .blocked { "Give instructions…" }
        else { "Answer…" }
    }

    /// Long reasons (e.g. tool output) keep their first line as the message and the rest as detail under it.
    private var message: some View {
        let text = task.isSignedOut ? "Sign in again and this task continues where it stopped."
            : task.approvalRequest ?? task.question ?? task.blockedReason ?? ""
        let lines = text.split(separator: "\n", maxSplits: 1).map(String.init)
        let first = lines.first ?? text
        return VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.subheadline).foregroundStyle(.secondary)
            Text(MarkdownText.inline(first, scale: textScale))
                .font(.scaled(.body, textScale))
                .textSelection(.enabled)
            if lines.count > 1 {
                ScrollView {
                    Text(lines[1].trimmingCharacters(in: .whitespacesAndNewlines))
                        .font(.scaled(.callout, textScale, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 64) // about 4 lines
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var trailingActions: some View {
        if task.approvalRequest != nil {
            Button("Deny") { model.answerApproval(taskID: task.id, allow: false) }.buttonStyle(.glass)
            Button("Allow") { model.answerApproval(taskID: task.id, allow: true) }.buttonStyle(.glassProminent)
        } else if task.isSignedOut {
            Button("Sign In…") { setup.signInAgain(task.agent) }.buttonStyle(.glassProminent)
        } else if task.isUsageLimited {
            // Continue once the limit has reset; before that it would only hit the limit again.
        } else if task.canResume {
            Button("Continue") { model.resume(taskID: task.id) }.buttonStyle(.glassProminent)
        }
    }

    private var restartsAutomatically: Bool { task.staysPausedAfterLimit != true }

    /// Usage limit reached: a countdown to the reset, whether to restart by itself then, and Continue Task once it has
    /// reset (or when nothing says when).
    private var limitReset: some View {
        // Re-read every few seconds: the reset passing changes the row.
        TimelineView(.periodic(from: .now, by: 5)) { _ in
            // One row when it fits; otherwise the controls go under the countdown rather than squeezing it and the toggle.
            ViewThatFits(in: .horizontal) {
                HStack { limitStatus; Spacer(); restartToggle; limitButtons }
                VStack(alignment: .leading, spacing: 8) {
                    limitStatus
                    HStack { Spacer(); restartToggle; limitButtons }
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack { limitStatus; Spacer(); restartToggle }
                    HStack { Spacer(); limitButtons }
                }
                VStack(alignment: .trailing, spacing: 8) {
                    limitStatus.frame(maxWidth: .infinity, alignment: .leading)
                    restartToggle
                    HStack { limitButtons }
                }
            }
        }
    }

    private var limitStatus: some View {
        Label {
            if let resetsAt = model.limitResetsAt(taskID: task.id), model.waitsForLimit(task.id) {
                HStack(spacing: 4) {
                    Text(restartsAutomatically ? "Restarts automatically in" : "Limit resets in")
                    Text(timerInterval: Date.now...max(resetsAt, .now), countsDown: true).font(.body.monospaced())
                }
            } else {
                Text(restartsAutomatically && model.limitResetsAt(taskID: task.id) != nil ? "Limit has reset, restarting…"
                     : "Continue once the limit has reset")
            }
        } icon: {
            Image(systemName: "pause.circle.fill")
        }
        .foregroundStyle(.secondary)
        .fixedSize()
    }

    private var restartToggle: some View {
        Toggle("Restart task automatically", isOn: Binding(
            get: { restartsAutomatically }, set: { model.setRestartsAfterLimit(taskID: task.id, $0) }))
            .toggleStyle(.switch)
            .controlSize(.small)
            .fixedSize()
    }

    @ViewBuilder private var limitButtons: some View {
        // Another agent isn't held by this one's limit: the task goes on there now.
        let others = AgentKind.allCases.filter { $0 != task.agent && model.installedAgents[$0] != nil }
        if !others.isEmpty {
            Menu("Continue with") {
                ForEach(others) { other in
                    Section {
                        Button("Default model") { model.setAgent(taskID: task.id, to: other, model: "") }
                        ForEach(model.models[other] ?? []) { option in
                            Button(option.name) { model.setAgent(taskID: task.id, to: other, model: option.id) }
                        }
                    } header: {
                        Label(other.displayName, image: other.icon)
                    }
                }
                // An agent updated since may offer new models.
                .onAppear { Task { await model.reloadModels() } }
            }
            .buttonStyle(.glass)
            .fixedSize()
        }
        if !model.waitsForLimit(task.id) && !(restartsAutomatically && model.limitResetsAt(taskID: task.id) != nil) {
            Button("Continue Task") { model.resume(taskID: task.id) }.buttonStyle(.glassProminent).fixedSize()
        }
    }

    /// Suggested replies as a radio group, the last row opening a field for anything else, and one Send.
    private var choices: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Reply", selection: $choice) {
                ForEach(options.indices, id: \.self) { Text(options[$0]).tag(Optional($0)) }
                Text("Something else").tag(Optional(options.count))
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            .focused($choicesFocused)
            if somethingElse {
                PromptField(placeholder: task.status == .blocked ? "Give instructions…" : "Answer…", focusOnAppear: true,
                            externalText: $text, externalAttachments: $attachments, commands: [.tag])
            }
            HStack {
                Spacer()
                Button("Send") {
                    guard let reply else { return }
                    model.sendPrompt(taskID: task.id, text: reply, attachments: somethingElse ? attachments.map(\.path) : [])
                    choice = nil
                    text = ""
                    attachments = []
                }
                .buttonStyle(.glassProminent)
                .disabled(reply == nil)
                .keyboardShortcut(editingNewTask == true ? nil : KeyboardShortcut(.return, modifiers: .command))
                .help("Send (⌘↩)")
            }
        }
        .onAppear { choicesFocused = true }
    }
}
