//
//  MeetingSession.swift
//  Whisperer
//
//  Live recording session state — bridging AppState → MeetingManager.
//

import Foundation
import SwiftUI
import Combine

/// Which surface owns the live UI for a recording, decided by where it was started from.
///
/// Both surfaces render the same `MeetingSession`, so this only says which one to *raise* —
/// the user can hand over either way at any time (the workspace header's float button, the
/// live window's "Open in Workspace"). Raising the wrong one is not cosmetic: the floating
/// window sits over whatever the user is meeting in, and the workspace is 1100pt of review
/// affordances that cover the call.
enum MeetingLiveSurface {
    /// Floating rail. A detected call: the workspace is not open and must not be raised over it.
    case floatingWindow
    /// The workspace itself. The user pressed Start in Meeting Studio and is already looking at
    /// the transcript there — nothing extra is put on screen.
    case workspace
}

@MainActor
class MeetingSession: ObservableObject {
    @Published var meetingID: UUID?
    @Published var segments: [MeetingSegment] = []
    var chunkGeneration: Int = 0
    @Published var notes: [MeetingNote] = []
    @Published var isRecording: Bool = false
    /// True while the user dictates on top of this meeting (`AppState.beginMeetingInterlude`).
    /// The meeting's capture is paused for that span; the surfaces show it.
    @Published var isPausedForDictation: Bool = false
    /// Set by the started-by-mistake card (countdown ran out, or Discard pressed). The stop path
    /// then deletes the meeting — but only if it is still empty once the tail has landed.
    var discardRequested = false
    @Published var elapsedSeconds: Double = 0

    /// Backing store for `livePreviewText`. Private so every write goes through the editor
    /// below; `@Published` on it is what still drives `objectWillChange` for the views, which
    /// read the computed property.
    @Published private var livePreviewStorage: String = ""

    /// Whether there is any live text — an open paragraph or a preview tail. Publishes only when that flips, so a view
    /// that needs just "is there a live bubble" is not re-evaluated by every word (see `MeetingLiveEdge`).
    var liveTailPresence: AnyPublisher<Bool, Never> {
        Publishers.CombineLatest($currentSegmentText, $livePreviewStorage)
            .map { !$0.isEmpty || !$1.isEmpty }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    var hasLiveTail: Bool { !currentSegmentText.isEmpty || !livePreviewStorage.isEmpty }

    /// The not-yet-committed tail, written by `AppState`'s preview callbacks at the transcriber's
    /// ~300–500 ms cadence and rendered under the open card.
    ///
    /// The setter is the streaming contract's live half: the tail is polished by the *same*
    /// editor as everything else, minus list reflow. Nothing here restores punctuation, respells
    /// a word from context or touches grammar — the deterministic editor has no such pass — so
    /// the conservative subset falls out of the pipeline rather than needing a second one. It
    /// matters that live and committed text agree: a filler the card drops but the tail keeps
    /// would flicker back into view every time the preview refreshed.
    ///
    /// This one stays on the main actor, unlike the batch pass in `applyEditor`. A property
    /// setter cannot await, so hopping would mean the write lands some time after the caller
    /// returns — and the preview is a *replacement*, not an append, so two 400 ms callbacks
    /// completing out of order would show older text than the one before it. The work is one
    /// utterance-sized graph, not a whole meeting, and it no longer pays the quadratic
    /// `index(of:)` scan that made it grow with tail length.
    var livePreviewText: String {
        get { livePreviewStorage }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            livePreviewStorage = trimmed.isEmpty ? "" : polishUtterance(trimmed)
            // Live words are content too — a long first sentence reaches here well before its
            // chunk commits, and the started-by-mistake card must not count down over it.
            if !trimmed.isEmpty, isRecording { AppState.shared.meetingSilenceWatcher.noteSpeech() }
        }
    }

    // Accumulated text for the current in-progress segment (dark committed text).
    // Grows as chunks land; flushed to a MeetingSegment on the rules below.
    @Published var currentSegmentText: String = ""
    @Published var currentSegmentStartTimestamp: Double = 0

    /// Speaker the diarizer currently attributes speech to. Stays 0 on backends without
    /// diarization, which is exactly today's single-speaker behaviour.
    @Published var currentSpeakerIndex: Int = 0
    @Published var currentSpeakerName: String = "Speaker 1"

    /// Who the diarizer believes is talking *right now*, from its tentative (not yet
    /// finalized) timeline. Drives the live bubble label only — `currentSpeakerIndex`
    /// moves later, when text is actually attributed, which is what closes a paragraph.
    @Published var liveSpeakerIndex: Int = 0
    @Published var liveSpeakerName: String = "Speaker 1"

    /// True once the diarizer has reported any speaker at all — lets the UI show
    /// "Detecting…" instead of asserting "Speaker 1" before it knows.
    @Published var hasSpeakerSignal: Bool = false

    /// Set to `true` by AppState when `MeetingSpeakerCoordinator` is active. When true,
    /// `livePreviewText` is owned exclusively by the coordinator's `onPendingTail` callback —
    /// `accumulate` must not clear it when committing attributed text, because the coordinator
    /// will republish the correct pending tail immediately after. Clearing it here and relying
    /// on the next `onPendingTail` to restore it creates a one-task race that can strand the
    /// tail blank for the duration of a pause.
    var coordinatorOwnsTail: Bool = false

    /// Custom names typed during the recording, keyed by speaker index, so segments
    /// flushed *after* a rename pick the new name up too.
    private var speakerNames: [Int: String] = [:]

    /// The calendar invite of this meeting, when it was matched to one. Drives automatic speaker
    /// names (`SpeakerSourceAttribution`). Set by `MeetingSessionCoordinator` after the start.
    var participants: [MeetingParticipant] = []
    /// Per-buffer mic and call levels from the call-audio tap; nil when the call is not captured.
    /// Set by `MeetingCallAudioController`. Holds the mixer, so it outlives the capture's stop.
    var sourceActivity: (() -> [SystemAudioMixer.SourceFrame])?
    /// Speakers the user named by hand. Automatic naming never touches them.
    private var userNamedSpeakers: Set<Int> = []
    private var lastAutomaticNamingAt: Double = -.infinity

    /// Hard cap on how much audio one transcript card may cover.
    private let maxSegmentDuration: Double = 30.0

    /// Audio-time gap between two chunks that counts as the speaker pausing. Below this,
    /// chunks are treated as one continuous paragraph.
    private let silenceSplitGap: Double = 1.2

    /// Floors below which a paragraph is not worth its own card. A gap or idle break that
    /// would produce one is declined and the text merges into the next card instead — per
    /// Rule 19 an open card is neither invisible nor at risk, and the 30s cap is the backstop.
    private let minSegmentDuration: Double = 5.0
    private let minSegmentWords: Int = 12

    // Silence-based flush: fires 2.5s after the last chunk if no further speech arrives.
    private var silenceFlushTask: Task<Void, Never>?

    /// Tail of the chain of CoreData appends. Every commit awaits its predecessor, so cards
    /// reach `segmentsJSON` in transcript order and the post-stop pass has one handle to wait
    /// on. Two bare `Task`s fired from consecutive flushes had no order between them.
    private var pendingPersistence: Task<Void, Never>?

    /// Audio-time end of the most recently appended chunk. All segment boundaries are
    /// placed on this clock so they line up with the recorded audio during playback.
    private var lastChunkEndTimestamp: Double = 0

    // Elapsed timer
    private var timerTask: Task<Void, Never>?
    private var recordingStartDate: Date?

