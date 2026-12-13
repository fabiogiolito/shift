import ShiftProtocol
import SwiftUI

// Schedules on the phone: see them and their runs, Run Now, Pause and Resume, create, edit and delete them, and save
// one the chat drafted. Waking the Mac for runs asks for its password there.

/// In a project's list, between its tasks and the closed ones.
struct ScheduleRow: View {
    let schedule: Schedule

    var body: some View {
        NavigationLink(value: DetailItem.schedule(schedule.id)) {
            HStack(alignment: .firstLineCenter, spacing: 12) {
                Image(systemName: schedule.symbol)
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                    .alignmentGuide(.firstLineCenter) { $0[VerticalAlignment.center] }
                VStack(alignment: .leading, spacing: 2) {
                    Text(schedule.title).lineLimit(2).lineSpacing(-2) // Not .lineHeight(.tight): it clips g, p and y.
                        .alignmentGuide(.firstLineCenter) { $0[.firstTextBaseline] - 6 }
                    // Next run moves on as time passes.
                    TimelineView(.everyMinute) { _ in
                        Text(schedule.paused ? "Paused" : schedule.nextRunText.map { "Next: \($0)" } ?? "No more runs")
                            .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
        }
    }
}

struct ScheduleDetailView: View {
    @Environment(RemoteModel.self) private var model
    let scheduleID: UUID
    @State private var isBusy = false
    @State private var editing: Schedule?
    @State private var confirmingDelete = false

    var body: some View {
        if let schedule = model.schedule(scheduleID) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(schedule.title).font(.title2.bold())
                        Group {
                            TimelineView(.everyMinute) { _ in
                                Label(schedule.statusLine, systemImage: schedule.symbol)
                            }
                            Label("When done: \(schedule.finish.title)", systemImage: schedule.finish.symbol)
                        }
                        .foregroundStyle(.secondary)
                    }
                    actions(schedule)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Prompt").font(.subheadline).foregroundStyle(.secondary)
                        Text(schedule.prompt)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12))
                    }
                    runs(schedule)
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Menu("More", systemImage: "ellipsis") {
                    Button("Edit…", systemImage: "pencil") { editing = schedule }
                    Button("Delete Schedule…", systemImage: "trash", role: .destructive) { confirmingDelete = true }
                }
                .disabled(model.link(projectID: schedule.projectID) != .online)
            }
            .sheet(item: $editing) { ScheduleForm(draft: $0, isNew: false) }
            .confirmationDialog("Delete “\(schedule.title)”?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                Button("Delete Schedule", role: .destructive) { Task { await model.deleteSchedule(schedule.id) } }
            } message: {
                Text("It won't run again. Tasks it already started won't be deleted.")
            }
        } else {
            EmptyState("Schedule Deleted", systemImage: "calendar", description: Text("It was deleted on your Mac."))
        }
    }

    private func actions(_ schedule: Schedule) -> some View {
        HStack {
            Button { perform { _ = await model.runScheduleNow(schedule.id) } } label: {
                Text("Run Now").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            Button { perform { await model.setSchedulePaused(schedule.id, !schedule.paused) } } label: {
                Text(schedule.paused ? "Resume" : "Pause").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
        .controlSize(.large)
        .disabled(isBusy || model.link != .online)
    }

    @ViewBuilder private func runs(_ schedule: Schedule) -> some View {
        let runs = Array(schedule.runs.reversed())
        VStack(alignment: .leading, spacing: 8) {
            Text(runs.isEmpty ? "No runs yet" : runs.count == 1 ? "1 run" : "\(runs.count) runs")
                .font(.subheadline).foregroundStyle(.secondary)
            if !runs.isEmpty {
                VStack(spacing: 0) {
                    ForEach(runs) { run in
                        RunRow(run: run)
                        if run.id != runs.last?.id { Divider().padding(.leading, 42) }
                    }
                }
                .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12))
            }
        }
    }

    private func perform(_ action: @escaping () async -> Void) {
        isBusy = true
        Task {
            await action()
            isBusy = false
        }
    }
}

/// When, how it went, and what its task did. Opens its task, if it has one.
private struct RunRow: View {
    @Environment(RemoteModel.self) private var model
    let run: ScheduleRun

    var body: some View {
        let task = run.taskID.flatMap(model.task)
        if let task {
            NavigationLink(value: task.id) { content(task) }.buttonStyle(.plain)
        } else {
            content(nil)
        }
    }

