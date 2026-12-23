//
//  AskViews.swift
//  Whisperer
//
//  The conversation across meetings, and Workspace → Ask around it.
//

import SwiftUI

struct AskConversationView: View {
    @ObservedObject var session: AskSession
    var focus: FocusState<Bool>.Binding

    var body: some View {
        VStack(spacing: 0) {
            scopes
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if session.thread.turns.isEmpty { suggestions }
                        ForEach(session.thread.turns) { turn in turnView(turn) }
                        if let consent = session.consent { consentCard(consent) }
                        if let stage = session.stage {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text(stage).font(.system(size: 12)).foregroundColor(.white.opacity(0.6))
                            }
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: session.thread.turns) { _, _ in proxy.scrollTo("end") }
            }
            Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
            composer
        }
        .onAppear { session.refreshProviderName() }
    }

    private var scopes: some View {
        HStack(spacing: 6) {
            Text("LOOK IN").font(.system(size: 11, weight: .semibold)).tracking(1.2)
                .foregroundColor(.white.opacity(0.4)).padding(.trailing, 4)
            ForEach(AskScope.allCases) { scope in
                let on = session.scope == scope
                Button { session.scope = scope } label: {
                    Text(scope.title).font(.system(size: 12, weight: .semibold))
                        .foregroundColor(on ? .white : .white.opacity(0.65))
                        .padding(.horizontal, 11).frame(height: 27)
                        .background(Capsule().fill(on ? WhispererColors.accentDark : Color.white.opacity(0.06)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .uiTestFrame("ask.scope.\(scope.rawValue)")
            }
            Spacer()
            Label(session.providerName, systemImage: session.providerName == "On this Mac" ? "lock.fill" : "cloud.fill")
                .font(.system(size: 11, weight: .semibold)).foregroundColor(.white.opacity(0.8))
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Capsule().fill(Color.white.opacity(0.08)))
                .help("Change it on the LLM page")
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private var suggestions: some View {
        VStack(alignment: .leading, spacing: 8) {
            ProUpsellCard(feature: .ai)
            Text("Ask anything your meetings can answer.")
                .font(.system(size: 14, weight: .semibold)).foregroundColor(.white)
            ForEach(["What did we decide recently?", "What are my open action items?", "What questions are still open?"], id: \.self) { text in
                Button { session.ask(text) } label: {
                    Text(text).font(.system(size: 13)).foregroundColor(.white.opacity(0.85))
                        .padding(.horizontal, 12).padding(.vertical, 9)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color(hex: "14142B")))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func turnView(_ turn: AskTurn) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Spacer(minLength: 60)
                Text(turn.question).font(.system(size: 13)).foregroundColor(.white)
                    .textSelection(.enabled)
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 14).fill(WhispererColors.accentDark))
            }
            if !turn.answer.isEmpty {
                Text(turn.answer).font(.system(size: 13)).lineSpacing(5)
                    .foregroundColor(turn.failed ? Color(hex: "F59E0B") : .white.opacity(0.9))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if turn.failed, turn.answeredBy != nil, turn.answeredBy != "This Mac" {
                Button("Answer on this Mac") { session.answerOnThisMac(turn: turn.id) }
                    .buttonStyle(.plain).font(.system(size: 12, weight: .semibold))
                    .foregroundColor(WhispererColors.accentBlue)
            }
            if !turn.sources.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: 8, alignment: .top)], alignment: .leading, spacing: 8) {
                    ForEach(turn.sources) { source in sourceCard(source) }
                }
            }
            if !turn.failed, turn.passageCount > 0 {
                Text("\(turn.answeredBy ?? "AI") · \(turn.passageCount) passages from \(turn.recordingCount) \(turn.recordingCount == 1 ? "recording" : "recordings")")
                    .font(.system(size: 11)).foregroundColor(.white.opacity(0.4))
            }
        }
    }

    private func sourceCard(_ source: AskPassage) -> some View {
        Button {
            guard let recording = source.recording else { return }
            QuickSearchController.shared.openRecording(recording, time: source.time,
                                                       terms: AskRetriever.terms(source.text).prefix(6).map { $0 })
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(source.number) · \(source.title)").font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white).lineLimit(1)
                Text([source.date.formatted(date: .abbreviated, time: .omitted), source.timeLabel].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 11)).foregroundColor(WhispererColors.accentBlue)
                Text(source.text).font(.system(size: 11)).foregroundColor(.white.opacity(0.6)).lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(hex: "14142B")))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func consentCard(_ consent: AskSession.Consent) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Send \(session.scope.passageKind) passages to \(consent.provider.recipient)?")
                .font(.system(size: 16, weight: .semibold)).foregroundColor(.white)
            Text("To answer this, Whisperer sends your question and the matching \(session.scope.passageKind) passages (about \(consent.passages) from \(consent.recordings) recordings) to \(consent.provider.recipient) through \(consent.provider.displayName). Audio is never sent. You are asked once per provider.")
                .font(.system(size: 13)).lineSpacing(3).foregroundColor(.white.opacity(0.75))
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button { session.allowAndContinue() } label: {
                    Text("Allow and ask").font(.system(size: 13, weight: .semibold)).foregroundColor(.white)
                        .padding(.horizontal, 16).frame(height: 34)
                        .background(RoundedRectangle(cornerRadius: 8).fill(WhispererColors.accentGradient))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .uiTestFrame("ask.consent.allow")
                Button { session.answerOnThisMac() } label: {
                    Text("Answer on this Mac instead").font(.system(size: 13)).foregroundColor(.white)
                        .padding(.horizontal, 14).frame(height: 34)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color(hex: "1C1C3A")))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .uiTestFrame("ask.consent.local")
            }
        }
        .padding(18)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(hex: "14142B")))
    }

    private var composer: some View {
        HStack(spacing: 10) {
            TextField(session.thread.turns.isEmpty ? "Ask a question…" : "Ask a follow-up…", text: $session.draft)
                .textFieldStyle(.plain).font(.system(size: 13)).foregroundColor(.white)
                .focused(focus)
                .onSubmit { session.ask(session.draft) }
                .padding(.horizontal, 14).frame(height: 38)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(hex: "14142B")))
            Button { if session.isBusy { session.stop() } else { session.ask(session.draft) } } label: {
                Image(systemName: session.isBusy ? "stop.fill" : "arrow.up")
                    .font(.system(size: 13, weight: .bold)).foregroundColor(.white)
                    .frame(width: 38, height: 38)
                    .background(RoundedRectangle(cornerRadius: 8).fill(WhispererColors.accentGradient))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(session.isBusy ? "Stop" : "Ask")
        }
        .padding(12)
    }
}