    /// True from the first line of `startRecording` until it has either bailed out or
    /// set `isRecording`. `isRecording` alone cannot guard the entry: it is only set
    /// after `prepareMeetingASRBridge()` and `beginSession()`, and the former polls for
    /// up to 90s while Nemotron loads. Every tap on Start during that window used to
    /// pass the guard and create its own CoreData row — the extra rows were then left
    /// with `isInProgress = true` and showed up as "crash recovery: finalizing N
    /// interrupted session(s)" on the next launch.
    private var isStarting = false

    /// The app that triggered this recording (toast-started meetings only).
    /// Cleared at the start of each recording so nothing from a previous session leaks.
    @Published private(set) var sourceBundleID: String? = nil
    @Published private(set) var sourceAppName: String? = nil

    /// A short, visible note when the call's audio is not being recorded from the call app —
    /// the user is on speakers (the microphone hears it), or capture is unavailable. `nil`
    /// while both sides are captured, or when the user turned call audio off in Settings.
    /// Owned by `MeetingCallAudioController`.
    @Published var callAudioNote: String? = nil

    // MARK: - Deterministic editor

    /// The two configurations of the shared editor this session runs.
    ///
    /// Built once per recording rather than per chunk: `AliasEngine` compiles the user dictionary
    /// plus the shipped lexicon into a table at init, and the live tail alone would rebuild it
    /// two or three times a second. A dictionary entry added mid-meeting is therefore picked up
    /// at the next start, which is the same staleness the meeting's own model choice has.
    ///
    /// They differ only in `formatsLists`, which is the live-versus-authoritative seam:
    /// enumerations routinely straddle a VAD chunk or a diarizer turn, so reflowing one
    /// mid-stream would number half a list here and restart the numbering there. The card pass
    /// is the first point where the whole paragraph exists at once.
    private var utteranceEditor: DeterministicPolisher?
    private var cardEditor: DeterministicPolisher?

    /// The chunks that built the open card, so the card pass can read the silence between them.
    ///
    /// Appended only by `accumulate` and cleared by every other write to `currentSegmentText` —
    /// a dedupe, a carried remainder or a reset all leave the text no longer describable by these
    /// chunks. `chunksMatching(_:)` re-checks that anyway before the pauses are used, because a
    /// pause keyed to the wrong join would end a sentence in the middle of one.
    private var currentSegmentChunks: [DeterministicPolisher.Chunk] = []

    private func makeEditors() {
        let entries = DictionaryManager.shared.entries
        // The per-utterance pass does not close the last sentence: its text ends where the VAD cut,
        // and only the silence carried by the *next* chunk says whether the speaker finished there.
        // The card pass below has that silence and makes the call.
        // No model on the per-utterance editor, and explicitly rather than by omission. It runs on
        // the main actor at the live tail's cadence — several times a second — through the
        // synchronous `polish`, which ignores the model anyway; passing nil says that is intended
        // and not an oversight that a later `await` would quietly turn into a stutter.
        utteranceEditor = DeterministicPolisher.forTranscript(dictionaryEntries: entries,
                                                              formatsLists: false,
                                                              terminatesUtteranceEnd: false,
                                                              editor: nil)
        // The card editor carries the model. Only `applyEditor` — the whole-transcript pass at the
        // end of a meeting, already off the main actor — invokes the async form that consults it;
        // the per-card `polishCard` calls the synchronous one and is unaffected.
        cardEditor = DeterministicPolisher.forTranscript(dictionaryEntries: entries,
                                                         formatsLists: true)
    }

    /// Mid-stream pass: every utterance as it arrives, and the live tail.
    ///
    /// The broader editor remains behind `PolishFeatureFlags` while it is experimental. The live
    /// casing repair is always on: it fixes a decoder display artifact and changes no wording.
    private func polishUtterance(_ text: String) -> String {
        if utteranceEditor == nil { makeEditors() }
        // Runs on the main actor for every live update, so the work is bounded to the recent window: a tail
        // that keeps growing (languages flipping, nothing committing) once pinned the main thread at 100%
        // for fifty minutes. Older text passes through untouched — see `LivePreviewWindow`.
        return LivePreviewWindow.apply(to: text) { window in
            let polished: String
            if PolishFeatureFlags.isFastPolishEnabled, let editor = utteranceEditor {
                polished = editor.polish(text: window).text
            } else {
                // Preview casing is a display repair, not the optional full polish feature. Meetings
                // with Fast Polish disabled must not keep the decoder's random interior capitals.
                polished = MidSentenceCaseNormalizer.normalize(
                    text: window,
                    protectedWords: utteranceEditor?.casingProtectedWords ?? [])
            }
            // An empty render would mean the editor deleted an entire utterance — it has no rule that
            // can, but dropping speech is the one failure worth a guard rather than a test.
            return polished.isEmpty ? window : polished
        }
    }

    /// Authoritative pass: once per card, at the endpoint, with list reflow on.
    ///
    /// This is the pass that gets the pauses. A card is several VAD chunks joined, and the gaps
    /// between them are where the speaker stopped — the only sentence-boundary evidence that
    /// survives a backend with no per-word timings at all.
    private func polishCard(_ text: String) -> String {
        guard PolishFeatureFlags.isFastPolishEnabled else { return text }
        if cardEditor == nil { makeEditors() }
        guard let editor = cardEditor else { return text }
        guard let chunks = chunksMatching(text) else { return Self.polishCard(text, with: editor) }
        let polished = editor.polish(chunks: chunks).text
        return polished.isEmpty ? text : polished
    }

    /// The open card's chunks, but only when they still join to exactly `text`.
    ///
    /// A card is often committed as a *prefix* of the open text — `closeSegment` carries a trailing
    /// incomplete sentence forward — and the dedupe path rewrites the text outright. Both leave the
    /// chunk list describing something else, so this declines rather than guessing, and the card is
    /// polished from the string with no acoustic signal. Losing the signal is a smaller error than
    /// applying it to the wrong join.
    private func chunksMatching(_ text: String) -> [DeterministicPolisher.Chunk]? {
        guard currentSegmentChunks.count > 1 else { return nil }
        let joined = currentSegmentChunks.map(\.text).joined(separator: " ")
        guard Self.whitespaceCollapsed(joined) == Self.whitespaceCollapsed(text) else { return nil }
        return currentSegmentChunks
    }

