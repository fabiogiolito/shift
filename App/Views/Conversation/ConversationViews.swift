import SwiftUI
import ShiftCore

// What an agent did, shared by a task's prompts and the project chat.

/// A turn from top to bottom: the prompt, then what the agent did about it.
struct TurnView: View, Equatable {
    let turn: TranscriptTurn
    /// The prompts the turn answers. Empty for logs from before Shift recorded which.
    let prompts: [Prompt]
    let reader: TranscriptReader?
    @Environment(\.textScale) private var textScale

    /// A conversation updates many times a second while a reply arrives, in only its last turn.
    static func == (a: Self, b: Self) -> Bool { a.turn == b.turn && a.prompts == b.prompts && a.reader === b.reader }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let note = turn.note {
                Label(note, systemImage: "info.circle").foregroundStyle(.secondary)
            }
            ForEach(prompts) { PromptBubble(prompt: $0) }
            if let text = turn.text {
                // Shift's own instructions, not the user's words.
                Text(text).foregroundStyle(.secondary).lineLimit(3).textSelection(.enabled)
            }
            if let done = turn.answer {
                // Done: the work folds away under one line, leaving the answer.
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 12) { ForEach(done.work) { sectionView($0) } }
                        .padding(.top, 12)
                } label: {
                    Text(TranscriptTurn.summary(of: done.work)).foregroundStyle(.secondary)
                }
                sectionView(done.answer)
            } else {
                ForEach(turn.sections) { sectionView($0) }
            }
        }
        .font(.scaled(.body, textScale))
        .lineSpacing(2 * textScale) // Long replies read easier with a little air between lines.
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func sectionView(_ section: TranscriptSection) -> some View {
        switch section {
        case .message(_, let text): MarkdownText(text: text)
        case .steps(_, let steps): StepsView(steps: steps, reader: reader)
        case .error(_, let text) where TaskItem.isUsageLimit(text):
            Label(text, systemImage: "pause.circle.fill").foregroundStyle(.orange).textSelection(.enabled)
        case .error(_, let text):
            Label(text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).textSelection(.enabled)
        case .approval(_, let summary):
            Label {
                Text(.init("Asked to \(summary)"))
            } icon: {
                Image(systemName: "hand.raised.fill")
            }
            .foregroundStyle(.blue).textSelection(.enabled)
        }
    }
}

struct PromptBubble: View {
    let prompt: Prompt
    @Environment(\.textScale) private var textScale

    var body: some View {
        // A group box, for the same background as the prompts of a task.
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                if !prompt.text.isEmpty { Text(prompt.text).font(.scaled(.body, textScale)).textSelection(.enabled) }
                if !prompt.attachments.isEmpty {
                    ScrollView(.horizontal) {
                        HStack(spacing: 6) {
                            ForEach(prompt.attachments, id: \.self) { AttachmentChip(url: URL(fileURLWithPath: $0)) }
                        }
                    }
                    .scrollIndicators(.never)
                }
            }
            .padding(6)
        }
    }
}

/// Consecutive tool steps as one line that expands. A failed step is only marked inside: agents hit
/// and work past these all the time, and a failure that ends the run shows as its own error.
private struct StepsView: View {
    let steps: [TranscriptStep]
    let reader: TranscriptReader?

    var body: some View {
        DisclosureGroup {
            ForEach(steps) { StepRow(step: $0, reader: reader) }
        } label: {
            Text(TranscriptStep.summary(steps)).foregroundStyle(.secondary)
        }
    }
}

/// One step; opening it shows its output, the start of it until Show all is clicked.
private struct StepRow: View {
    /// More than this at once, in one piece of selectable text, stalls the window.
    private static let limit = 300_000

    let step: TranscriptStep
    let reader: TranscriptReader?
    @State private var full: String?
    @State private var isLoading = false
    @Environment(\.textScale) private var textScale

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 6) {
                if let detail = step.detail, !detail.isEmpty, detail != step.title {
                    Text(detail).font(.scaled(.callout, textScale, design: .monospaced)).textSelection(.enabled)
                }
                if let output = full ?? (step.preview.isEmpty ? nil : step.preview) {
                    Text(String(output.prefix(Self.limit))).font(.scaled(.callout, textScale, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                    if full == nil && step.isTruncated {
                        Button(isLoading ? "Loading…" : "Show all") {
                            isLoading = true
                            Task { full = await reader?.fullOutput(of: step) ?? step.preview }
                        }
                        .disabled(isLoading)
                    } else if output.count > Self.limit {
                        Text("Too long to show in full.").font(.scaled(.callout, textScale)).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label {
                Text(step.title).lineLimit(1).truncationMode(.middle)
            } icon: {
                Image(systemName: step.symbol)
            }
            .foregroundStyle(step.failure == nil ? .secondary : Color.red)
        }
    }
}

private extension TranscriptStep {
    var symbol: String {
        switch kind {
        case .command: "terminal"
        case .read: "doc.text"
        case .edit: "pencil"
        case .search: "magnifyingglass"
        case .web: "globe"
        case .agent: "person.2"
        case .other: "wrench.and.screwdriver"
        }
    }
}
