//
//  MeetingAssistantPanel.swift
//  Whisperer
//
//  Right panel bottom: Ask AI / Live Notes / Speakers sub-panes.
//

import SwiftUI
import AppKit

// MARK: - Notification name

extension Notification.Name {
    static let meetingScrollToTimestamp = Notification.Name("meetingScrollToTimestamp")
}

// MARK: - Pane tabs

enum AssistantPaneTab: String, CaseIterable, Identifiable {
    case askAI     = "Ask AI"
    case liveNotes = "Live Notes"
    case speakers  = "Speakers"
    var id: String { rawValue }
}

// MARK: - Root panel

struct MeetingAssistantPanel: View {
    let meeting: MeetingRecord?
    @ObservedObject var session: MeetingSession
    /// Fires with (speakerIndex, newName) when the user renames a speaker from the Speakers pane.
    var onSpeakerRenamed: ((Int, String) -> Void)?
    @State private var selectedPane: AssistantPaneTab = .askAI

    var body: some View {
        VStack(spacing: 0) {
            paneTabBar
            Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1)

            Group {
                switch selectedPane {
                case .askAI:     AskAIPane(meeting: meeting)
                case .liveNotes: LiveNotesPane(session: session, meeting: meeting)
                case .speakers:  SpeakersPane(meeting: meeting,
                                              session: session,
                                              onSpeakerRenamed: onSpeakerRenamed)
                }
            }
        }
        .background(Color(hex: "0A0A18"))
    }

    private var paneTabBar: some View {
        HStack(spacing: 0) {
            ForEach(AssistantPaneTab.allCases) { pane in
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { selectedPane = pane }
                } label: {
                    Text(pane == .askAI ? "✦ \(pane.rawValue)" : pane.rawValue)
                        .font(.system(size: 12, weight: selectedPane == pane ? .semibold : .medium))
                        .foregroundColor(selectedPane == pane ? Color(hex: "5B6CF7") : .white.opacity(0.4))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 9)
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(.horizontal, 8)
    }
}

// MARK: - Ask AI pane

struct AskAIPane: View {
    let meeting: MeetingRecord?
    /// What the recording is called in the pane ("meeting", "recording", "dictation"). Meetings keep their wording.
    var noun: String = "meeting"
    /// A tap on a cited passage. Nil keeps the old behaviour (a notification the meeting view used to listen for).
    var onCitation: ((RAGChunk) -> Void)? = nil
    /// Suggested questions when the recording has no topics yet; nil = the meeting defaults.
    var starters: [String]? = nil
    /// The two-line heading and the sentence under it on the empty pane.
    var headline: [String] = ["Good conversations.", "Clear next steps."]
    var subtitle: String = "Find the decisions, connect the ideas, and turn this conversation into action."
    /// The recording's title, shown in the scope chip.
    var scopeTitle: String? = nil

    @State private var messages:      [MeetingChatMessage] = []
    @State private var question:      String = ""
    @State private var isThinking:    Bool   = false
    @State private var thinkingPhase: String = "Searching transcript…"
    @State private var expandedSourceID: UUID? = nil
    @State private var showClearConfirm: Bool = false
    /// The answer as a connected provider streams it; empty for the local model.
    @State private var streamingText: String = ""
    @ObservedObject private var connectedAI = ConnectedAIStore.shared

    var body: some View {
        VStack(spacing: 0) {
            statusBar
            if messages.isEmpty {
                ScrollView(.vertical, showsIndicators: false) { emptyState }
            } else {
                chatList
            }

            inputBar
        }
        .onAppear { onAppear() }
        .onChange(of: meeting?.id) { onAppear() }
        .alert("Clear conversation?", isPresented: $showClearConfirm) {
            Button("Clear", role: .destructive) { clearConversation() }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This will remove all messages for this meeting.")
        }
    }

    // MARK: - Status bar