    private static func whitespaceCollapsed(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The card pass with the editor handed in, so it can run off the main actor.
    ///
    /// Same rule as `polishUtterance`: an empty render would mean the editor deleted a whole
    /// card, which it has no rule that can, but dropping speech is worth a guard.
    private nonisolated static func polishCard(_ text: String,
                                               with editor: DeterministicPolisher) -> String {
        let polished = editor.polish(text: text).text
        return polished.isEmpty ? text : polished
    }

    /// The batch card pass.
    ///
    /// `@concurrent` is the load-bearing isolation annotation here, not `nonisolated`. Under
    /// `SWIFT_APPROACHABLE_CONCURRENCY = YES`, a `nonisolated async` function is
    /// `nonisolated(nonsending)` — it inherits the caller's executor. `@concurrent` overrides
    /// that and forces execution onto the cooperative thread pool regardless of the call site.
    /// `DeterministicPolisher` is `nonisolated struct`, so `await editor.polish(text:context:)`
    /// also stays on the cooperative pool rather than hopping back to the main actor.
    /// See `ModelWorkQueue.offCallerExecutor` (ModelWorkQueue.swift:188) for the same pattern.
    @concurrent
    nonisolated static func polishAll(_ segments: [MeetingSegment],
                                              with editor: DeterministicPolisher,
                                              context: EditContext) async
        -> (segments: [MeetingSegment], rewritten: Int) {
        // `pthread_main_np` rather than `Thread.isMainThread`, which is unavailable in async code.
        if pthread_main_np() != 0 {
            Logger.error("Meeting editor: polishAll entered on the main thread — isolation inheritance is back",
                         subsystem: .transcription)
        }
        var working = segments
        var rewritten = 0
        for index in working.indices {
            if Task.isCancelled { break }
            // The same polish model serves dictation's Fast Polish; a meeting's hundreds of
            // cards wait while the user's one dictation goes first.
            await ForegroundGate.shared.waitWhileRaisedAsync("meeting-editor")
            let original = working[index].text
            let result = await editor.polish(text: original, context: context)
            let polished = result.text.isEmpty ? original : result.text
            guard polished != original else { continue }
            if working[index].rawText == nil { working[index].rawText = original }
            working[index].text = polished
            rewritten += 1
        }
        return (working, rewritten)
    }

    // MARK: - Start

    func startRecording(title: String, surface: MeetingLiveSurface,
                        sourceBundleID: String? = nil, sourceAppName: String? = nil) async {
        // Meetings are a Pro feature; every entry point (menu, detected call, calendar reminder) lands here.
        guard ProAccess.allows(.meetings) else {
            AppState.shared.errorMessage = ProAccess.lockedMessage(for: .meetings)
            return
        }
        guard AppState.shared.allowCaptureDuringAudioSetup() else { return }
        guard !isRecording, !isStarting else { return }
        // Every entry point lands here, so the one-time acknowledgment cannot be skipped.
        guard await MeetingConsentPrompt.ensureConsent() else { return }
        isStarting = true
        AppState.shared.pendingMeetingStarts += 1
        defer { isStarting = false; AppState.shared.pendingMeetingStarts -= 1 }

        // A dictation in progress goes first: the meeting starts the moment its text is typed.
        // Starting now would create the record, show it recording, and then be refused the
        // recorder (`startMeetingRecording` requires `.idle`) — a meeting that records nothing.
        guard await AppState.shared.waitForDictationToFinish() else {
            AppState.shared.errorMessage = "Couldn't start the meeting — a dictation is still running."
            return
        }

        #if canImport(FluidAudio)
        // Force Nemotron before anything is created — a failure here must leave no
        // half-started meeting behind. AppState surfaces the reason via errorMessage.
        guard await AppState.shared.prepareMeetingASRBridge() else { return }
        guard AppState.shared.allowCaptureDuringAudioSetup() else { return }
        guard !isRecording else { return }   // re-check: the await above yielded
        #endif

        // Increment before any await — invalidates stale onChunkCompleted closures
        // that captured the previous generation and may still be in-flight.
        chunkGeneration += 1

        // Clear ALL stale state immediately — before any await so no old data
        // leaks into the view during the async CoreData round-trip.
        silenceFlushTask?.cancel()
        silenceFlushTask = nil
        discardRequested = false
        isPausedForDictation = false
        meetingID = nil
        segments = []
        notes = []
        livePreviewText = ""
        currentSegmentText = ""
        currentSegmentChunks = []
        currentSegmentStartTimestamp = 0
        lastChunkEndTimestamp = 0
        elapsedSeconds = 0
        currentSpeakerIndex = 0
        currentSpeakerName = "Speaker 1"
        liveSpeakerIndex = 0
        liveSpeakerName = "Speaker 1"
        hasSpeakerSignal = false
        speakerNames = [:]
        participants = []
        sourceActivity = nil
        userNamedSpeakers = []
        lastAutomaticNamingAt = -.infinity
        self.sourceBundleID = sourceBundleID
        self.sourceAppName = sourceAppName
        callAudioNote = nil
        makeEditors()

        let language = AppState.shared.selectedLanguage.rawValue
        let model = AppState.shared.selectedModel.rawValue

        let id = await MeetingManager.shared.beginSession(
            title: title,
            language: language,
            modelUsed: model,
            sourceBundleID: sourceBundleID,
            sourceAppName: sourceAppName
        )

        // Set live state last — meetingID triggers onChange in MeetingStudioView.
        // segments is already [] so no flash of old data when view switches.
        meetingID = id
        isRecording = true
        recordingStartDate = Date()

        startElapsedTimer()
        AppState.shared.startMeetingRecording(session: self, surface: surface)
    }

    func stopRecording() async {
        guard isRecording, let id = meetingID else { return }
        isRecording = false
        silenceFlushTask?.cancel()
        silenceFlushTask = nil
        stopElapsedTimer()

        // Capture before stopMeetingRecording() tears down the watcher.
        let silenceWatcherSpeechDetected = AppState.shared.meetingSilenceWatcher.speechDetected

        AppState.shared.stopMeetingRecording()

        // Show the processing indicator from the instant the LIVE badge goes away, so the
        // transition never reads as "the app stopped doing anything".
        MeetingManager.shared.setProcessing(.finalizing, for: id)

        // Flush any remaining accumulated + live text as the final segment.
        let tail = [currentSegmentText, livePreviewText]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if !tail.isEmpty {
            currentSegmentText = tail
            currentSegmentChunks = []
            // elapsedSeconds is the wall-clock display counter; lastChunkEndTimestamp is the
            // audio clock. Take the later so the final card reaches the end of the recording
            // whichever one is ahead.
            closeSegment(endTimestamp: max(lastChunkEndTimestamp, elapsedSeconds), policy: .commitAll)
        }
        currentSegmentText = ""
        currentSegmentChunks = []
        livePreviewText = ""

        // Pending sidecar fully handled by the final flush above — clear for safety.
        MeetingPendingStore.clear(meetingID: id)

        // Move the session audio file from Sessions/ into Meetings/ so MeetingRecord.resolvedAudioURL finds it.
        let audioFileName = AppState.shared.meetingAudioFileURL
        var audioURL: URL?
        if let filename = audioFileName {
            audioURL = moveAudioToMeetingsDirectory(filename: filename)
        }

        let capturedAudioURL = audioURL

        await MeetingManager.shared.finalizeSession(
            meetingID: id,
            duration: elapsedSeconds,
            audioFileURL: audioFileName
        )

        // Read now, not inside the tail Task: the recorder resets this on the next
        // `startRecording()`, and the Task can still be waiting up to 12 s from here.
        let capturedAnyAudio = AppState.shared.audioRecorder?.hasEverReceivedNonSilentAudio ?? true

        // Await the final tail chunk before handing off to the queue. The tail arrives
        // asynchronously after stopRecording() returns; MeetingJobQueue owns everything after.
        // [weak self] because awaitTailDelivery checks `activeMeetingSession === self` — if
        // this session is destroyed before the tail lands, a `.finalizing` sidecar from a
        // previous run will already be on disk and restore() will pick it up on relaunch.
        Task { [weak self, capturedAudioURL, silenceWatcherSpeechDetected, capturedAnyAudio] in
            await self?.awaitTailDelivery()
            guard let self else { return }

            self.refreshAutomaticSpeakerNames(force: true)
            // Cards stored before a voice was named still carry "Speaker N" on disk.
            for (index, name) in self.speakerNames.sorted(by: { $0.key < $1.key }) {
                await MeetingManager.shared.renameSpeaker(meetingID: id, speakerIndex: index, newName: name)
            }
            let finalSegments = self.segments
            let transcript = finalSegments.map { $0.text }.joined(separator: " ")
            Logger.info("Meeting session stop: segments=\(finalSegments.count), transcript=\(transcript.count) chars", subsystem: .transcription)

            guard !transcript.isEmpty else {
                // No audio ever arrived — the input was dead, not the room. Mark the row before
                // any discard decision so even a short failed recording that survives the
                // policy below is labelled honestly rather than filed as an empty meeting.
                if !capturedAnyAudio {
                    await MeetingManager.shared.markCaptureFailed(meetingID: id)
                }

                // Silent discard: short recording with no words and no confirmed speech.
                let discardRequested = self.discardRequested
                self.discardRequested = false
                if MeetingSilencePolicy.shouldDiscard(
                    elapsed: self.elapsedSeconds,
                    hasTranscript: false,
                    hasNotes: !self.notes.isEmpty,
                    speechDetected: silenceWatcherSpeechDetected,
                    requested: discardRequested
                ) {
                    if discardRequested { AppState.shared.noteEmptyMeetingDiscarded() }
                    Logger.info("Meeting discarded: \(String(format: "%.1f", self.elapsedSeconds))s, no speech detected",
                                subsystem: .app)
                    MeetingManager.shared.setProcessing(nil, for: id)
                    self.meetingID = nil
                    await MeetingManager.shared.deleteMeeting(meetingID: id)
                    return
                }

                if finalSegments.isEmpty && self.elapsedSeconds < 2 {
                    Logger.debug("Meeting session stop: nothing recorded — overview skipped", subsystem: .transcription)
                } else {
                    Logger.warning("Meeting session stop: transcript empty — overview skipped (did chunks arrive?)", subsystem: .transcription)
                }
                MeetingManager.shared.setProcessing(nil, for: id)
                return
            }

            MeetingJobQueue.shared.enqueue(
                meetingID: id,
                segments: finalSegments,
                audioURL: capturedAudioURL
            )
        }

        // Clear transient live state — segments kept for post-recording display via CoreData.
        // meetingID is intentionally NOT cleared here. The tail transcription from
        // StreamingTranscriber arrives asynchronously after finalizeSession completes, and
        // onNewChunk guards on `meetingID != nil`. Clearing it here would drop the tail chunk.
        // The next startRecording() call resets meetingID before the CoreData round-trip.
        currentSegmentText = ""
        currentSegmentChunks = []
        livePreviewText = ""
    }

    /// Waits until the backend's final chunk has landed **and** reached CoreData.
    ///
    /// `stopRecording()` returns while `AppState.stopInAppRecording()`'s Task is still draining:
    /// the tail arrives afterwards through `onNewChunk` / `onAttributedText` and appends one
    /// more card. `AppState` nils `activeMeetingSession` immediately after `stopAsync()` and the
    /// diarizer's `finish()` have returned, precisely so that assignment can be read as "the
    /// tail has been delivered". Then drain `pendingPersistence` — `MeetingTranscriptRefiner`
    /// re-reads the record from CoreData, and would otherwise rewrite the whole `segmentsJSON`
    /// blob from a copy that predates the tail row.
    ///
    /// Bounded because `stopInAppRecording` already caps `stopAsync()` at 10s. The ceiling only
    /// expires when its `guard case .recording` bailed out and the nil-assignment never ran, so
    /// reaching it is worth a warning rather than a silent extra wait.
    private func awaitTailDelivery() async {
        let deadline = Date().addingTimeInterval(12)
        while AppState.shared.activeMeetingSession === self {
            guard Date() < deadline else {
                // Reaching the ceiling means `stopInAppRecording()` bailed out before nilling
                // `activeMeetingSession` — on 2026-09-14 that left the session, both queue
                // gates and `isMeetingStopInFlight` up for the life of the process. Warning
                // about it is not enough: force the teardown the stop path owed us.
                Logger.warning("Meeting session stop: tail delivery timed out — forcing teardown", subsystem: .transcription)
                AppState.shared.forceReleaseStrandedMeetingSession(self, reason: "tail delivery timeout")
                break
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        await pendingPersistence?.value
    }

    /// Swap in the polished transcript.
    ///
    /// `MeetingDetailView` renders `session.segments` until the persisted copy has caught up
    /// with it, so without this the live→persisted handoff would keep showing the raw text
    /// until the next detail refresh. Guarded on the meeting ID: a run that finishes after the
    /// user started recording something else must not overwrite the new session's segments.
    func applyRefined(_ refined: [MeetingSegment], meetingID id: UUID) {
        guard meetingID == id, !isRecording, !refined.isEmpty else { return }
        segments = refined
    }

    /// Runs the card editor over a re-transcribed transcript, persisting and broadcasting the
    /// result the way the refiner broadcasts its own.
    ///
    /// The write-back is not optional bookkeeping. `MeetingTranscriptRefiner` has already stored
    /// its output and posted `.meetingSegmentsDidRefine`, and `MeetingDetailView` renders what
    /// that notification carried — leaving the polish in memory only would show the unpolished
    /// copy in the detail view and persist it as the transcript of record.
    ///
    /// `rawText` follows the refiner's convention: filled with the pre-edit text only if nothing
    /// has claimed it yet, so the Polished/Original toggle keeps showing the true raw ASR rather
    /// than an intermediate.
    ///
    /// The polish itself runs **off** the main actor. `polishAll` is `@concurrent` — that is
    /// the load-bearing annotation, not `Sendable`. Under `SWIFT_APPROACHABLE_CONCURRENCY = YES`,
    /// a `nonisolated async` function is `nonisolated(nonsending)` and inherits the caller's
    /// executor; `@concurrent` overrides that and forces the cooperative thread pool. The `await`
    /// here suspends this `@MainActor` function while `polishAll` (and every `DeterministicPolisher`
    /// async method it calls) runs off-main, then resumes on the main actor for the write-back.
    /// The live per-utterance path stays on the main actor deliberately — see `livePreviewText`.
    private func applyEditor(to segments: [MeetingSegment], meetingID id: UUID) async -> [MeetingSegment] {
        guard PolishFeatureFlags.isFastPolishEnabled else { return segments }
        if cardEditor == nil { makeEditors() }
        guard let editor = cardEditor else { return segments }

        let selected = AppState.shared.selectedLanguage
        let context = EditContext(language: selected == .auto ? nil : selected,
                                  pass: .authoritative)

        let outcome = await Self.polishAll(segments, with: editor, context: context)

        let working = outcome.segments
        let rewritten = outcome.rewritten
        guard rewritten > 0 else { return segments }

        await MeetingManager.shared.updateSegments(meetingID: id, segments: working)
        NotificationCenter.default.post(
            name: .meetingSegmentsDidRefine, object: id, userInfo: ["segments": working]
        )
        Logger.info("Meeting editor: \(rewritten)/\(working.count) refined segment(s) polished",
                    subsystem: .transcription)
        return working
    }

    func cancelRecording() async {
        guard isRecording, let id = meetingID else { return }
        isRecording = false
        silenceFlushTask?.cancel()
        silenceFlushTask = nil
        stopElapsedTimer()
        livePreviewText = ""
        currentSegmentText = ""
        currentSegmentChunks = []
        currentSegmentStartTimestamp = 0
        lastChunkEndTimestamp = 0
        currentSpeakerIndex = 0
        currentSpeakerName = "Speaker 1"
        liveSpeakerIndex = 0
        liveSpeakerName = "Speaker 1"
        hasSpeakerSignal = false
        speakerNames = [:]
        MeetingPendingStore.clear(meetingID: id)
        meetingID = nil
        segments = []
        AppState.shared.stopMeetingRecording()
        await MeetingManager.shared.discardSession(meetingID: id)
    }

    /// Tear down a meeting whose recording never actually ran — a failed audio start, or a
    /// watchdog force-idle.
    ///
    /// Deliberately not `cancelRecording()`, which is the user's explicit discard and routes
    /// through `AppState.stopMeetingRecording()`. There is no stop to perform here, and that
    /// path latches `isMeetingStopInFlight = true` with no `stopInAppRecording()` behind it to
    /// clear it — the next dictation would then route its chunks as a meeting tail.
    ///
    /// The CoreData row `beginSession` created moments ago is still `isInProgress`. Left as it
    /// is, it returns on the next launch as "crash recovery: finalizing 1 interrupted session".
    /// So it is discarded when it holds nothing at all — the failed-start case, where no audio
    /// was ever captured — and otherwise finalized. Never deleted with content in it.
    /// The app is quitting mid-meeting: keep every word not yet in a card — the open paragraph
    /// and the live tail — where crash recovery reads it. The next launch finalizes the meeting,
    /// moves its recording and queues its refine, polish and overview
    /// (`MeetingManager.recoverCrashedSessions`).
    func preserveForQuit() {
        guard isRecording, let id = meetingID else { return }
        let text = [currentSegmentText, livePreviewText]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if !text.isEmpty {
            MeetingPendingStore.save(meetingID: id, text: text, startTimestamp: currentSegmentStartTimestamp)
        }
        Logger.info("Quit during a meeting — kept \(segments.count) card(s) and \(text.count) chars of live text; it is finished and processed at next launch",
                    subsystem: .app)
    }

    /// Something was said: cards, an open paragraph or live text. A meeting like this is never
    /// abandoned — whatever stops it ends it through `stopRecording()`.
    var hasCapturedContent: Bool {
        !segments.isEmpty
            || !currentSegmentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !livePreviewText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func abandonRecording() async {
        guard isRecording || meetingID != nil else { return }

        let id = meetingID
        let hadContent = !segments.isEmpty
            || !currentSegmentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        isRecording = false
        silenceFlushTask?.cancel()
        silenceFlushTask = nil
        stopElapsedTimer()
        livePreviewText = ""
        currentSegmentText = ""
        currentSegmentChunks = []
        currentSegmentStartTimestamp = 0
        lastChunkEndTimestamp = 0
        currentSpeakerIndex = 0
        currentSpeakerName = "Speaker 1"
        liveSpeakerIndex = 0
        liveSpeakerName = "Speaker 1"
        hasSpeakerSignal = false
        speakerNames = [:]

        guard let id else { return }
        MeetingPendingStore.clear(meetingID: id)
        MeetingManager.shared.setProcessing(nil, for: id)

        if hadContent {
            // The recording is kept with the meeting whatever ended it.
            let audioName = AppState.shared.meetingAudioFileURL
                ?? AppState.shared.audioRecorder?.sessionAudioURL?.lastPathComponent
            if let audioName { MeetingManager.adoptSessionAudio(fileName: audioName) }
            await MeetingManager.shared.finalizeSession(
                meetingID: id,
                duration: elapsedSeconds,
                audioFileURL: audioName
            )
        } else {
            meetingID = nil
            segments = []
            await MeetingManager.shared.discardSession(meetingID: id)
        }
    }

    // MARK: - Chunk callback (called from AppState)

    /// `start`/`end` are seconds on the **audio clock** (samples received / sample rate),
    /// so they line up with the recorded `.m4a` used for playback and are unaffected by
    /// inference latency.
    func onNewChunk(text: String, start: Double, end: Double) {
        // whisper.cpp emits one chunk per voiced VAD segment, so chunk *arrival* really does
        // track speech — the idle timer is a valid pause signal on this path.
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            AppState.shared.meetingSilenceWatcher.noteSpeech()
        }
        accumulate(text: text, start: start, end: end, idleFlushTracksSpeech: true)
    }

    /// Nemotron ASR + Nemotron-3 Diarization path: `text` is already attributed to a speaker.
    ///
    /// A speaker change closes the current paragraph at the boundary — that is what turns
    /// the transcript into per-turn cards instead of one wall of text.
    func onAttributedText(text: String, speakerIndex: Int, startTimestamp: Double, endTimestamp: Double) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, meetingID != nil else { return }
        AppState.shared.meetingSilenceWatcher.noteSpeech()

        applySpeaker(speakerIndex)

        // No idle flush here: on this path text arrival is gated by the diarizer, not by
        // speech. See `accumulate(idleFlushTracksSpeech:)`.
        accumulate(text: trimmed, start: startTimestamp, end: endTimestamp, idleFlushTracksSpeech: false)
    }

    /// Moves the open card to `speakerIndex`, closing it first when it is big enough to defend its
    /// own label.
    private func applySpeaker(_ speakerIndex: Int) {
        if speakerIndex != currentSpeakerIndex {
            // Close at the last voiced sample of the previous turn, not at this turn's start —
            // a pause between speakers belongs to neither card.
            let boundary = max(lastChunkEndTimestamp, currentSegmentStartTimestamp)
            if isSubstantial(currentSegmentText, from: currentSegmentStartTimestamp, to: boundary) {
                silenceFlushTask?.cancel()
                silenceFlushTask = nil
                // `.commitAll`: a different person is talking now, so no remainder may carry.
                closeSegment(endTimestamp: boundary, policy: .commitAll)
                paragraphSegmenter.startTurn()
            }
            // Otherwise the open card is too small to defend its own label, so a change here is
            // likelier a diarizer wobble than a turn — and committing would leave a two-word
            // orphan mid-sentence, the exact outcome the gap rule already declines to cause.
            // Falling through re-labels the open card instead: the newest attribution is at
            // least as good as whatever produced a sub-floor card, and a genuine one-word
            // interjection gets absorbed rather than mislabelling everything said after it.
            // This was the last unguarded break in the file — see `SegmentBreakPolicy`.
            currentSpeakerIndex = speakerIndex
            currentSpeakerName = speakerName(for: speakerIndex)
        }
        // Attributed text is stronger evidence than a tentative segment — realign the
        // live label so the bubble can't sit on a speaker the transcript disagrees with.
        liveSpeakerIndex = speakerIndex
        liveSpeakerName = currentSpeakerName
        hasSpeakerSignal = true
    }

    /// Settled words with real audio times (Apple dictation), already attributed.
    ///
    /// Paragraphs break where `LiveParagraphSegmenter` says — on the pauses between words, with
    /// punctuation, continuation words and length as weak evidence — instead of the arrival-gap
    /// rule and the 30 s cap. A speaker turn is still one card; a paragraph is one segment.
    func onAttributedWords(_ words: [TimedWord], speakerIndex: Int) {
        guard !words.isEmpty, meetingID != nil else { return }
        AppState.shared.meetingSilenceWatcher.noteSpeech()
        timedParagraphs = true
        applySpeaker(speakerIndex)

        var group: [TimedWord] = []
        func flush() {
            guard let first = group.first, let last = group.last else { return }
            let text = group.map(\.text).joined(separator: " ")
            let start = first.start ?? lastChunkEndTimestamp
            accumulate(text: text, start: start, end: last.end ?? start,
                       idleFlushTracksSpeech: false, engineParagraphs: true)
            group = []
        }
        for word in words {
            if paragraphSegmenter.breaksBefore(word) {
                flush()
                silenceFlushTask?.cancel()
                silenceFlushTask = nil
                closeSegment(endTimestamp: lastChunkEndTimestamp, policy: .commitAll)
            }
            group.append(word)
        }
        flush()
    }

    private var paragraphSegmenter = LiveParagraphSegmenter()
    /// True once the timed path has delivered words: the segmenter owns paragraph length, so the
    /// 30 s cap (made for backends with no timing) steps aside for a 90 s safety net.
    private var timedParagraphs = false
    private var segmentCap: Double { timedParagraphs ? 90 : maxSegmentDuration }

    /// Shared accumulation used by both the whisper VAD-chunk path and the attributed
    /// Nemotron path. Kept in one place so the two can't drift on flush rules.
    ///
    /// - Parameter idleFlushTracksSpeech: whether a gap in *arrival* is evidence that the
    ///   speaker stopped. True for whisper VAD chunks. **False for the attributed path**:
    ///   `MeetingSpeakerCoordinator` withholds text until the diarizer's finalized timeline
    ///   covers it, and the diarizer only finalizes a turn when it *closes* — so during an
    ///   unbroken monologue text arrives in bursts at every micro-breath. Treating those
    ///   arrival gaps as pauses chopped a 48s continuous recording into seven cards.
    private func accumulate(text: String, start: Double, end: Double, idleFlushTracksSpeech: Bool,
                            engineParagraphs: Bool = false) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Guard on meetingID rather than isRecording so the tail chunk delivered
        // after isRecording=false (during stop drain) still accumulates.
        guard !trimmed.isEmpty, meetingID != nil else { return }

        // The editor, per utterance, on arrival — the same `DeterministicPolisher` call dictation
        // makes at its VAD endpoint in `AppState.applyLLMPostProcessing`, with the same dictionary
        // behind it. Running it here rather than at stop is what keeps the end-of-meeting critical
        // path down to the last utterance plus artifact synthesis, and it means the card text, the
        // crash sidecar and the tail-overlap dedupe all describe the same spelling of the words.
        //
        // Per utterance is deliberately not the whole story: two chunks polished separately can
        // still leave a duplicate or a filler straddling the join. `polishCard` catches that when
        // the paragraph closes.
        let utterance = polishUtterance(trimmed)

        // On the coordinator path `livePreviewText` is owned by `onPendingTail` — the
        // coordinator republishes the correct tail immediately after this attribution lands.
        // Clearing here creates a one-task race that can strand the bubble blank.
        if !coordinatorOwnsTail {
            livePreviewText = ""
        }

        // Clamp: an out-of-order or overlapping span would otherwise produce a segment
        // that runs backwards on the timeline.
        let chunkStart = max(0, start)
        let chunkEnd = max(chunkStart, end)

        if currentSegmentText.isEmpty {
            currentSegmentStartTimestamp = chunkStart
        } else if !engineParagraphs, chunkStart - lastChunkEndTimestamp >= silenceSplitGap {
            // The speaker paused — or the diarizer's finalized timeline has a hole, which is
            // the same thing on the audio clock. `.softBreak` makes the text arbitrate.
            closeSegment(endTimestamp: lastChunkEndTimestamp, policy: .softBreak)
            // A declined break, or one that carried a remainder forward, leaves the paragraph
            // open — only restart the clock when the card actually closed empty.
            if currentSegmentText.isEmpty { currentSegmentStartTimestamp = chunkStart }
        }

        currentSegmentText += currentSegmentText.isEmpty ? utterance : " " + utterance
        currentSegmentChunks.append(DeterministicPolisher.Chunk(text: utterance,
                                                                start: chunkStart,
                                                                end: chunkEnd))
        lastChunkEndTimestamp = chunkEnd

        // Persist accumulated text so it survives a crash before the next flush.
        if let id = meetingID {
            MeetingPendingStore.save(meetingID: id, text: currentSegmentText, startTimestamp: currentSegmentStartTimestamp)
        }

        // Late tail arriving during the stop drain — nothing will flush it later.
        // stopRecording() already committed livePreviewText, which usually holds these
        // same words, so drop whatever overlaps before adding a card.
        guard isRecording else {
            drainTailChunk(endTimestamp: chunkEnd)
            return
        }

        if chunkEnd - currentSegmentStartTimestamp >= segmentCap {
            silenceFlushTask?.cancel()
            silenceFlushTask = nil
            closeSegment(endTimestamp: chunkEnd, policy: .capBreak)
            paragraphSegmenter.startTurn()
        } else if idleFlushTracksSpeech {
            // Reset silence timer: if no new chunk arrives within 2.5s, flush the
            // current paragraph. The gap check above only fires once the *next* chunk
            // lands, so this is what closes the card during a long pause.
            scheduleSilenceFlush()
        } else {
            // Attributed path: the card stays open until a real audio-clock gap arrives with
            // the next item, the 30s cap trips, or the speaker changes. Nothing is lost while
            // it is open — the live bubble renders `currentSegmentText`, and every accumulate
            // writes it to MeetingPendingStore for crash recovery.
            silenceFlushTask?.cancel()
            silenceFlushTask = nil
        }
    }

    private func scheduleSilenceFlush() {
        silenceFlushTask?.cancel()
        guard isRecording else { return }
        silenceFlushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            guard let self, self.isRecording, !self.currentSegmentText.isEmpty else { return }
            self.closeSegment(endTimestamp: self.lastChunkEndTimestamp, policy: .softBreak)
        }
    }

