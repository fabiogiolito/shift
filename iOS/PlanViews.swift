import ShiftProtocol
import SwiftUI

// Plans on the phone, as on the Mac: read the document as the agent writes it, edit it, ask for changes, tag, delete,
// and approve it into a task. Show in Finder stays on the Mac.

/// What opens a plan's page in the navigation stack.
struct PlanLink: Hashable {
    let id: UUID
}

/// In a project's list, between its tasks and the scheduled ones.
struct PlanRow: View {
    @Environment(RemoteModel.self) private var model
    let plan: Plan
    @State private var addingTag = false
    @State private var confirmingDelete = false

    var body: some View {
        NavigationLink(value: PlanLink(id: plan.id)) {
            HStack(alignment: .firstLineCenter, spacing: 12) {
                Group {
                    if model.planActivity(plan.id) != nil {
                        StatusIcon(status: .working, size: 18)
                    } else {
                        Image(systemName: plan.error == nil ? "doc.text" : "exclamationmark.circle.fill")
                            .foregroundStyle(plan.error == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                    }
                }
                .frame(width: 18)
                .alignmentGuide(.firstLineCenter) { $0[VerticalAlignment.center] }
                VStack(alignment: .leading, spacing: 2) {
                    Text(plan.title).lineLimit(2).lineSpacing(-2) // Not .lineHeight(.tight): it clips g, p and y.
                        .alignmentGuide(.firstLineCenter) { $0[.firstTextBaseline] - 6 }
                    if plan.tags?.isEmpty == false { TaskTags(tags: plan.tags, project: model.state.projects.first { $0.id == plan.projectID }) }
                    Text(model.planActivity(plan.id) ?? plan.error ?? "Ready to review")
                        .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        .contextMenu {
            if model.link == .online { PlanMenuItems(plan: plan, addingTag: $addingTag, confirmingDelete: $confirmingDelete) }
        }
        .planDialogs(plan, addingTag: $addingTag, confirmingDelete: $confirmingDelete)
    }
}

/// Tags and Delete: a plan's context menu and its page's More menu.
private struct PlanMenuItems: View {
    @Environment(RemoteModel.self) private var model
    let plan: Plan
    @Binding var addingTag: Bool
    @Binding var confirmingDelete: Bool

    var body: some View {
        if let project = model.state.projects.first(where: { $0.id == plan.projectID }) {
            Menu("Tags", systemImage: "tag") {
                ForEach(project.tagNames, id: \.self) { name in
                    Toggle(name, isOn: Binding {
                        plan.tags?.contains { $0.caseInsensitiveCompare(name) == .orderedSame } == true
                    } set: { on in
                        Task { on ? await model.addTags(planID: plan.id, name) : await model.removeTag(planID: plan.id, name) }
                    })
                }
                Button("New Tag…", systemImage: "plus") { addingTag = true }
            }
        }
        Button("Delete Plan…", systemImage: "trash", role: .destructive) { confirmingDelete = true }
    }
}

private struct PlanDialogs: ViewModifier {
    @Environment(RemoteModel.self) private var model
    let plan: Plan
    @Binding var addingTag: Bool
    @Binding var confirmingDelete: Bool
    var deleted: () -> Void
    @State private var text = ""

    func body(content: Content) -> some View {
        content
            .alert("New Tag", isPresented: $addingTag) {
                TextField("Name", text: $text)
                Button("Add") { Task { await model.addTags(planID: plan.id, text); text = "" } }
                Button("Cancel", role: .cancel) { text = "" }
            } message: {
                Text("Separate several tags with commas.")
            }
            .confirmationDialog("Delete “\(plan.title)”?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                Button("Delete Plan", role: .destructive) {
                    Task {
                        await model.deletePlan(plan.id)
                        deleted()
                    }
                }
            } message: {
                Text("Its file goes to the Trash on your Mac.")
            }
    }
}

extension View {
    fileprivate func planDialogs(_ plan: Plan, addingTag: Binding<Bool>, confirmingDelete: Binding<Bool>,
                                 deleted: @escaping () -> Void = {}) -> some View {
        modifier(PlanDialogs(plan: plan, addingTag: addingTag, confirmingDelete: confirmingDelete, deleted: deleted))
    }
}

/// The plan's document as it's written. Approve turns it into a task, shown here in its place; the prompt bar asks the
/// agent for changes; Edit changes the Markdown by hand.
struct PlanDetailView: View {
    @Environment(RemoteModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let planID: UUID
    /// nil until it's first fetched.
    @State private var text: String?
    @State private var editing = false
    @State private var draft = ""
    @State private var approving = false
    @State private var approvedTask: Int?
    @State private var addingTag = false
    @State private var confirmingDelete = false

    var body: some View {
        // The Mac's reply can come just ahead of the task itself.
        if let approvedTask, model.task(approvedTask) != nil {
            TaskDetailView(taskID: approvedTask)
        } else if let plan = model.plan(planID) {
            let writing = model.planActivity(planID) != nil
            Group {
                if editing {
                    TextEditor(text: $draft)
                        .font(.body.monospaced())
                        .contentMargins(.horizontal, 12, for: .scrollContent)
                } else {
                    document(plan, writing: writing)
                }
            }
            .safeAreaBar(edge: .bottom) {
                if !writing && !editing {
                    PromptBar(placeholder: "What should change in the plan?") {
                        await model.revisePlan(planID, text: $0, attachments: $1)
                    }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if editing {
                    Button("Done", systemImage: "checkmark") {
                        let edited = draft
                        text = edited
                        editing = false
                        Task { await model.savePlanText(planID, edited) }
                    }
                } else {
                    if writing {
                        Button("Stop", systemImage: "stop.fill") { Task { await model.stopPlan(planID) } }
                    } else {
                        Button("Edit", systemImage: "pencil") {
                            draft = text ?? ""
                            editing = true
                        }
                        .disabled(text == nil || model.link != .online)
                    }
                    Menu("More", systemImage: "ellipsis") {
                        PlanMenuItems(plan: plan, addingTag: $addingTag, confirmingDelete: $confirmingDelete)
                    }
                    .disabled(model.link != .online)
                }
            }
            .planDialogs(plan, addingTag: $addingTag, confirmingDelete: $confirmingDelete) { dismiss() }
            // What the agent has written so far, while it writes, then all of it. Again when the Mac changes the plan or
            // comes back.
            .task(id: "\(writing) \(plan.title) \(plan.prompts.count) \(model.link == .online)") {
                repeat {
                    if let fresh = await model.planText(planID) { text = fresh }
                    guard writing else { break }
                    try? await Task.sleep(for: .seconds(1))
                } while !Task.isCancelled
            }
        } else {
            EmptyState("Plan Deleted", systemImage: "doc.text", description: Text("It was approved or deleted on your Mac."))
        }
    }

    private func document(_ plan: Plan, writing: Bool) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 12) {
                    if plan.tags?.isEmpty == false {
                        TaskTags(tags: plan.tags, project: model.state.projects.first { $0.id == plan.projectID }, large: true)
                    }
                    if writing {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text(model.planActivity(planID) ?? "Writing the plan…")
                        }
                        .foregroundStyle(.secondary)
                    } else if let error = plan.error {
                        Label(error, systemImage: "exclamationmark.circle.fill").foregroundStyle(.red)
                    }
                    if let parent = plan.createdBy, model.task(parent) != nil {
                        NavigationLink("Created by #\(parent)", value: parent)
                    }
                    Button {
                        approving = true
                        Task {
                            approvedTask = await model.approvePlan(planID)
                            approving = false
                        }
                    } label: {
                        Text("Approve").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(writing || approving || model.link != .online)
                }
                if let text {
                    MarkdownText(text: text)
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