    /// What the conversation is about, and the way to clear it.
    private var statusBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Circle().fill(Color(hex: "5B6CF7")).frame(width: 5, height: 5)
                Text("This \(noun == "meeting" ? "meeting" : "recording")")
                    .foregroundColor(.white.opacity(0.4))
                if let scopeTitle, !scopeTitle.isEmpty {
                    Text("/").foregroundColor(.white.opacity(0.2))
                    Text(scopeTitle).foregroundColor(.white.opacity(0.7)).lineLimit(1)
                }
            }
            .font(.system(size: 11.5, weight: .medium))
            Spacer()
            if !messages.isEmpty {
                Button { showClearConfirm = true } label: {
                    Image(systemName: "trash").font(.system(size: 11)).foregroundColor(.white.opacity(0.35))
                }
                .buttonStyle(.plain)
                .help("Clear conversation")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
    }

    /// Who answers: the connected AI the user chose, or this Mac. Click opens the LLM page.
    private var answererChip: some View {
        Button {
            NotificationCenter.default.post(name: .switchToLLMTab, object: nil)
        } label: {
            ProviderBadge(provider: connectedAI.activeProviderID, compact: true)
        }
        .buttonStyle(.plain)
        .help("Choose which AI answers on the LLM page")
    }

    // MARK: - Empty state

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 18) {
            Spacer(minLength: 12)
            Image(systemName: "sparkles")
                .font(.system(size: 18, weight: .medium)).foregroundColor(Color(hex: "8B9AFF"))
                .frame(width: 52, height: 52)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(hex: "5B6CF7").opacity(0.18)))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color(hex: "5B6CF7").opacity(0.3), lineWidth: 1))

            VStack(alignment: .leading, spacing: 10) {
                Text(headline.joined(separator: "\n"))
                    .font(.system(size: 26, weight: .semibold)).foregroundColor(.white)
                    .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                Text(subtitle)
                    .font(.system(size: 13.5)).foregroundColor(.white.opacity(0.5))
                    .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 8) {
                ForEach(Array(starterQuestions.enumerated()), id: \.offset) { index, q in
                    Button {
                        question = q
                        sendMessage()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: ["lightbulb", "list.bullet", "pencil"][index % 3])
                                .font(.system(size: 13)).foregroundColor(.white.opacity(0.55)).frame(width: 18)
                            Text(q)
                                .font(.system(size: 13, weight: .medium)).foregroundColor(.white.opacity(0.85))
                                .multilineTextAlignment(.leading)
                                .environment(\.layoutDirection, Self.detectRTL(q) ? .rightToLeft : .leftToRight)
                            Spacer(minLength: 4)
                            Image(systemName: "arrow.up.right").font(.system(size: 10, weight: .medium)).foregroundColor(.white.opacity(0.35))
                        }
                        .padding(.horizontal, 14).padding(.vertical, 13)
                        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(WhispererColors.cardBackground(.dark)))
                        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).stroke(Color.white.opacity(0.09), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .uiTestFrame("recordings.ask.starter.\(index)")
                }
            }

            Label("Answers connect back to your transcript.", systemImage: "link")
                .font(.system(size: 11)).foregroundColor(.white.opacity(0.3))
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .padding(.horizontal, 20)
        .padding(.top, 6)
        .padding(.bottom, 12)
    }

    private var starterQuestions: [String] {
        if let starters { return starters }
        // Topic-derived suggestions from the AI summary, when a meeting has one
        if let topics = meeting?.aiSummary?.keyTopics, !topics.isEmpty {
            return Array(topics.prefix(3).map { Self.tellMeAbout($0.text) })
        }
        return ["What did we decide?", "What needs my attention?", "Draft a follow-up"]
    }

    // MARK: - Chat list

    private var chatList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(messages) { msg in
                        if msg.role == "user" {
                            userBubble(msg)
                        } else {
                            assistantBubble(msg)
                        }
                    }

                    if isThinking {
                        thinkingBubble
                    }
                }
                .padding(14)
                .id("chatBottom")
            }
            .onChange(of: messages.count) {
                withAnimation { proxy.scrollTo("chatBottom", anchor: .bottom) }
            }
            .onChange(of: isThinking) { _, thinking in
                if thinking { withAnimation { proxy.scrollTo("chatBottom", anchor: .bottom) } }
            }
        }
    }

    /// Detects RTL script (Hebrew, Arabic) from the first 50 characters of text.
    /// Per CLAUDE.md, SwiftUI Text cannot set paragraph base writing direction reliably —
    /// RTL text requires NSTextField via NSViewRepresentable.
    /// "Tell me about …" in the topic's own script. An English prefix on a Hebrew topic made a
    /// mixed-direction chip ("Tell me about ‎…תיאום") and asked the model in English (2026-11-09).
    static func tellMeAbout(_ topic: String) -> String {
        var hebrew = 0, cyrillic = 0, arabic = 0, latin = 0
        for scalar in topic.unicodeScalars {
            switch scalar.value {
            case 0x0590...0x05FF: hebrew += 1
            case 0x0600...0x06FF: arabic += 1
            case 0x0400...0x04FF: cyrillic += 1
            case 0x41...0x5A, 0x61...0x7A: latin += 1
            default: break
            }
        }
        let top = max(hebrew, arabic, cyrillic)
        guard top > latin / 2, top > 0 else { return "Tell me about \(topic)" }
        if top == hebrew { return "ספר לי על \(topic)" }
        if top == arabic { return "أخبرني عن \(topic)" }
        return "Расскажи о \(topic)"
    }

    private static func detectRTL(_ text: String) -> Bool {
        for scalar in text.prefix(50).unicodeScalars {
            let v = scalar.value
            if (v >= 0x0590 && v <= 0x05FF) || (v >= 0x0600 && v <= 0x06FF) { return true }
        }
        return false
    }

    @ViewBuilder
    private func userBubble(_ msg: MeetingChatMessage) -> some View {
        let isRTL = Self.detectRTL(msg.text)
        HStack {
            if !isRTL { Spacer() }
            ChatBubbleTextView(
                text: msg.text, isRTL: isRTL,
                fontSize: 13, textColor: .white
            )
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(hex: "5B6CF7").opacity(0.25))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            if isRTL { Spacer() }
        }
    }

    @ViewBuilder
    private func assistantBubble(_ msg: MeetingChatMessage) -> some View {
        // Answers saved before citations were stripped still carry them.
        let text = MeetingAIService.stripCitations(msg.text)
        let isRTL = Self.detectRTL(text)
        VStack(alignment: isRTL ? .trailing : .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                if isRTL { Spacer() }
                if !isRTL {
                    Text("✦")
                        .font(.system(size: 12))
                        .foregroundColor(Color(hex: "5B6CF7"))
                        .padding(.top, 1)
                        .fixedSize()
                }
                ChatBubbleTextView(
                    text: text, isRTL: isRTL,
                    fontSize: 13, textColor: NSColor.white.withAlphaComponent(0.85)
                )
                .layoutPriority(1)
                if isRTL {
                    Text("✦")
                        .font(.system(size: 12))
                        .foregroundColor(Color(hex: "5B6CF7"))
                        .padding(.top, 1)
                        .fixedSize()
                }
                if !isRTL { Spacer() }
            }

            // One quiet row under the answer: where it came from on the left, Copy in the
            // right corner — the layout of the chat apps people already know.
            HStack(spacing: 10) {
                if let sources = msg.sources, !sources.isEmpty {
                    sourcesToggle(messageID: msg.id, count: sources.count)
                }
                if let by = msg.answeredBy {
                    HStack(spacing: 4) {
                        ProviderMark(provider: AIProviderID.allCases.first { $0.displayName == by }, size: 11)
                        Text(AIProviderID.allCases.first { $0.displayName == by }?.badgeName ?? by)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(.white.opacity(0.4))
                    }
                }
                Spacer(minLength: 8)
                CopyAnswerButton(text: text)
            }
            .padding(.leading, 20)

            if let sources = msg.sources, !sources.isEmpty, expandedSourceID == msg.id {
                VStack(spacing: 5) {
                    ForEach(sources.indices, id: \.self) { i in
                        sourceChip(sources[i])
                    }
                }
                .padding(.leading, 20)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private func sourcesToggle(messageID: UUID, count: Int) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.15)) {
                expandedSourceID = (expandedSourceID == messageID) ? nil : messageID
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "text.quote")
                    .font(.system(size: 9.5, weight: .semibold))
                Text("\(count) source\(count == 1 ? "" : "s")")
                    .font(.system(size: 10.5, weight: .medium))
                Image(systemName: expandedSourceID == messageID ? "chevron.up" : "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
            .foregroundColor(Color(hex: "8B93F8"))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(Color(hex: "5B6CF7").opacity(0.12)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("Show the moments this answer is based on")
    }

    @ViewBuilder
    private func sourceChip(_ chunk: RAGChunk) -> some View {
        Button {
            if let onCitation {
                onCitation(chunk)
            } else {
                NotificationCenter.default.post(
                    name: .meetingScrollToTimestamp,
                    object: chunk.startTimestamp
                )
            }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(chunk.formattedStart)
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundColor(.orange)
                    Text("·")
                        .font(.system(size: 10))
                        .foregroundColor(.white.opacity(0.25))
                    Text(chunk.speakersLabel)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.white.opacity(0.5))
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 9))
                        .foregroundColor(Color(hex: "5B6CF7").opacity(0.5))
                }
                Text(chunk.text)
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.6))
                    .lineLimit(2)
                    .lineSpacing(2)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color(hex: "14142B"))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color(hex: "5B6CF7").opacity(0.2), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .help("Jump to \(chunk.formattedStart) in transcript")
    }

    @ViewBuilder
    private var thinkingBubble: some View {
        if !streamingText.isEmpty {
            let isRTL = Self.detectRTL(streamingText)
            HStack(alignment: .top, spacing: 8) {
                Text("✦")
                    .font(.system(size: 12))
                    .foregroundColor(Color(hex: "5B6CF7").opacity(0.7))
                ChatBubbleTextView(text: streamingText, isRTL: isRTL,
                                   fontSize: 13, textColor: NSColor.white.withAlphaComponent(0.75))
            }
        } else {
            thinkingDots
        }
    }

    private var thinkingDots: some View {
        HStack(alignment: .center, spacing: 8) {
            Text("✦")
                .font(.system(size: 12))
                .foregroundColor(Color(hex: "5B6CF7").opacity(0.5))

            HStack(spacing: 4) {
                Text(thinkingPhase)
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.35))
                    .animation(.none, value: thinkingPhase)

                HStack(spacing: 3) {
                    ForEach(0..<3) { i in
                        Circle()
                            .fill(Color(hex: "5B6CF7").opacity(0.5))
                            .frame(width: 4, height: 4)
                            .scaleEffect(isThinking ? 1.0 : 0.4)
                            .animation(
                                .easeInOut(duration: 0.5)
                                    .repeatForever()
                                    .delay(Double(i) * 0.15),
                                value: isThinking
                            )
                    }
                }
            }
        }
    }

    // MARK: - Input bar

    private var inputBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 10) {
                TextField(connectedAI.activeProviderID.map { "Ask \($0.displayName) about this \(noun)…" } ?? "Ask anything about this \(noun == "meeting" ? "meeting" : "recording")…",
                          text: $question, axis: .vertical)
                    .font(.system(size: 13.5))
                    .foregroundColor(.white)
                    .textFieldStyle(.plain)
                    .lineLimit(2...6)
                    .onSubmit { sendMessage() }
                    .uiTestFrame("recordings.ask.input")
                HStack(spacing: 8) {
                    answererChip
                    Spacer()
                    Button { sendMessage() } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 12, weight: .bold)).foregroundColor(.white)
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(question.isEmpty || isThinking ? Color.white.opacity(0.12) : Color(hex: "5B6CF7")))
                    }
                    .buttonStyle(.plain)
                    .disabled(question.isEmpty || isThinking)
                    .keyboardShortcut(.return, modifiers: .command)
                    .accessibilityLabel("Send")
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(WhispererColors.cardBackground(.dark)))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.white.opacity(0.10), lineWidth: 1))
            HStack {
                Text(connectedAI.activeProviderID.map { "Answers from \($0.displayName)" } ?? "Answered on this Mac")
                Spacer()
                Text("↵ to send")
            }
            .font(.system(size: 10.5)).foregroundColor(.white.opacity(0.28))
        }
        .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 14)
    }

    // MARK: - Send

    private func sendMessage() {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, let meeting else { return }
        question = ""
        // The meeting being recorded is asked about its live cards; its row lags behind them.
        let live = AppState.shared.activeMeetingSession
        let liveSegments = live.flatMap { $0.isRecording && $0.meetingID == meeting.id ? $0.segments : nil }

        let userMsg = MeetingChatMessage(role: "user", text: q)
        messages.append(userMsg)
        isThinking = true
        thinkingPhase = "Searching transcript…"

        Task {
            await MeetingChatStore.shared.append(userMsg, meetingID: meeting.id)
            // The stored transcript as it is now — polish may have rewritten it since this pane
            // loaded the meeting, and the question must be answered from the latest text.
            let stored = liveSegments == nil ? await RecordingResolver.segments(for: meeting.id) : nil
            let askSegments = liveSegments ?? (stored?.isEmpty == false ? stored! : meeting.segments)

            // Switch phase label before LLM call
            await MainActor.run {
                streamingText = ""
                thinkingPhase = connectedAI.activeProviderID.map { "Asking \($0.displayName)…" }
                    ?? "Generating answer…"
            }

            let history: [(question: String, answer: String)] = await MainActor.run {
                var pairs: [(question: String, answer: String)] = []
                var pending: String?
                for message in messages {
                    if message.role == "user" { pending = message.text }
                    else if let q = pending { pairs.append((q, MeetingAIService.stripCitations(message.text))); pending = nil }
                }
                return pairs
            }
            let answer = await MeetingAIService.shared.ask(
                question: q,
                meetingID: meeting.id,
                segments: askSegments,
                history: history,
                onPartial: { partial in
                    Task { @MainActor in streamingText = MeetingAIService.stripCitations(partial) }
                }
            )
            await MainActor.run { streamingText = "" }

            let assistantMsg = MeetingChatMessage(
                role:    "assistant",
                text:    answer.text,
                sources: answer.sources.isEmpty ? nil : answer.sources,
                answeredBy: answer.answeredBy?.displayName
            )

            await MainActor.run {
                messages.append(assistantMsg)
                isThinking = false
            }

            await MeetingChatStore.shared.append(assistantMsg, meetingID: meeting.id)
        }
    }

    // MARK: - Clear

    private func clearConversation() {
        guard let meeting else { return }
        messages = []
        Task { await MeetingChatStore.shared.clear(meetingID: meeting.id) }
    }

    // MARK: - On appear

    private func onAppear() {
        guard let meeting else { return }
        Task {
            let saved: [MeetingChatMessage] = await MeetingChatStore.shared.load(meetingID: meeting.id)
            await MainActor.run { messages = saved }
        }
    }
}