    private func drainTailChunk(endTimestamp: Double) {
        guard let id = meetingID else { return }
        let previous = segments.last?.text ?? ""
        let unique = previous.isEmpty
            ? currentSegmentText
            : VADSegmenter.deduplicateOverlap(previousText: previous, newText: currentSegmentText)
        let deduped = unique.trimmingCharacters(in: .whitespacesAndNewlines)
        // Only the dedupe invalidates the chunks, and it usually removes nothing. Clearing
        // unconditionally would cost the tail card its pauses on every meeting.
        if deduped != currentSegmentText { currentSegmentChunks = [] }
        currentSegmentText = deduped
        guard !currentSegmentText.isEmpty else {
            MeetingPendingStore.clear(meetingID: id)
            return
        }
        // Nothing follows the tail, so there is nowhere for a remainder to be carried to.
        closeSegment(endTimestamp: endTimestamp, policy: .commitAll)
    }

    // MARK: - Segment flushing

    /// How much a proposed paragraph boundary may be trusted, and therefore how hard the
    /// close tries to land it on a sentence end.
    ///
    /// A break derived from *arrival* timing is a hypothesis, not a fact: the gap rule cannot
    /// tell real silence from a hole in the diarizer's finalized timeline, which
    /// `MeetingSpeakerCoordinator.voicedRuns` reports verbatim and `emit()` then apportions
    /// words across. That is how a single sentence got cut into a 7-word orphan card and a
    /// continuation. The text is the only signal that survives both backends, so a soft break
    /// has to prove itself against it.
    private enum SegmentBreakPolicy {
        /// Gap rule and idle timer. Breaks only at a sentence end that clears both size
        /// floors; otherwise leaves the card open.
        case softBreak
        /// The 30s cap. Must produce a card, but carries a trailing incomplete sentence
        /// forward when the complete part stands on its own.
        case capBreak
        /// Speaker change, stop, tail drain. Commits everything as-is — no carry, no floors.
        case commitAll
    }