/// Workspace → Ask: saved conversations beside the open one.
struct AskPageView: View {
    @ObservedObject var session: AskSession = .shared
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Button { session.newThread(); focused = true } label: {
                    Label("New question", systemImage: "plus").font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white).frame(maxWidth: .infinity).frame(height: 36)
                        .background(RoundedRectangle(cornerRadius: 8).fill(WhispererColors.accentGradient))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .uiTestFrame("ask.new")
                if !session.threads.isEmpty {
                    Text("RECENT").font(.system(size: 11, weight: .semibold)).tracking(1.2)
                        .foregroundColor(.white.opacity(0.4)).padding(.horizontal, 8).padding(.top, 10)
                }
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(session.threads) { thread in threadRow(thread) }
                    }
                }
            }
            .padding(12)
            .frame(width: 240)
            Rectangle().fill(Color.white.opacity(0.06)).frame(width: 1)
            AskConversationView(session: session, focus: $focused)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(hex: "0C0C1A"))
        .environment(\.colorScheme, .dark)
        .onAppear { focused = true }
    }

    private func threadRow(_ thread: AskThread) -> some View {
        let on = session.thread.id == thread.id
        return Button { session.open(thread.id) } label: {
            Text(thread.title).font(.system(size: 13, weight: on ? .semibold : .regular))
                .foregroundColor(on ? .white : .white.opacity(0.65))
                .lineLimit(2).multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 12).fill(on ? Color(hex: "14142B") : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { Button("Delete", role: .destructive) { session.delete(thread.id) } }
    }
}
