//
//  DetailActionsTab.swift
//  WhispererIOS
//
//  Checkable action items; edit task / owner / due ("Not specified" stays when
//  unknown — never invented). "Add to Reminders" shows exactly which items will be
//  added, and only then asks for Reminders access.
//

import EventKit
import SwiftUI

struct DetailActionsTab: View {
    let model: MeetingDetailModel
    let onEvidence: (SegmentKey) -> Void

    @Environment(AppServices.self) private var services
    @State private var editing: ActionItem?
    @State private var isConfirmingReminders = false
    @State private var reminderResult: String?

    private var actions: [ActionItem] { model.artifact?.artifact.actions ?? [] }
    private var openActions: [ActionItem] { actions.filter { !$0.isDone } }

    var body: some View {
        Group {
            if actions.isEmpty {
                ContentUnavailableView("No action items", systemImage: "checklist",
                                       description: Text(model.artifact == nil
                                                         ? "Action items appear here once notes are written."
                                                         : "No one committed to a task in this meeting."))
            } else {
                List {
                    Section {
                        ForEach(actions) { item in row(item) }
                    } footer: {
                        Text("Owners and due dates are only filled in when someone said them.")
                    }
                    Section {
                        Button {
                            isConfirmingReminders = true
                        } label: {
                            Label("Add to Reminders…", systemImage: "list.bullet.rectangle")
                        }
                        .disabled(openActions.isEmpty)
                    }
                }
                .scrollContentBackground(.hidden)
            }
        }
        .sheet(item: $editing) { item in
            ActionEditSheet(item: item) { updated in
                Task { await model.updateAction(updated, library: services.library) }
            }
        }
        .sheet(isPresented: $isConfirmingReminders) {
            RemindersConfirmSheet(items: openActions) { result in reminderResult = result }
        }
        .alert("Reminders", isPresented: Binding(get: { reminderResult != nil }, set: { if !$0 { reminderResult = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(reminderResult ?? "")
        }
    }

    private func row(_ item: ActionItem) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.sm) {
            Button {
                var toggled = item
                toggled.isDone.toggle()
                Task { await model.updateAction(toggled, library: services.library) }
            } label: {
                Image(systemName: item.isDone ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(item.isDone ? Palette.accent : Palette.textSecondary)
                    .frame(minWidth: minTouchTarget, minHeight: minTouchTarget)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(item.isDone ? "Mark not done" : "Mark done")

            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(item.task)
                    .font(TypeRole.body)
                    .strikethrough(item.isDone)
                    .foregroundStyle(item.isDone ? Palette.textSecondary : Palette.textPrimary)
                Text("Owner: \(item.owner ?? String(localized: "Not specified")) · Due: \(item.dueDate ?? String(localized: "Not specified"))")
                    .font(TypeRole.metadata)
                    .foregroundStyle(Palette.textSecondary)
                HStack {
                    EvidenceChips(sourceIDs: item.sourceIDs, segmentsByKey: model.segmentsByKey, onTap: onEvidence)
                    if item.isUserEdited {
                        Label("Edited", systemImage: "pencil").font(.caption2).foregroundStyle(Palette.textSecondary)
                    }
                }
            }
            Spacer(minLength: 0)
            Button { editing = item } label: {
                Image(systemName: "square.and.pencil").frame(minWidth: minTouchTarget, minHeight: minTouchTarget)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Palette.accent)
            .accessibilityLabel("Edit action item")
        }
        .listRowBackground(Palette.surface)
    }
}

// MARK: - Edit

private struct ActionEditSheet: View {
    @State var item: ActionItem
    let onSave: (ActionItem) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var owner = ""
    @State private var due = ""

    init(item: ActionItem, onSave: @escaping (ActionItem) -> Void) {
        _item = State(initialValue: item)
        _owner = State(initialValue: item.owner ?? "")
        _due = State(initialValue: item.dueDate ?? "")
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Task") {
                    TextField("Task", text: $item.task, axis: .vertical)
                }
                Section {
                    TextField("Not specified", text: $owner)
                } header: { Text("Owner") }
                Section {
                    TextField("Not specified", text: $due)
                } header: { Text("Due") } footer: {
                    Text("Leave empty when it wasn't said. A date like 2026-12-01 becomes the reminder's due date.")
                }
            }
            .navigationTitle("Edit action")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        var saved = item
                        saved.task = item.task.trimmingCharacters(in: .whitespacesAndNewlines)
                        let o = owner.trimmingCharacters(in: .whitespacesAndNewlines)
                        let d = due.trimmingCharacters(in: .whitespacesAndNewlines)
                        saved.owner = o.isEmpty ? nil : o
                        saved.dueDate = d.isEmpty ? nil : d
                        onSave(saved)
                        dismiss()
                    }
                    .disabled(item.task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

// MARK: - Reminders

private struct RemindersConfirmSheet: View {
    let items: [ActionItem]
    let onFinish: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var isAdding = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(items) { item in
                        VStack(alignment: .leading, spacing: Space.xxs) {
                            Text(item.task).font(TypeRole.body)
                            if item.owner != nil || item.dueDate != nil {
                                Text([item.owner, item.dueDate.map { String(localized: "due \($0)") }].compactMap { $0 }.joined(separator: " · "))
                                    .font(TypeRole.metadata)
                                    .foregroundStyle(Palette.textSecondary)
                            }
                        }
                    }
                } header: {
                    Text("\(items.count) items will be added")
                } footer: {
                    Text("Whisperer will ask for access to Reminders, then add only these items to your default list. Nothing else is read or changed.")
                }
            }
            .navigationTitle("Add to Reminders")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if isAdding { ProgressView() } else {
                        Button("Add \(items.count)") { Task { await add() } }
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func add() async {
        isAdding = true
        defer { isAdding = false }
        let store = EKEventStore()
        do {
            guard try await store.requestFullAccessToReminders() else {
                dismiss()
                onFinish(String(localized: "Whisperer doesn't have access to Reminders. You can allow it in Settings › Privacy & Security › Reminders."))
                return
            }
            guard let calendar = store.defaultCalendarForNewReminders() else {
                dismiss()
                onFinish(String(localized: "There's no default Reminders list on this device."))
                return
            }
            for item in items {
                let reminder = EKReminder(eventStore: store)
                reminder.title = item.task
                reminder.calendar = calendar
                var notes: [String] = []
                if let owner = item.owner { notes.append(String(localized: "Owner: \(owner)")) }
                if let due = item.dueDate {
                    if let date = Self.isoDate(due) {
                        reminder.dueDateComponents = Calendar.current.dateComponents([.year, .month, .day], from: date)
                    } else {
                        notes.append(String(localized: "Due: \(due)"))
                    }
                }
                notes.append(String(localized: "From a Whisperer meeting"))
                reminder.notes = notes.joined(separator: "\n")
                try store.save(reminder, commit: false)
            }
            try store.commit()
            Logger.info("Added \(items.count) reminders", subsystem: .ui)
            dismiss()
            onFinish(String(localized: "Added \(items.count) reminders."))
        } catch {
            Logger.warning("Reminders add failed: \(type(of: error))", subsystem: .ui)
            dismiss()
            onFinish(String(localized: "The reminders couldn't be added. Please try again."))
        }
    }

    private static func isoDate(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate]
        return formatter.date(from: text)
    }
}

#Preview {
    NavigationStack { MeetingDetailView(recordingID: SampleContent.recordingID) }
        .environment(AppServices.preview())
}