    private func closeSegment(endTimestamp: Double, policy: SegmentBreakPolicy) {
        let text = currentSegmentText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        let start = currentSegmentStartTimestamp
        let end = max(endTimestamp, start)

        if policy != .commitAll, let split = Self.splitAtLastSentenceEnd(text) {
            // Same character-share arithmetic `splitByDuration` uses: with no word-level
            // timings, a prefix holding 60% of the characters gets 60% of the span.
            let cut = split.remainder.isEmpty
                ? end
                : start + (end - start) * Double(split.complete.count) / Double(text.count)
            if isSubstantial(split.complete, from: start, to: cut) {
                commitSegment(text: split.complete, start: start, end: cut,
                              carrying: split.remainder, from: cut)
                return
            }
        }

        // No honest cut available. A soft break declines rather than forcing one; the cap
        // and the hard breaks have to commit regardless.
        guard policy != .softBreak else { return }
        commitSegment(text: text, start: start, end: end, carrying: nil, from: end)
    }

    /// Whether a span earns its own card. A two-second, seven-word fragment is noise — it
    /// belongs to the paragraph around it, not beside it.
    private func isSubstantial(_ text: String, from start: Double, to end: Double) -> Bool {
        guard end - start >= minSegmentDuration else { return false }
        return text.split(separator: " ", omittingEmptySubsequences: true).count >= minSegmentWords
    }

