import ShiftProtocol
import SwiftUI

// The agent, model and permissions a task runs with, and each agent's usage, as the Mac's footer has them.

extension AgentKind {
    /// Monochrome template mark in the shared asset catalog, sized like a symbol at body size.
    var icon: String { self == .claudeCode ? "agent-claude" : "agent-codex" }
}

/// One menu for the agent, its model and the permissions: a submenu per agent with its models, as on the Mac.
/// Picking another agent's model switches agent. nil `agentModels` (a Mac too old to say) shows nothing.
struct AgentMenu: View {
    @Environment(RemoteModel.self) private var model
    let projectID: UUID
    let agent: AgentKind
    /// "" is the agent's own default.
    let modelID: String
    let permissions: AgentPermissions
    /// A working task keeps its agent: switching starts a new session, so not in the middle of a turn.
    var keepsAgent = false
    /// False in a toolbar, which has room for the icon only.
    var showsName = true
    let onModel: (AgentKind, String) -> Void
    let onPermissions: (AgentPermissions) -> Void
    @State private var showsUsage = false

    var body: some View {
        if let agents = model.agentModels(projectID: projectID) {
            Menu {
                Section("Agent and Model") {
                    ForEach(AgentKind.allCases) { kind in
                        let options = agents[kind]
                        Menu {
                            Picker("Model", selection: Binding(get: { kind == agent ? modelID : "\u{0}" }, set: { onModel(kind, $0) })) {
                                Text("Default model").tag("")
                                ForEach(options ?? []) { Text($0.name).tag($0.id) }
                                // A saved model the agent no longer lists stays selectable.
                                if kind == agent, !modelID.isEmpty, !(options ?? []).contains(where: { $0.id == modelID }) {
                                    Text(modelID).tag(modelID)
                                }
                            }
                        } label: {
                            Label(options == nil ? "\(kind.displayName) (not installed)" : kind.displayName, image: kind.icon)
                        }
                        .disabled(options == nil || (keepsAgent && kind != agent))
                    }
                }
                Section("Permissions") {
                    Picker("Permissions", selection: Binding(get: { permissions }, set: onPermissions)) {
                        ForEach(AgentPermissions.allCases) { Label($0.displayName, systemImage: $0.symbol).tag($0) }
                    }
                }
                if model.usage(projectID: projectID)[agent]?.windows.isEmpty == false {
                    Button("Usage Limits", systemImage: "gauge.with.dots.needle.33percent") { showsUsage = true }
                }
            } label: {
                if showsName {
                    HStack(spacing: 4) {
                        Image(agent.icon)
                        Text(model.modelName(modelID, for: agent, projectID: projectID)).lineLimit(1)
                    }
                    .font(.subheadline)
                    .foregroundStyle(Color.secondary)
                    .padding(.horizontal, 6)
                    .frame(height: PromptBar.controlSize)
                } else {
                    Label("Agent", image: agent.icon)
                }
            }
            .accessibilityLabel("\(agent.displayName), \(model.modelName(modelID, for: agent, projectID: projectID)), \(permissions.displayName)")
            .sheet(isPresented: $showsUsage) { UsageView(projectID: projectID, agent: agent) }
        }
    }
}

/// Each agent's usage windows (session, week): how much is used, as a bar, and when it resets.
/// Opens on the task's agent; the other can be looked at too.
struct UsageView: View {
    @Environment(RemoteModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let projectID: UUID
    @State var agent: AgentKind

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Agent", selection: $agent) {
                        ForEach(AgentKind.allCases) { Text($0.displayName).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }
                if let usage = model.usage(projectID: projectID)[agent], !usage.windows.isEmpty {
                    Section {
                        ForEach(Array(usage.windows.enumerated()), id: \.offset) { _, window in UsageRow(window: window) }
                    }
                } else {
                    Text(model.agentModels(projectID: projectID)?[agent] == nil ? "\(agent.displayName) isn't installed on your Mac."
                         : "No usage information")
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Usage Limits")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done", systemImage: "checkmark") { dismiss() } }
        }
        .presentationDetents([.medium])
    }
}

private struct UsageRow: View {
    let window: AgentUsage.Window

    var body: some View {
        let used = 100 - window.percentLeft()
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("\(window.name) limit")
                Spacer()
                Text("\(Int(used.rounded()))% used").monospacedDigit().foregroundStyle(.secondary)
            }
            ProgressView(value: used, total: 100)
                .tint(used >= 90 ? .red : used >= 75 ? .orange : .accentColor)
            if let time = window.resetTime {
                Text("Resets \(time)").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}

extension AgentUsage.Window {
    /// "3:40 PM" today, "Fri 3:40 PM" later; nil once past.
    var resetTime: String? {
        guard let resetsAt, resetsAt > .now else { return nil }
        return Calendar.current.isDateInToday(resetsAt)
            ? resetsAt.formatted(date: .omitted, time: .shortened)
            : resetsAt.formatted(.dateTime.weekday().hour().minute())
    }
}