// MARK: - Live Notes pane

/// The meeting's notes: the user's own (during or after the meeting) and those AI apps added
/// over MCP, each labelled with who wrote it. AI-added notes appear live.
struct LiveNotesPane: View {
    @ObservedObject var session: MeetingSession
    let meeting: MeetingRecord?

    /// Notes changed outside this pane (an AI app over MCP, or this pane after the meeting).
    @State private var external: [MeetingNote]?

    private var isLive: Bool { session.isRecording && session.meetingID == meeting?.id }

    private var notes: [MeetingNote] {
        if isLive { return session.notes }
        return external ?? meeting?.notes ?? []
    }

    var body: some View {
        VStack(spacing: 0) {
            if notes.isEmpty {
                emptyNotes
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(notes) { note in
                            NoteCard(note: note,
                                     onUpdate: { updated in save(updated) },
                                     onDelete: { delete(note) })
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }
                    }
                    .padding(12)
                    .animation(.spring(response: 0.35, dampingFraction: 0.85), value: notes.map(\.id))
                }
            }

            if meeting != nil { addNoteBar }
        }
        .onReceive(NotificationCenter.default.publisher(for: .meetingNotesDidChange)) { note in
            guard let id = note.object as? UUID, id == meeting?.id,
                  let updated = note.userInfo?["notes"] as? [MeetingNote] else { return }
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { external = updated }
        }
        .onChange(of: meeting?.id) { external = nil }
    }

    private func save(_ updated: MeetingNote) {
        if isLive { session.updateNote(updated); return }
        guard let id = meeting?.id else { return }
        Task { _ = try? await MeetingNotesService.update(noteID: updated.id, text: updated.text, kind: updated.kind,
                                                        in: id, asAuthor: nil) }
    }

    private func delete(_ note: MeetingNote) {
        if isLive { session.deleteNote(id: note.id); return }
        guard let id = meeting?.id else { return }
        Task { _ = try? await MeetingNotesService.delete(noteID: note.id, in: id, asAuthor: nil) }
    }

    private func add(_ kind: NoteKind) {
        if isLive { session.addNote(kind: kind); return }
        guard let id = meeting?.id else { return }
        // After the meeting a note is about the meeting as a whole.
        Task { _ = try? await MeetingNotesService.add(MeetingNote(kind: kind, timestamp: -1), to: id) }
    }

    private var emptyNotes: some View {
        VStack(spacing: 10) {
            Image(systemName: "note.text")
                .font(.system(size: 28, weight: .light))
                .foregroundColor(.white.opacity(0.15))
            Text("No notes yet")
                .font(.system(size: 13))
                .foregroundColor(.white.opacity(0.3))
            Text(isLive ? "Add timestamped notes while recording"
                        : AskSession.isAvailable
                            ? "Add your thoughts — or let Claude, Codex or ChatGPT add theirs through MCP. Ask AI reads them all."
                            : "Add your thoughts, or let apps on this Mac add theirs through MCP.")
                .font(.system(size: 12))
                .foregroundColor(.white.opacity(0.25))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private var addNoteBar: some View {
        HStack(spacing: 8) {
            Text("Add:")
                .font(.system(size: 12))
                .foregroundColor(.white.opacity(0.4))
            ForEach(NoteKind.allCases, id: \.self) { kind in
                Button { add(kind) } label: {
                    Text(kind.rawValue)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(Color(hex: kind.colorHex))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color(hex: kind.colorHex).opacity(0.12))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.white.opacity(0.04))
    }
}

extension AIProviderID {
    /// Best guess at which AI wrote a note, from the name it gave ("Claude", "codex-cli"…).
    static func fromAuthor(_ author: String) -> AIProviderID? {
        let a = author.lowercased()
        if a.contains("claude") || a.contains("anthropic") { return .claudeCode }
        if a.contains("codex") { return .codex }
        if a.contains("chatgpt") || a.contains("openai") || a.contains("gpt") { return .chatGPT }
        if a.contains("antigravity") { return .antigravity }
        if a.contains("gemini") || a.contains("google") { return .geminiKey }
        return nil
    }
}

struct NoteCard: View {
    @State var note: MeetingNote
    var onUpdate: ((MeetingNote) -> Void)?
    var onDelete: (() -> Void)?
    @State private var hovering = false
    @FocusState private var editorFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(note.kind.rawValue)
                    .font(.system(size: 10, weight: .bold))
                    .tracking(0.4)
                    .foregroundColor(Color(hex: note.kind.colorHex))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color(hex: note.kind.colorHex).opacity(0.12))
                    .clipShape(Capsule())
                authorLabel
                Spacer()
                if hovering, onDelete != nil {
                    Button { onDelete?() } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(.white.opacity(0.4))
                    }
                    .buttonStyle(.plain)
                    .help("Delete note")
                }
                Text(note.isGeneral ? "Meeting" : formatTimestamp(note.timestamp))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundColor(.white.opacity(0.3))
            }
            // TextEditor, not a vertical-axis TextField: on macOS Return ends editing in the latter,
            // and notes need line breaks. A hidden Text mirrors the content so the card grows with it;
            // it alone decides the height, and the editor and the hand-drawn placeholder (the system
            // one is dark-on-dark here) are laid over it, so the editor's flexible size can never
            // stretch the card. A trailing newline needs a character after it, or Text drops the line.
            Text(note.text.isEmpty ? " " : (note.text.hasSuffix("\n") ? note.text + " " : note.text))
                .font(.system(size: 13))
                .opacity(0)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 5)
                .overlay(alignment: .topLeading) {
                    TextEditor(text: $note.text)
                        .font(.system(size: 13))
                        .foregroundColor(.white.opacity(0.85))
                        .scrollContentBackground(.hidden)
                        .scrollDisabled(true)
                        .background(Color.clear)
                        .tint(Color(hex: note.kind.colorHex))
                        .focused($editorFocused)
                        .accessibilityLabel("Note")
                        .uiTestFrame("note.editor")
                }
                .overlay(alignment: .topLeading) {
                    if note.text.isEmpty {
                        Text("Note…")
                            .font(.system(size: 13))
                            .foregroundColor(.white.opacity(0.35))
                            .padding(.horizontal, 5)
                            .allowsHitTesting(false)
                    }
                }
            .padding(.horizontal, -5)
            .onChange(of: note.text) { onUpdate?(note) }
        }
        .padding(10)
        .background(Color(hex: "14142B"))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color(hex: note.kind.colorHex).opacity(editorFocused ? 0.45 : 0), lineWidth: 1)
                .allowsHitTesting(false)
        )
        .animation(.easeOut(duration: 0.15), value: editorFocused)
        .onHover { hovering = $0 }
    }

    /// "You", or the AI app's real icon + name.
    @ViewBuilder
    private var authorLabel: some View {
        if let author = note.author {
            HStack(spacing: 4) {
                ProviderMark(provider: AIProviderID.fromAuthor(author), size: 12)
                Text(author)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.white.opacity(0.55))
                    .lineLimit(1)
            }
            .help("Added by \(author) through MCP")
        } else {
            Text("You")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.white.opacity(0.35))
        }
    }

    private func formatTimestamp(_ seconds: Double) -> String {
        String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60)
    }
}

