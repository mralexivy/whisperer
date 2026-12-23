//
//  AskMeetingView.swift
//  WhispererIOS
//
//  S11 Ask Meeting: questions answered only from this meeting's transcript, each
//  answer with evidence chips that open the detail at the cited segment. When
//  the transcript doesn't support an answer, it says so. Takes no actions.
//

import SwiftUI

struct AskMeetingView: View {
    let recordingID: UUID

    private struct Exchange: Identifiable {
        let id = UUID()
        let question: String
        var answer: GroundedAnswer?
        var failed = false
    }

    static let suggestions = [String(localized: "What did we decide?"), String(localized: "What is unresolved?"), String(localized: "What are the action items?")]

    @Environment(AppServices.self) private var services
    @Environment(\.dismiss) private var dismiss
    @State private var exchanges: [Exchange] = []
    @State private var question = ""
    @State private var segmentsByKey: [SegmentKey: TranscriptSegment] = [:]
    @State private var isAsking = false
    @FocusState private var inputFocused: Bool

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: Space.md) {
                    Label("This meeting", systemImage: "scope")
                        .font(TypeRole.metadata.weight(.semibold))
                        .foregroundStyle(Palette.textSecondary)
                        .accessibilityLabel("Scope: this meeting only")
                    if exchanges.isEmpty { suggestionList }
                    ForEach(exchanges) { exchange in
                        exchangeView(exchange).id(exchange.id)
                    }
                }
                .padding(Space.md)
                .frame(maxWidth: 680, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: exchanges.count) {
                if let last = exchanges.last { withAnimation(Motion.standard) { proxy.scrollTo(last.id, anchor: .bottom) } }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { inputBar }
        .canvasBackground()
        .navigationTitle("Ask meeting")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: services.libraryVersion) { await loadSegments() }
    }

    private var suggestionList: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Text("Answers come only from this transcript, with the moments they're based on.")
                .font(TypeRole.body)
                .foregroundStyle(Palette.textSecondary)
            ForEach(Self.suggestions, id: \.self) { suggestion in
                Button { ask(suggestion) } label: {
                    Label(suggestion, systemImage: "sparkle.magnifyingglass")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(SecondaryButtonStyle())
                .disabled(isAsking)
            }
        }
    }

    private func exchangeView(_ exchange: Exchange) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text(exchange.question)
                .font(TypeRole.bodyEmphasis)
                .padding(Space.sm)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .background(Palette.accent.opacity(0.1), in: RoundedRectangle(cornerRadius: Radius.small, style: .continuous))
            Group {
                if let answer = exchange.answer {
                    VStack(alignment: .leading, spacing: Space.xs) {
                        if answer.isSupported {
                            Text(answer.text).font(TypeRole.body).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .naturalTextDirection(answer.text)
                            FlowChips(keys: answer.sourceIDs, segmentsByKey: segmentsByKey) { key in
                                services.router.showRecording(recordingID, at: key, popIfBelow: { dismiss() })
                            }
                        } else {
                            Label("The transcript doesn't say.", systemImage: "questionmark.bubble")
                                .font(TypeRole.bodyEmphasis)
                            if !answer.text.isEmpty {
                                Text(answer.text).font(TypeRole.body).foregroundStyle(Palette.textSecondary)
                            }
                        }
                    }
                } else if exchange.failed {
                    Label("Couldn't answer on this device right now. Try again.", systemImage: "exclamationmark.triangle")
                        .font(TypeRole.body)
                        .foregroundStyle(Palette.warning)
                } else {
                    ProgressView().frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(Space.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: Radius.small, style: .continuous))
        }
        .accessibilityElement(children: .contain)
    }

    private var inputBar: some View {
        HStack(spacing: Space.sm) {
            TextField("Ask about this meeting", text: $question, axis: .vertical)
                .lineLimit(1...4)
                .focused($inputFocused)
                .submitLabel(.send)
                .onSubmit { ask(question) }
                .padding(.horizontal, Space.sm)
                .frame(minHeight: minTouchTarget)
                .background(Palette.surface, in: RoundedRectangle(cornerRadius: Radius.small, style: .continuous))
            Button { ask(question) } label: {
                Image(systemName: "arrow.up.circle.fill").font(.title)
            }
            .frame(minWidth: minTouchTarget, minHeight: minTouchTarget)
            .disabled(question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isAsking)
            .accessibilityLabel("Ask")
        }
        .padding(.horizontal, Space.md)
        .padding(.vertical, Space.xs)
        .background(.bar)
    }

    private func ask(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isAsking else { return }
        question = ""
        let exchange = Exchange(question: trimmed)
        exchanges.append(exchange)
        isAsking = true
        Task {
            defer { isAsking = false }
            do {
                let answer = try await services.intelligence.ask(trimmed, recordingID: recordingID)
                // Never show evidence the transcript doesn't contain.
                let valid = answer.sourceIDs.filter { segmentsByKey[$0] != nil }
                let grounded = GroundedAnswer(text: answer.text, sourceIDs: valid,
                                              isSupported: answer.isSupported && (!valid.isEmpty || answer.sourceIDs.isEmpty))
                update(exchange.id) { $0.answer = grounded }
            } catch {
                update(exchange.id) { $0.failed = true }
                Logger.warning("Ask failed: \(type(of: error))", subsystem: .ui)
            }
        }
    }

    private func update(_ id: UUID, _ body: (inout Exchange) -> Void) {
        guard let index = exchanges.firstIndex(where: { $0.id == id }) else { return }
        body(&exchanges[index])
    }

    private func loadSegments() async {
        guard let rec = try? await services.library.recording(recordingID), let rev = rec.currentRevisionID,
              let segments = try? await services.library.segments(revisionID: rev) else { return }
        segmentsByKey = Dictionary(segments.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
    }
}

/// Wrapping row of evidence chips, one per cited segment.
private struct FlowChips: View {
    let keys: [SegmentKey]
    let segmentsByKey: [SegmentKey: TranscriptSegment]
    let onTap: (SegmentKey) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Space.xs) { chips }
            VStack(alignment: .leading, spacing: Space.xs) { chips }
        }
    }

    @ViewBuilder private var chips: some View {
        ForEach(keys, id: \.self) { key in
            EvidenceChips(sourceIDs: [key], segmentsByKey: segmentsByKey, onTap: onTap)
        }
    }
}

#Preview {
    NavigationStack { AskMeetingView(recordingID: SampleContent.recordingID) }
        .environment(AppServices.preview())
}