    private func content(_ task: TaskItem?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Group {
                if let task {
                    StatusIcon(status: task.status, size: 18, pullRequestOpen: model.state.pullRequests[task.id]?.state == .open,
                               mergedByPullRequest: task.mergedPullRequest != nil, paused: task.isUsageLimited)
                } else {
                    Image(systemName: run.outcome == .missed ? "exclamationmark.circle" : "xmark.circle")
                        .foregroundStyle(run.outcome == .missed ? .orange : .red)
                }
            }
            .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(Schedule.shortDate(run.due ?? run.started ?? .now)).monospacedDigit()
                Text(run.outcomeText(task: task?.status)).font(.subheadline).foregroundStyle(.secondary)
                // A missed run's reason is already in its outcome.
                if let text = run.summary ?? task?.description ?? (run.outcome == .missed ? nil : run.reason), !text.isEmpty {
                    Text(text).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if task != nil {
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
        }
        .padding(12)
        .contentShape(.rect)
    }
}

/// Under the chat: the schedule it drafted, as the Mac's form has it, to save from here.
/// Changes go through the chat ("make it 10:00"), which drafts it again; the form on the Mac edits every field.
struct ScheduleDraftCard: View {
    @Environment(RemoteModel.self) private var model
    let draft: Schedule
    @State private var isBusy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("New Schedule", systemImage: draft.symbol).font(.subheadline).foregroundStyle(.secondary)
            Text(draft.title.isEmpty ? "Untitled" : draft.title).font(.headline)
            VStack(alignment: .leading, spacing: 6) {
                TimelineView(.everyMinute) { _ in Text(draft.statusLine) }
                Label("When done: \(draft.finish.title)", systemImage: draft.finish.symbol)
            }
            .font(.subheadline).foregroundStyle(.secondary)
            if !draft.prompt.isEmpty { Text(draft.prompt).lineLimit(6) }
            HStack {
                Button { perform { await model.saveScheduleDraft(draft.id) } } label: {
                    Text("Save Schedule").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Discard", role: .destructive) { perform { await model.discardScheduleDraft(draft.id) } }
                    .buttonStyle(.bordered)
            }
            .controlSize(.large)
            .disabled(isBusy || model.link != .online)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 16))
    }

    private func perform(_ action: @escaping () async -> Void) {
        isBusy = true
        Task {
            await action()
            isBusy = false
        }
    }
}