// MARK: - Speakers pane

struct SpeakersPane: View {
    let meeting: MeetingRecord?
    @ObservedObject var session: MeetingSession
    /// Fires with (speakerIndex, newName) when the user renames from this panel.
    var onSpeakerRenamed: ((Int, String) -> Void)?

    private var segments: [MeetingSegment] {
        if session.isRecording && session.meetingID == meeting?.id {
            return session.segments
        }
        return meeting?.segments ?? []
    }

    private var speakerStats: [(index: Int, name: String, wordCount: Int, turns: Int)] {
        var stats: [Int: (name: String, words: Int, turns: Int)] = [:]
        for seg in segments {
            let wc = seg.text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.count
            stats[seg.speakerIndex, default: (seg.speakerName, 0, 0)].words += wc
            stats[seg.speakerIndex, default: (seg.speakerName, 0, 0)].turns += 1
            stats[seg.speakerIndex, default: (seg.speakerName, 0, 0)].name = seg.speakerName
        }
        return stats.map { (index: $0.key, name: $0.value.name, wordCount: $0.value.words, turns: $0.value.turns) }
            .sorted { $0.wordCount > $1.wordCount }
    }

    private var participants: [MeetingParticipant] {
        (meeting?.participants ?? []).filter { $0.response != .declined }
    }

