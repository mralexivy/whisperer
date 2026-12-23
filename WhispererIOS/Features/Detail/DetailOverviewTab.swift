//
//  DetailOverviewTab.swift
//  WhispererIOS
//
//  Summary, topics, decisions, open questions and highlights — each with an
//  evidence chip. "Basic notes" when written by the extractive fallback; a stale
//  banner when the transcript was edited after the notes were made.
//

import SwiftUI

struct DetailOverviewTab: View {
    let model: MeetingDetailModel
    let onEvidence: (SegmentKey) -> Void
    let onRegenerate: () -> Void
    let onShowTranscript: () -> Void

    @Environment(AppServices.self) private var services

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.lg) {
                if let record = model.artifact {
                    notes(record)
                } else {
                    noNotes
                }
            }
            .padding(Space.md)
            .frame(maxWidth: 680, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: Notes

    @ViewBuilder private func notes(_ record: ArtifactRecord) -> some View {
        if model.isStale { staleBanner }
        if record.provider == .extractive {
            Label {
                Text("Basic notes — picked from sentences in the transcript, without an AI model.")
            } icon: {
                Image(systemName: "text.quote")
            }
            .font(TypeRole.metadata)
            .foregroundStyle(Palette.textSecondary)
            .accessibilityElement(children: .combine)
        }
        if model.isRegenerating {
            ProgressView("Writing notes…").frame(maxWidth: .infinity)
        }
        let a = record.artifact
        if !a.summary.isEmpty {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("Summary").font(TypeRole.section).accessibilityAddTraits(.isHeader)
                Text(a.summary).font(TypeRole.body).foregroundStyle(Palette.textPrimary).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .naturalTextDirection(a.summary)
            }
        }
        itemSection("Topics", a.topics)
        itemSection("Decisions", a.decisions)
        itemSection("Open questions", a.openQuestions)
        itemSection("Highlights", a.highlights)
        if a == .empty || (a.summary.isEmpty && a.topics.isEmpty && a.decisions.isEmpty && a.openQuestions.isEmpty && a.highlights.isEmpty && a.actions.isEmpty) {
            Text("Nothing notable was found in this transcript.")
                .font(TypeRole.body)
                .foregroundStyle(Palette.textSecondary)
        }
    }

    @ViewBuilder private func itemSection(_ title: LocalizedStringKey, _ items: [EvidenceItem]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: Space.sm) {
                Text(title).font(TypeRole.section).accessibilityAddTraits(.isHeader)
                ForEach(items) { item in
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        Text(item.text).font(TypeRole.body).foregroundStyle(Palette.textPrimary).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .naturalTextDirection(item.text)
                        EvidenceChips(sourceIDs: item.sourceIDs, segmentsByKey: model.segmentsByKey, onTap: onEvidence)
                    }
                    .padding(Space.sm)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Palette.surface, in: RoundedRectangle(cornerRadius: Radius.small, style: .continuous))
                }
            }
        }
    }

    private var staleBanner: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.sm) {
            Image(systemName: "exclamationmark.arrow.triangle.2.circlepath")
                .foregroundStyle(Palette.warning)
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text("Notes may be out of date").font(TypeRole.bodyEmphasis)
                Text("You edited the transcript after these notes were written. Your edited action items are kept.")
                    .font(TypeRole.metadata)
                    .foregroundStyle(Palette.textSecondary)
            }
            Spacer(minLength: 0)
            Button("Regenerate", action: onRegenerate)
                .disabled(model.isRegenerating)
                .frame(minHeight: minTouchTarget)
        }
        .padding(Space.sm)
        .background(Palette.warning.opacity(0.1), in: RoundedRectangle(cornerRadius: Radius.small, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    // MARK: No notes

    @ViewBuilder private var noNotes: some View {
        if let rec = model.recording {
            if rec.status.isProcessing || services.processingState.item(rec.id) != nil {
                VStack(spacing: Space.sm) {
                    if let progress = services.processingState.item(rec.id)?.progress {
                        ProgressView(value: progress)
                    } else {
                        ProgressView()
                    }
                    Text(rec.status == .enriching ? "Writing notes…" : "Transcribing on this device…")
                        .font(TypeRole.body)
                        .foregroundStyle(Palette.textSecondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, Space.xl)
            } else if model.segments.isEmpty {
                ContentUnavailableView("No transcript yet", systemImage: "text.badge.xmark",
                                       description: Text(rec.status.isRecoverable
                                                         ? "Your audio is safe. Resume processing from Recovery in Settings."
                                                         : "The transcript will appear here when processing finishes."))
            } else if model.recording?.kind == .meeting {
                notesUnavailable(failed: model.notesFailed && rec.errorCode != nil)
            } else {
                Text("Notes are made for meetings. The full text is in Transcript.")
                    .font(TypeRole.body)
                    .foregroundStyle(Palette.textSecondary)
            }
        }
    }

    private func notesUnavailable(failed: Bool) -> some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Label(failed ? "Notes couldn't be written" : "No notes yet",
                  systemImage: failed ? "exclamationmark.triangle" : "note.text")
                .font(TypeRole.bodyEmphasis)
            Text(failed
                 ? "Your transcript is complete and saved. Writing notes failed on this device — you can try again."
                 : "Your transcript is ready. Notes are written on this device and nothing is uploaded.")
                .font(TypeRole.body)
                .foregroundStyle(Palette.textSecondary)
            HStack(spacing: Space.sm) {
                Button(failed ? "Retry" : "Write notes", action: onRegenerate)
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(model.isRegenerating)
                Button("Read transcript", action: onShowTranscript)
                    .buttonStyle(SecondaryButtonStyle())
            }
            if model.isRegenerating { ProgressView("Writing notes…") }
        }
        .padding(Space.md)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: Radius.medium, style: .continuous))
    }
}

#Preview {
    NavigationStack { MeetingDetailView(recordingID: SampleContent.recordingID) }
        .environment(AppServices.preview())
}