    /// Commits `text` as one or more cards and rolls the open paragraph forward.
    ///
    /// `remainder` is the trailing incomplete sentence a break chose not to cut through. It
    /// becomes the new open card starting at `remainderStart`, and is **re-saved** to
    /// `MeetingPendingStore` rather than cleared — an uncommitted remainder is exactly the
    /// text a crash would otherwise lose.
    private func commitSegment(text: String, start: Double, end: Double,
                               carrying remainder: String?, from remainderStart: Double) {
        guard let id = meetingID else { return }

        // Authoritative pass. A card is a meeting's endpoint: the paragraph is complete, nothing
        // else will be appended to it, and it is the first point where an enumeration spread over
        // several chunks is whole. Idempotent over the per-utterance pass — the same edits are
        // simply not proposed a second time — so the only new work it does is the cross-chunk
        // duplicate and the list reflow.
        //
        // Before the split, not after: `splitByDuration` apportions the span by character share,
        // and pieces cut from unpolished text would carry timings computed from characters the
        // card no longer contains.
        let polished = polishCard(text)
        let pieces = Self.splitByDuration(text: polished, start: start, end: end, cap: segmentCap)
        let newSegments = pieces.map {
            MeetingSegment(
                timestamp: $0.start,
                endTimestamp: $0.end,
                text: $0.text,
                speakerName: speakerName(for: currentSpeakerIndex),
                speakerIndex: currentSpeakerIndex
            )
        }
        segments.append(contentsOf: newSegments)
        refreshAutomaticSpeakerNames(force: false)

        let carried = (remainder ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        currentSegmentText = carried
        currentSegmentChunks = []
        currentSegmentStartTimestamp = carried.isEmpty ? end : remainderStart
        lastChunkEndTimestamp = max(lastChunkEndTimestamp, end)
        // Committed text is in CoreData; the sidecar now holds only what is still open
        // (empty text clears the file). This runs before the Task so no new chunk's save
        // can race with a stale write.
        MeetingPendingStore.save(meetingID: id, text: carried, startTimestamp: currentSegmentStartTimestamp)
        let duration = max(end, elapsedSeconds)
        let previous = pendingPersistence
        pendingPersistence = Task {
            await previous?.value
            for segment in newSegments {
                await MeetingManager.shared.appendSegment(
                    meetingID: id,
                    segment: segment,
                    duration: duration
                )
            }
        }
    }

    // MARK: - Duration-bounded splitting

    /// Splits an over-long span into pieces of at most `cap` seconds.
    ///
    /// Chunk cadence is a property of the backend, not of the speech: the whisper.cpp VAD
    /// path emits a chunk per voiced segment, WhisperKit commits roughly every six seconds,
    /// and Nemotron hands back the entire meeting in one blob at stop. Enforcing the cap only
    /// at chunk arrival would leave that last case as one unreadable card.
    ///
    /// Without word-level timings the only honest mapping is proportional — speech rate is
    /// near-constant, so a piece holding 40% of the characters gets 40% of the span. Cuts
    /// prefer sentence boundaries and fall back to words when the text is unpunctuated.
    static func splitByDuration(text: String, start: Double, end: Double, cap: Double)
        -> [(text: String, start: Double, end: Double)] {

        let whole = [(text: text, start: start, end: end)]
        let span = end - start
        guard cap > 0, span > cap else { return whole }

        let pieceCount = max(2, Int(ceil(span / cap)))
        var units = sentenceUnits(text)
        if units.count < pieceCount { units = wordUnits(text) }
        guard units.count >= 2 else { return whole }

        let totalChars = units.reduce(0) { $0 + $1.count }
        guard totalChars > 0 else { return whole }
        let target = Double(totalChars) / Double(pieceCount)

        var groups: [String] = []
        var buffer = ""
        for unit in units {
            buffer += unit
            if groups.count < pieceCount - 1, Double(buffer.count) >= target {
                groups.append(buffer)
                buffer = ""
            }
        }
        if !buffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { groups.append(buffer) }
        guard groups.count > 1 else { return whole }

        var result: [(text: String, start: Double, end: Double)] = []
        var consumed = 0
        for (index, group) in groups.enumerated() {
            let pieceStart = start + span * Double(consumed) / Double(totalChars)
            consumed += group.count
            // Pin the last piece to `end` so rounding never leaves a gap at the tail.
            let pieceEnd = index == groups.count - 1
                ? end
                : start + span * Double(consumed) / Double(totalChars)
            let trimmed = group.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                result.append((trimmed, pieceStart, pieceEnd))
            }
        }
        return result.isEmpty ? whole : result
    }