    /// Invite names nobody has been given yet — offered as one-click names for unnamed voices.
    private func unassignedNames(roster: [(index: Int, name: String)]) -> [String] {
        let taken = Set(roster.map { SpeakerNaming.normalized($0.name) })
        var seen = Set<String>()
        return participants.map(\.displayName).filter {
            let key = SpeakerNaming.normalized($0)
            return !taken.contains(key) && seen.insert(key).inserted
        }
    }

    var body: some View {
        // Computed once per render. `speakerStats` word-splits every segment of the meeting, and
        // it used to be re-derived per row (via `roster`, `duplicateIndices`, `unassignedNames`)
        // on every live-session publish.
        let stats = speakerStats
        let roster = stats.map { (index: $0.index, name: $0.name) }
        let duplicates = SpeakerNaming.duplicateIndices(in: roster)
        let suggestions = unassignedNames(roster: roster)
        let participants = self.participants
        return ScrollView {
            LazyVStack(spacing: 10) {
                if stats.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "person.2.fill")
                            .font(.system(size: 28, weight: .light))
                            .foregroundColor(.white.opacity(0.15))
                        Text("No speakers yet")
                            .font(.system(size: 13))
                            .foregroundColor(.white.opacity(0.3))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 40)
                } else {
                    let totalWords = max(1, stats.map { $0.wordCount }.reduce(0, +))
                    ForEach(stats, id: \.index) { sp in
                        SpeakerStatRow(
                            speaker: sp,
                            fraction: Double(sp.wordCount) / Double(totalWords),
                            isDuplicate: duplicates.contains(sp.index),
                            speakerRoster: roster,
                            suggestedNames: [MeetingSegment].isDefaultSpeakerName(sp.name) ? suggestions : [],
                            onRenamed: onSpeakerRenamed
                        )
                    }
                }
                if !participants.isEmpty {
                    InviteParticipantsCard(participants: participants)
                }
            }
            .padding(14)
        }
    }
}

