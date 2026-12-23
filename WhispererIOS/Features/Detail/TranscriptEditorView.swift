//
//  TranscriptEditorView.swift
//  WhispererIOS
//
//  S10 Transcript Editor: inline edits (original kept), merge / split, undo /
//  redo, find & replace with a preview count, speaker rename for all segments,
//  and copy (selection or all, with or without timestamps).
//

import SwiftUI
import UIKit

struct TranscriptEditorView: View {
    let recordingID: UUID

    @Environment(AppServices.self) private var services
    @State private var model = TranscriptEditorModel()
    @State private var editMode: EditMode = .inactive
    @State private var selection = Set<UUID>()
    @State private var showsFind = false
    @State private var findText = ""
    @State private var replaceText = ""
    @State private var isConfirmingReplace = false
    @State private var renamingSpeaker: String?
    @State private var speakerDraft = ""
    @State private var originalOf: TranscriptSegment?

    private var isSelecting: Bool { editMode == .active }

    var body: some View {
        Group {
            if !model.isLoaded {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.segments.isEmpty {
                ContentUnavailableView("Nothing to edit", systemImage: "text.alignleft",
                                       description: Text("This recording has no transcript yet."))
            } else {
                list
            }
        }
        .readableContentWidth()
        .canvasBackground()
        .navigationTitle("Edit transcript")
        .navigationBarTitleDisplayMode(.inline)
        .environment(\.editMode, $editMode)
        .toolbar { toolbar }
        .task { if !model.isLoaded { await model.load(recordingID, library: services.library) } }
        .confirmationDialog(replaceConfirmTitle, isPresented: $isConfirmingReplace, titleVisibility: .visible) {
            Button("Replace all") { model.replaceAll(findText, with: replaceText) }
        } message: {
            Text("You can undo this.")
        }
        .alert("Rename speaker", isPresented: Binding(get: { renamingSpeaker != nil }, set: { if !$0 { renamingSpeaker = nil } })) {
            TextField("Name", text: $speakerDraft)
            Button("Cancel", role: .cancel) {}
            Button("Rename") { if let id = renamingSpeaker { model.renameSpeaker(id, to: speakerDraft) } }
        } message: {
            Text("Applies to every part this speaker said.")
        }
        .sheet(item: $originalOf) { segment in originalSheet(segment) }
        .alert("Couldn't save", isPresented: Binding(get: { model.lastError != nil }, set: { if !$0 { model.lastError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(model.lastError ?? "") }
    }

    // MARK: List

    private var list: some View {
        List(selection: $selection) {
            if showsFind { findSection }
            Section {
                ForEach(Array(model.segments.enumerated()), id: \.element.id) { index, segment in
                    EditorRow(segment: segment, speaker: model.speakerName(segment.speakerID),
                              isSelecting: isSelecting, isLast: index == model.segments.count - 1,
                              onCommit: { model.commitText(segment.id, text: $0) },
                              onMerge: { model.merge(withNext: segment.id) },
                              onSplit: { model.split(segment.id, at: $0) },
                              onShowOriginal: { originalOf = segment },
                              onRenameSpeaker: {
                                  guard let id = segment.speakerID else { return }
                                  speakerDraft = model.speakerName(id) ?? ""
                                  renamingSpeaker = id
                              })
                    .tag(segment.id)
                    .listRowBackground(Palette.surface)
                }
            } footer: {
                Text("The original transcript is always kept. Edits are saved as you go.")
            }
        }
        .scrollContentBackground(.hidden)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if isSelecting { selectionBar }
        }
    }

    private var findSection: some View {
        Section("Find and replace") {
            TextField("Find", text: $findText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("Replace with", text: $replaceText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            let count = TranscriptEditorModel.matchCount(model.segments, find: findText)
            HStack {
                Text(findText.isEmpty ? "Type a word to find" : "\(count.matches) matches in \(count.segments) segments")
                    .font(TypeRole.metadata)
                    .foregroundStyle(Palette.textSecondary)
                Spacer()
                Button("Replace all…") { isConfirmingReplace = true }
                    .disabled(count.matches == 0)
            }
        }
    }

    private var replaceConfirmTitle: String {
        let count = TranscriptEditorModel.matchCount(model.segments, find: findText)
        return String(localized: "Replace \(count.matches) matches of “\(findText)” with “\(replaceText)”?")
    }

    private var selectionBar: some View {
        HStack(spacing: Space.sm) {
            Button("Copy") { copy(selection, timestamps: false) }
                .buttonStyle(SecondaryButtonStyle())
            Button("Copy with times") { copy(selection, timestamps: true) }
                .buttonStyle(SecondaryButtonStyle())
        }
        .disabled(selection.isEmpty)
        .padding(.horizontal, Space.md)
        .padding(.vertical, Space.xs)
        .background(.bar)
    }

    // MARK: Toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            Button { model.undo() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
                .disabled(!model.canUndo)
                .keyboardShortcut("z", modifiers: .command)
            Button { model.redo() } label: { Label("Redo", systemImage: "arrow.uturn.forward") }
                .disabled(!model.canRedo)
                .keyboardShortcut("z", modifiers: [.command, .shift])
            Menu {
                Button { withAnimation { showsFind.toggle() } } label: {
                    Label(showsFind ? "Hide find and replace" : "Find and replace", systemImage: "magnifyingglass")
                }
                if !model.speakerOrder.isEmpty {
                    Menu {
                        ForEach(model.speakerOrder, id: \.self) { id in
                            Button(model.speakerName(id) ?? id) {
                                speakerDraft = model.speakerName(id) ?? ""
                                renamingSpeaker = id
                            }
                        }
                    } label: { Label("Rename speaker", systemImage: "person.text.rectangle") }
                }
                Divider()
                Button { copy(nil, timestamps: false) } label: { Label("Copy all", systemImage: "doc.on.doc") }
                Button { copy(nil, timestamps: true) } label: { Label("Copy all with timestamps", systemImage: "clock") }
                Button {
                    selection = []
                    editMode = isSelecting ? .inactive : .active
                } label: {
                    Label(isSelecting ? "Done selecting" : "Select to copy…", systemImage: "checkmark.circle")
                }
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
        }
    }

    private func copy(_ ids: Set<UUID>?, timestamps: Bool) {
        UIPasteboard.general.string = model.copyText(ids, timestamps: timestamps)
        Haptics.copied()
        if ids != nil { editMode = .inactive; selection = [] }
    }

    private func originalSheet(_ segment: TranscriptSegment) -> some View {
        NavigationStack {
            List {
                Section("Original (from speech recognition)") {
                    Text(segment.rawText.isEmpty ? String(localized: "No original text — this part was split from the line before.") : segment.rawText)
                        .textSelection(.enabled)
                }
                if let edited = segment.editedText {
                    Section("Your edit") { Text(edited).textSelection(.enabled) }
                    Section {
                        Button("Revert to original", role: .destructive) {
                            model.revertToOriginal(segment.id)
                            originalOf = nil
                        }
                        .disabled(segment.rawText.isEmpty)
                    }
                }
            }
            .navigationTitle(Formatters.duration(segment.start))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { originalOf = nil } } }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - Row

private struct EditorRow: View {
    let segment: TranscriptSegment
    let speaker: String?
    let isSelecting: Bool
    let isLast: Bool
    let onCommit: (String) -> Void
    let onMerge: () -> Void
    let onSplit: (Int) -> Void
    let onShowOriginal: () -> Void
    let onRenameSpeaker: () -> Void

    @State private var draft = ""
    @State private var textSelection: TextSelection?
    @State private var cursorOffset: Int?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            HStack(spacing: Space.xs) {
                Text(Formatters.duration(segment.start))
                    .font(TypeRole.metadata.monospacedDigit())
                    .foregroundStyle(Palette.textSecondary)
                if let speaker {
                    Text(speaker).font(TypeRole.metadata.weight(.semibold)).foregroundStyle(Palette.textSecondary)
                }
                if segment.editedText != nil {
                    Image(systemName: "pencil").font(.caption2).foregroundStyle(Palette.textSecondary)
                        .accessibilityLabel("Edited")
                }
                Spacer()
                if !isSelecting { rowMenu }
            }
            if isSelecting {
                Text(segment.text).font(TypeRole.body)
            } else {
                TextField("Text", text: $draft, selection: $textSelection, axis: .vertical)
                    .font(TypeRole.body)
                    .focused($focused)
                    .onChange(of: focused) { _, isFocused in if !isFocused { onCommit(draft) } }
                    .onChange(of: textSelection) { _, newValue in
                        if case .selection(let range)? = newValue?.indices, range.lowerBound <= draft.endIndex {
                            cursorOffset = draft.distance(from: draft.startIndex, to: range.lowerBound)
                        }
                    }
            }
        }
        .onAppear { draft = segment.text }
        .onChange(of: segment.text) { _, text in if !focused { draft = text } }
    }

    private var rowMenu: some View {
        Menu {
            Button {
                if focused { onCommit(draft) }
                if let offset = cursorOffset { onSplit(offset) }
            } label: { Label("Split at cursor", systemImage: "scissors") }
            .disabled(cursorOffset.map { $0 <= 0 || $0 >= draft.count } ?? true)
            Button {
                if focused { onCommit(draft) }
                onMerge()
            } label: { Label("Merge with next", systemImage: "arrow.down.to.line") }
            .disabled(isLast)
            Button(action: onShowOriginal) { Label("Show original", systemImage: "text.badge.checkmark") }
            if segment.speakerID != nil {
                Button(action: onRenameSpeaker) { Label("Rename speaker", systemImage: "person.text.rectangle") }
            }
        } label: {
            Image(systemName: "ellipsis")
                .frame(minWidth: minTouchTarget, minHeight: 32)
        }
        .accessibilityLabel("Segment actions")
    }
}

#Preview {
    NavigationStack { TranscriptEditorView(recordingID: SampleContent.recordingID) }
        .environment(AppServices.preview())
}