    private static let sentenceTerminators: Set<Character> = [
        ".", "!", "?", "…", "\n", "。", "！", "？", "؟"
    ]

    /// Text broken after each sentence terminator; the terminator stays with its sentence.
    private static func sentenceUnits(_ text: String) -> [String] {
        var units: [String] = []
        var current = ""
        for character in text {
            current.append(character)
            if sentenceTerminators.contains(character) {
                units.append(current)
                current = ""
            }
        }
        if !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { units.append(current) }
        return units
    }

    /// Closing marks that belong to the sentence they follow, not to the next one.
    private static let sentenceClosers: Set<Character> = ["\"", "'", ")", "]", "”", "’", "»", "」"]

    /// Splits `text` after its last sentence end.
    ///
    /// Returns `nil` when there is no usable terminator — one unbroken run with no honest
    /// place to cut. A fully-terminated text returns an empty `remainder`.
    ///
    /// A terminator only counts when whitespace or the end of the string follows it, so the
    /// `.` in "3.5 million" or "e.g." is not mistaken for a sentence end and the number is
    /// not cut in half.
    static func splitAtLastSentenceEnd(_ text: String) -> (complete: String, remainder: String)? {
        var index = text.endIndex
        while index > text.startIndex {
            index = text.index(before: index)
            guard sentenceTerminators.contains(text[index]) else { continue }

            var cut = text.index(after: index)
            while cut < text.endIndex, sentenceClosers.contains(text[cut]) { cut = text.index(after: cut) }
            guard cut == text.endIndex || text[cut].isWhitespace else { continue }

            let complete = String(text[..<cut]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !complete.isEmpty else { return nil }
            return (complete, String(text[cut...]).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    /// Fallback for speech with no punctuation — common in raw whisper output.
    private static func wordUnits(_ text: String) -> [String] {
        text.split(separator: " ", omittingEmptySubsequences: true).map { String($0) + " " }
    }

    // MARK: - Speaker management

    private func speakerName(for index: Int) -> String {
        speakerNames[index] ?? "Speaker \(index + 1)"
    }

    /// Tentative speaker report from the diarizer. Deliberately does **not** touch
    /// `currentSpeakerIndex`: tentative segments flip around, and a flush triggered by one
    /// would fragment the transcript into cards that later turn out to be the same speaker.
    func noteLiveSpeaker(_ index: Int) {
        hasSpeakerSignal = true
        guard index != liveSpeakerIndex else { return }
        liveSpeakerIndex = index
        liveSpeakerName = speakerName(for: index)
    }

    /// Applies a rename to the **live** session copy: every segment that speaker owns, plus
    /// the label future flushes will use. Keyed by `speakerIndex` so two speakers that share
    /// a name are always updated independently.
    ///
    /// In-memory only — persistence is the caller's job (`MeetingManager.renameSpeaker`),
    /// so the CoreData write isn't issued twice.
    func updateSpeaker(speakerIndex: Int, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // Recorded so segments flushed later in this same recording inherit the new name.
        userNamedSpeakers.insert(speakerIndex)
        speakerNames[speakerIndex] = trimmed
        segments.renameSpeaker(index: speakerIndex, to: trimmed)
        if speakerIndex == currentSpeakerIndex { currentSpeakerName = trimmed }
        if speakerIndex == liveSpeakerIndex { liveSpeakerName = trimmed }
    }

    /// A rename typed by the user, applied and stored in one step. The in-memory copy changes
    /// first (the screen and every later flush use it at once), then the write waits for cards
    /// still on their way to CoreData: a card flushed under the old name just before the rename
    /// would otherwise land after it and leave one stale label in the stored meeting.
    func renameSpeaker(speakerIndex: Int, newName: String) async {
        guard let id = meetingID else { return }
        updateSpeaker(speakerIndex: speakerIndex, newName: newName)
        await pendingPersistence?.value
        await MeetingManager.shared.renameSpeaker(meetingID: id, speakerIndex: speakerIndex,
                                                  newName: newName.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Every voice heard so far with the name it carries now — committed cards plus the voice
    /// speaking at this moment, which may not have a card yet.
    var speakerRoster: [(index: Int, name: String)] {
        var seen = Set<Int>()
        var roster: [(index: Int, name: String)] = []
        for segment in segments where seen.insert(segment.speakerIndex).inserted {
            roster.append((segment.speakerIndex, segment.speakerName))
        }
        if hasSpeakerSignal, seen.insert(liveSpeakerIndex).inserted {
            roster.append((liveSpeakerIndex, liveSpeakerName))
        }
        return roster
    }

    /// Names speakers from the invite: the voice at this Mac's microphone is the user, and in a
    /// 1:1 the call's voice is the other attendee (see `SpeakerSourceAttribution`). Re-run as
    /// cards land, at most every 10 s of audio, and once more at stop; a later answer can still
    /// name a speaker the earlier ones could not. Never overrides a name the user typed.
    func refreshAutomaticSpeakerNames(force: Bool) {
        guard let activity = sourceActivity else {
            if force { Logger.info("Meeting speakers: not named — no call audio levels this meeting", subsystem: .transcription) }
            return
        }
        let now = segments.last?.endTimestamp ?? 0
        guard force || now - lastAutomaticNamingAt >= 10 else { return }
        lastAutomaticNamingAt = now
        let spans = segments.map {
            SpeakerSourceAttribution.Span(speakerIndex: $0.speakerIndex, start: $0.timestamp, end: $0.endTimestamp)
        }
        let frames = activity()
        let evidence = SpeakerSourceAttribution.evidence(spans, activity: frames)
        let callActive = SpeakerSourceAttribution.callActiveSeconds(frames)
        let sources = SpeakerSourceAttribution.classify(evidence, callActiveSeconds: callActive)
        if force {
            // Once per meeting: enough to tell from a log why a speaker was or was not named.
            let perSpeaker = evidence.sorted { $0.key < $1.key }.map { index, e in
                String(format: "S%d %.0fs call %.0f%% → %@", index + 1, e.activeSeconds, e.callShare * 100,
                       sources[index].map { $0 == .local ? "me" : "call" } ?? "?")
            }.joined(separator: ", ")
            Logger.info(String(format: "Meeting speakers: call talking %.0fs, %d on invite — ", callActive, participants.count)
                        + (perSpeaker.isEmpty ? "no speech" : perSpeaker), subsystem: .transcription)
        }
        let names = SpeakerSourceAttribution.names(
            for: sources, participants: participants,
            ownName: SpeakerSourceAttribution.ownName(participants: participants))
        for (index, name) in names.sorted(by: { $0.key < $1.key })
        where !userNamedSpeakers.contains(index) && speakerNames[index] != name {
            speakerNames[index] = name
            segments.renameSpeaker(index: index, to: name)
            if index == currentSpeakerIndex { currentSpeakerName = name }
            if index == liveSpeakerIndex { liveSpeakerName = name }
            Logger.info("Meeting speakers: Speaker \(index + 1) named \(sources[index] == .local ? "as the user" : "from the invite")",
                        subsystem: .transcription)
        }
    }

    // MARK: - Notes

    func addNote(kind: NoteKind) {
        let note = MeetingNote(kind: kind, timestamp: elapsedSeconds)
        notes.append(note)
        persistNotes()
        // A note is the user saying this meeting matters: never treat it as started by mistake.
        if isRecording { AppState.shared.meetingSilenceWatcher.noteSpeech() }
    }

    func updateNote(_ note: MeetingNote) {
        if let idx = notes.firstIndex(where: { $0.id == note.id }) {
            notes[idx] = note
        }
        persistNotes()
    }

    /// Replaces the whole list (used by `MeetingNotesService` for notes added over MCP).
    func replaceNotes(_ updated: [MeetingNote]) {
        notes = updated
        persistNotes()
    }

    func deleteNote(id: UUID) {
        notes.removeAll { $0.id == id }
        persistNotes()
    }

    private func persistNotes() {
        guard let id = meetingID else { return }
        let snap = notes
        Task {
            await MeetingManager.shared.updateNotes(meetingID: id, notes: snap)
        }
    }

    // MARK: - Audio

    /// Returns the final location, which the re-transcription pass decodes from. Nil when there
    /// is no recording on disk — the move is best-effort and a missing file is not fatal here.
    @discardableResult
    private func moveAudioToMeetingsDirectory(filename: String) -> URL? {
        // Recorded into Recordings/Meetings/ since 2026-11-11, so normally already in place;
        // a file an older build left in Sessions/ is brought over.
        MeetingManager.adoptSessionAudio(fileName: filename)
        return MeetingManager.locateAudio(storedName: filename)
    }

    // MARK: - Timer

    private func startElapsedTimer() {
        timerTask?.cancel()
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { return }
                await MainActor.run {
                    // Display counter only. Segment boundaries are placed on the audio
                    // clock in onNewChunk / flushCurrentSegment, never on this one. It stops
                    // while capture is paused so notes and the duration keep matching the
                    // recording, which skips those spans too.
                    let app = AppState.shared
                    guard !self.isPausedForDictation, !app.isPaused else { return }
                    self.elapsedSeconds += 1
                }
            }
        }
    }

    private func stopElapsedTimer() {
        timerTask?.cancel()
        timerTask = nil
    }

    // MARK: - Elapsed display

    var elapsedDisplay: String {
        let total = Int(elapsedSeconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }
}