/// The people on the calendar invite, so you can see who was expected even before every voice
/// has a name.
struct InviteParticipantsCard: View {
    let participants: [MeetingParticipant]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "calendar")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(Color(hex: "F97316"))
                Text("ON THE INVITE")
                    .font(.system(size: 9.5, weight: .bold))
                    .tracking(0.8)
                    .foregroundColor(.white.opacity(0.45))
            }
            ForEach(participants, id: \.email) { person in
                HStack(spacing: 8) {
                    Text(person.displayName)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.white.opacity(0.85))
                        .lineLimit(1)
                    if person.isSelf { tag("You") }
                    if person.isOrganizer { tag("Organizer") }
                    Spacer(minLength: 4)
                }
                .help(person.email)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(hex: "14142B").opacity(0.6))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func tag(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .bold))
            .foregroundColor(.white.opacity(0.5))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.white.opacity(0.08)))
    }
}

/// Wraps chips onto as many lines as they need.
struct SuggestionFlow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? .greatestFiniteMagnitude
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { y += row + spacing; x = 0; row = 0 }
            x += size.width + spacing
            row = max(row, size.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: min(widest, width), height: y + row)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX { y += row + spacing; x = bounds.minX; row = 0 }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            row = max(row, size.height)
        }
    }
}

// MARK: - RTL-aware chat text view