/// The schedule form, as the Mac's: new (from the task list or a task) or edited. Nothing is saved until Save.
struct ScheduleForm: View {
    @Environment(RemoteModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State var draft: Schedule
    let isNew: Bool
    @State private var branches: [String] = []
    @State private var isSaving = false

    private typealias Frequency = ScheduleTiming.Recurrence.Frequency
    private enum End: Hashable { case never, after, on }
    private enum MonthMode: Hashable { case days, ordinal }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Title", text: $draft.title)
                    TextField("Prompt", text: $draft.prompt, axis: .vertical).lineLimit(4...12)
                }
                runs
                timing
                Section {
                    Toggle("Wake Up Mac for Runs", isOn: Binding { draft.wakeMac } set: {
                        draft.wakeMac = $0
                        if $0 { draft.keepAwake = false }
                    })
                } footer: {
                    if draft.wakeMac { Text("Shift on your Mac asks for your administrator password to schedule the wakes.") }
                }
            }
            .navigationTitle(isNew ? "New Schedule" : "Edit Schedule")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isNew ? "Create" : "Save", systemImage: "checkmark") {
                        isSaving = true
                        Task {
                            if await model.saveSchedule(draft) { dismiss() }
                            isSaving = false
                        }
                    }
                    .disabled(draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSaving
                              || model.link(projectID: draft.projectID) != .online)
                }
            }
            .task(id: model.link(projectID: draft.projectID)) {
                if model.link(projectID: draft.projectID) == .online { branches = await model.branches(projectID: draft.projectID) }
            }
        }
    }

    // MARK: What each run works with

    private var runs: some View {
        let agents = model.agentModels(projectID: draft.projectID)
        let options = agents?[draft.agent] ?? []
        let modelID = draft.model ?? ""
        return Section("Each Run") {
            Picker("Branch", selection: $draft.baseBranch) {
                // The current value is always offered, so the picker is valid before branches load.
                ForEach(branches.contains(draft.baseBranch) ? branches : [draft.baseBranch] + branches, id: \.self) { Text($0) }
            }
            Picker("Agent", selection: Binding { draft.agent } set: { agent in
                draft.agent = agent
                draft.model = model.state.projects.first { $0.id == draft.projectID }?.models[agent]
            }) {
                ForEach(AgentKind.allCases) { kind in
                    let installed = agents == nil || agents?[kind] != nil
                    Text(installed ? kind.displayName : "\(kind.displayName) (not installed)").tag(kind).disabled(!installed)
                }
            }
            Picker("Model", selection: Binding { modelID } set: { draft.model = $0.isEmpty ? nil : $0 }) {
                Text("Default").tag("")
                ForEach(options) { Text($0.name).tag($0.id) }
                // A saved model the agent no longer lists stays selectable.
                if !modelID.isEmpty && !options.contains(where: { $0.id == modelID }) { Text(modelID).tag(modelID) }
            }
            Picker("Permissions", selection: $draft.permissions) {
                ForEach(AgentPermissions.allCases) { Label($0.displayName, systemImage: $0.symbol).tag($0) }
            }
            Picker("When Done", selection: $draft.finish) {
                ForEach(Schedule.FinishAction.allCases, id: \.self) { Label($0.title, systemImage: $0.symbol).tag($0) }
            }
        }
    }

    // MARK: Timing

    /// Repeat; nil is Never.
    private var frequency: Binding<Frequency?> {
        Binding { draft.timing.repeat?.frequency } set: { choice in
            draft.timing.repeat = choice.map { .init($0) }
            if choice != .hourly { draft.timing.between = nil }
            if choice == nil { draft.timing.endAfter = nil; draft.timing.endOn = nil }
        }
    }

    @ViewBuilder private var timing: some View {
        let rule = draft.timing.repeat
        Section {
            DatePicker("Starts", selection: $draft.timing.start)
            Picker("Repeat", selection: frequency) {
                Text("Never").tag(Frequency?.none)
                Text("Hourly").tag(Frequency?.some(.hourly))
                Text("Daily").tag(Frequency?.some(.daily))
                Text("Weekly").tag(Frequency?.some(.weekly))
                Text("Monthly").tag(Frequency?.some(.monthly))
            }
            if let rule {
                Stepper(every(rule), value: Binding { rule.interval } set: { draft.timing.repeat?.interval = $0 }, in: 1...99)
                    .monospacedDigit()
                if rule.frequency == .hourly {
                    Toggle("Only Between", isOn: Binding { draft.timing.between != nil } set: {
                        draft.timing.between = $0 ? .init(from: .init(9), to: .init(17)) : nil
                    })
                    if draft.timing.between != nil {
                        DatePicker("From", selection: time(\.from), displayedComponents: .hourAndMinute)
                        DatePicker("To", selection: time(\.to), displayedComponents: .hourAndMinute)
                    }
                }
                if rule.frequency == .weekly { weekdays(rule) }
                if rule.frequency == .monthly { monthly(rule) }
                endRows
            }
        } footer: {
            if rule?.frequency == .hourly {
                Text("Every run is a new task, and each one takes disk space until it's archived or merged.")
            } else if rule?.frequency == .monthly, rule?.ordinal == nil, (rule?.monthDays ?? []).contains(where: { $0 > 28 }) {
                Text("Months without that day are skipped.")
            }
        }
    }

    private func every(_ rule: ScheduleTiming.Recurrence) -> String {
        let n = rule.interval
        let unit = switch rule.frequency {
        case .hourly: n == 1 ? "hour" : "hours"
        case .daily: n == 1 ? "day" : "days"
        case .weekly: n == 1 ? "week" : "weeks"
        case .monthly: n == 1 ? "month" : "months"
        }
        return n == 1 ? "Every \(unit)" : "Every \(n) \(unit)"
    }

    private func time(_ keyPath: WritableKeyPath<ScheduleTiming.TimeWindow, ScheduleTiming.TimeOfDay>) -> Binding<Date> {
        Binding {
            let time = draft.timing.between?[keyPath: keyPath] ?? .init(9)
            return Calendar.current.date(bySettingHour: time.hour, minute: time.minute, second: 0, of: .now) ?? .now
        } set: { date in
            let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
            draft.timing.between?[keyPath: keyPath] = .init(parts.hour ?? 0, parts.minute ?? 0)
        }
    }

    private var startWeekday: Weekday { Weekday.allCases[Calendar.current.component(.weekday, from: draft.timing.start) - 1] }

    /// S M T W T F S, in the locale's order. At least one stays on.
    private func weekdays(_ rule: ScheduleTiming.Recurrence) -> some View {
        let calendar = Calendar.current
        let order = (0..<7).map { Weekday.allCases[(calendar.firstWeekday - 1 + $0) % 7] }
        let chosen = rule.weekdays.isEmpty ? [startWeekday] : rule.weekdays
        return HStack(spacing: 6) {
            ForEach(order, id: \.self) { day in
                dayButton(calendar.veryShortWeekdaySymbols[day.number - 1], isOn: chosen.contains(day),
                          label: calendar.weekdaySymbols[day.number - 1]) {
                    var days = Set(chosen)
                    if days.contains(day) { if days.count > 1 { days.remove(day) } } else { days.insert(day) }
                    draft.timing.repeat?.weekdays = Weekday.allCases.filter(days.contains)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private func monthly(_ rule: ScheduleTiming.Recurrence) -> some View {
        let calendar = Calendar.current
        Picker("On", selection: Binding { rule.ordinal == nil ? MonthMode.days : .ordinal } set: { mode in
            if mode == .days {
                draft.timing.repeat?.ordinal = nil
            } else {
                draft.timing.repeat?.monthDays = []
                draft.timing.repeat?.ordinal = .init(.first, startWeekday)
            }
        }) {
            Text("Each").tag(MonthMode.days)
            Text("On the").tag(MonthMode.ordinal)
        }
        .pickerStyle(.segmented)
        if let ordinal = rule.ordinal {
            Picker("Week", selection: Binding { ordinal.week } set: { draft.timing.repeat?.ordinal?.week = $0 }) {
                Text("First").tag(ScheduleTiming.MonthOrdinal.Week.first)
                Text("Second").tag(ScheduleTiming.MonthOrdinal.Week.second)
                Text("Third").tag(ScheduleTiming.MonthOrdinal.Week.third)
                Text("Fourth").tag(ScheduleTiming.MonthOrdinal.Week.fourth)
                Text("Last").tag(ScheduleTiming.MonthOrdinal.Week.last)
            }
            Picker("Day", selection: Binding { ordinal.day } set: { draft.timing.repeat?.ordinal?.day = $0 }) {
                ForEach(Weekday.allCases, id: \.self) { Text(calendar.weekdaySymbols[$0.number - 1]).tag(Weekday?.some($0)) }
                Text("Day").tag(Weekday?.none)
            }
        } else {
            let chosen = Set(rule.monthDays.isEmpty ? [calendar.component(.day, from: draft.timing.start)] : rule.monthDays)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 7), spacing: 6) {
                ForEach(1...31, id: \.self) { day in
                    dayButton("\(day)", isOn: chosen.contains(day), label: "Day \(day)") {
                        var days = chosen
                        if days.contains(day) { if days.count > 1 { days.remove(day) } } else { days.insert(day) }
                        draft.timing.repeat?.monthDays = days.sorted()
                    }
                }
            }
        }
    }

    private func dayButton(_ title: String, isOn: Bool, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).monospacedDigit()
                .frame(width: 34, height: 34)
                .background(isOn ? AnyShapeStyle(.tint) : AnyShapeStyle(.fill.tertiary), in: .circle)
                .foregroundStyle(isOn ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    @ViewBuilder private var endRows: some View {
        let end: End = draft.timing.endAfter != nil ? .after : draft.timing.endOn != nil ? .on : .never
        Picker("Ends", selection: Binding { end } set: { choice in
            draft.timing.endAfter = choice == .after ? 10 : nil
            draft.timing.endOn = choice == .on ? Calendar.current.date(byAdding: .month, value: 1, to: draft.timing.start) : nil
        }) {
            Text("Never").tag(End.never)
            Text("After").tag(End.after)
            Text("On Date").tag(End.on)
        }
        if let count = draft.timing.endAfter {
            Stepper(count == 1 ? "1 time" : "\(count) times", value: Binding { count } set: { draft.timing.endAfter = $0 }, in: 1...999)
                .monospacedDigit()
        }
        if let date = draft.timing.endOn {
            DatePicker("End Date", selection: Binding { date } set: { draft.timing.endOn = $0 }, displayedComponents: .date)
        }
    }
}