/// NSTextField wrapper that sets paragraph base writing direction for RTL text.
/// SwiftUI Text cannot set baseWritingDirection reliably (see CLAUDE.md), so Hebrew and
/// Arabic answers would render with punctuation and [Xs] citations on the wrong side.
/// Mirrors the pattern in MeetingSegmentTextView (MeetingSegmentRow.swift).
/// Copies an Ask AI answer; says "Copied" for a moment.
private struct CopyAnswerButton: View {
    let text: String
    @State private var copied = false
    @State private var hovering = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = true
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.5))
                copied = false
            }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(copied ? Color(hex: "10B981") : .white.opacity(hovering ? 0.85 : 0.45))
                .frame(width: 26, height: 26)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(hovering ? 0.08 : 0)))
                .contentShape(RoundedRectangle(cornerRadius: 7))
                .animation(.easeOut(duration: 0.12), value: hovering)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(copied ? "Copied" : "Copy answer")
        .accessibilityLabel(copied ? "Copied" : "Copy answer")
    }
}

private struct ChatBubbleTextView: NSViewRepresentable {
    let text: String
    let isRTL: Bool
    let fontSize: CGFloat
    let textColor: NSColor

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: "")
        field.isEditable = false
        field.isSelectable = true   // preserves text-selection behaviour
        field.drawsBackground = false
        field.isBordered = false
        field.lineBreakMode = .byWordWrapping
        field.maximumNumberOfLines = 0
        field.cell?.truncatesLastVisibleLine = false
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        let c = context.coordinator
        guard text != c.lastText || isRTL != c.lastIsRTL else { return }
        c.lastText = text
        c.lastIsRTL = isRTL

        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        style.baseWritingDirection = isRTL ? .rightToLeft : .leftToRight
        style.alignment = isRTL ? .right : .left

        field.attributedStringValue = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .regular),
            .foregroundColor: textColor,
            .paragraphStyle: style,
        ])
    }

    /// The wrapped text's height at the offered width, asked on every layout. Without it SwiftUI
    /// sized the field from its first line: a long question showed one line, and a long answer
    /// drew past its bubble over the sources and the provider badge (2026-11-10). Same fix as
    /// `MeetingSegmentTextView.sizeThatFits`.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView field: NSTextField, context: Context) -> CGSize? {
        let width = proposal.width ?? field.bounds.width
        guard width.isFinite, width > 0 else { return nil }
        field.preferredMaxLayoutWidth = width
        let height = field.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width,
                                                            height: .greatestFiniteMagnitude)).height ?? 0
        return CGSize(width: width, height: ceil(height))
    }

    final class Coordinator {
        var lastText: String = ""
        var lastIsRTL: Bool = false
    }
}

struct SpeakerStatRow: View {
    let speaker: (index: Int, name: String, wordCount: Int, turns: Int)
    let fraction: Double
    var isDuplicate: Bool = false
    var speakerRoster: [(index: Int, name: String)] = []
    /// Names from the calendar invite not given to anyone yet; one click names this voice.
    var suggestedNames: [String] = []
    var onRenamed: ((Int, String) -> Void)?

    @State private var isHovered = false
    @State private var isEditing = false
    @State private var draft = ""
    @FocusState private var fieldFocused: Bool

    private var accent: Color { speakerColor(for: speaker.index) }

    /// Nil when the draft name is free; the conflicting display name when not.
    private var conflict: String? {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return SpeakerNaming.conflictingName(for: trimmed,
                                             in: speakerRoster,
                                             excluding: speaker.index)
    }

    private var isSelf: Bool {
        SpeakerNaming.normalized(draft) == SpeakerNaming.normalized(speaker.name)
    }

    private var canSave: Bool {
        let t = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return !t.isEmpty && conflict == nil && !isSelf
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                // Avatar
                ZStack {
                    Circle()
                        .fill(accent.opacity(0.2))
                        .frame(width: 32, height: 32)
                    Text(String(speaker.name.prefix(1)))
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(accent)
                }

                // Name / editor
                VStack(alignment: .leading, spacing: 2) {
                    if isEditing {
                        TextField("Speaker name", text: $draft)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.white)
                            .textFieldStyle(.plain)
                            .focused($fieldFocused)
                            .onSubmit { commitEdit() }
                            .onExitCommand { cancelEdit() }
                        if let existing = conflict {
                            let displayName = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                            Text("\u{201C}\(displayName)\u{201D} is already \(existing)\u{2019}s name")
                                .font(.system(size: 10))
                                .foregroundColor(Color(hex: "EF4444"))
                        }
                    } else {
                        HStack(spacing: 6) {
                            Text(speaker.name)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(.white)
                            if isDuplicate {
                                Text("Duplicate name")
                                    .font(.system(size: 9, weight: .bold))
                                    .tracking(0.3)
                                    .foregroundColor(Color(hex: "F59E0B"))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color(hex: "F59E0B").opacity(0.12))
                                    .clipShape(Capsule())
                            }
                        }
                    }
                    Text("\(speaker.wordCount) words · \(speaker.turns) turns")
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.4))
                }

                Spacer()

                if isEditing {
                    HStack(spacing: 6) {
                        Button("Save") { commitEdit() }
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(canSave ? accent : .white.opacity(0.25))
                            .disabled(!canSave)
                            .buttonStyle(.plain)
                        Button("Cancel") { cancelEdit() }
                            .font(.system(size: 11))
                            .foregroundColor(.white.opacity(0.4))
                            .buttonStyle(.plain)
                    }
                } else {
                    HStack(spacing: 6) {
                        if isHovered {
                            Button {
                                draft = speaker.name
                                isEditing = true
                                fieldFocused = true
                            } label: {
                                Image(systemName: "pencil")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundColor(.white.opacity(0.5))
                                    .frame(width: 22, height: 20)
                                    .background(Color.white.opacity(0.06),
                                                in: RoundedRectangle(cornerRadius: 5))
                            }
                            .buttonStyle(.plain)
                        }
                        Text("\(Int(fraction * 100))%")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(accent)
                    }
                }
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color.white.opacity(0.06))
                        .frame(height: 4)
                    RoundedRectangle(cornerRadius: 2)
                        .fill(accent.opacity(0.7))
                        .frame(width: geo.size.width * fraction, height: 4)
                }
            }
            .frame(height: 4)

            if !isEditing && !suggestedNames.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Who is this?")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(.white.opacity(0.45))
                    SuggestionFlow(spacing: 6) {
                        ForEach(suggestedNames, id: \.self) { name in
                            Button { onRenamed?(speaker.index, name) } label: {
                                Text(name)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundColor(.white.opacity(0.85))
                                    .lineLimit(1)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(Capsule().fill(accent.opacity(0.14)))
                                    .overlay(Capsule().stroke(accent.opacity(0.3), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .pointerOnHover()
                            .help("Name this voice \(name)")
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(12)
        .background(Color(hex: "14142B"))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .onHover { isHovered = $0 }
    }

    private func commitEdit() {
        let name = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSave else { return }
        isEditing = false
        onRenamed?(speaker.index, name)
    }

    private func cancelEdit() {
        isEditing = false
        draft = ""
    }
}
