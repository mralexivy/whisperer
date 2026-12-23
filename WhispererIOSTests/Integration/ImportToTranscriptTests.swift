//
//  ImportToTranscriptTests.swift
//  WhispererIOSTests
//
//  README-integration (the three Integration suites)
//  -------------------------------------------------
//  What: real speech audio -> real AudioImporter -> real SQLiteLibraryStore -> real JobScheduler
//  -> real engine -> transcript -> notes (MeetingAnalyzer) -> FTS search -> export -> delete.
//  Files: ImportToTranscriptTests (this file), PipelineRecoveryTests, NotesSearchExportTests,
//  IntegrationSupport (harness).
//
//  Run (own derived data; only the simulator named "WhispererTest"):
//    xcodebuild test -project Whisperer.xcodeproj -scheme WhispererIOS \
//      -destination "platform=iOS Simulator,id=<WhispererTest id>" -derivedDataPath build/dd-e2e \
//      -only-testing:WhispererIOSTests/ImportToTranscriptTests \
//      -only-testing:WhispererIOSTests/PipelineRecoveryTests \
//      -only-testing:WhispererIOSTests/NotesSearchExportTests
//
//  Inputs: WhispererTests/TestData/{test-sentences-en.wav, hebrew_sample.wav, test-dynamic-yield.m4a},
//  resolved from #filePath, copied into a temp dir, never modified.
//
//  What is skipped without local assets (a skip is never a failure):
//  - WhisperCppEngine tests are opt-in (WHISPERER_E2E_WHISPER=1) and need an ALREADY INSTALLED ggml-large-v3-turbo-q5_0.bin. They look in
//    ~/Library/Application Support/Whisperer[/Models], the macOS app container, and
//    $WHISPERER_TEST_MODEL_DIR. The file is symlinked into a temp Models dir, never copied into the
//    repo, and nothing is ever downloaded.
//  - AppleSpeechEngine real-segment assertions need the Speech assets for the locale installed;
//    otherwise the test asserts the recoverable failure (.modelMissing) instead.
//

import AVFoundation
import Foundation
import Testing
@testable import WhispererIOS

/// whisper.cpp tests run only when an installed model exists AND `WHISPERER_E2E_WHISPER=1` is set
/// (pass it to xcodebuild as `TEST_RUNNER_WHISPERER_E2E_WHISPER=1`). On the simulator the CPU decode of a
/// real clip is slow and the test host was killed (SIGKILL, no crash report) ~25 s into the first
/// chunk in every run so far; see docs/knowledge/ios/knowledge.md. Opt-in keeps default runs fast and stable.
private let whisperModelPresent = LocalModels.find(WhisperCppEngine.model.rawValue) != nil
    && ProcessInfo.processInfo.environment["WHISPERER_E2E_WHISPER"] == "1"

@MainActor
@Suite("Import to transcript (real pipeline)")
struct ImportToTranscriptTests {

    // MARK: - Import

    @Test func importsAllThreeRealFilesAsMono16kParts() async throws {
        let h = try E2E()
        for (name, minSeconds) in [("test-sentences-en.wav", 17.0), ("hebrew_sample.wav", 4.0), ("test-dynamic-yield.m4a", 21.0)] {
            let id = try await h.importFile(name)
            let rec = try #require(try await h.store.recording(id))
            #expect(rec.status == .queued)
            #expect(rec.kind == .imported)
            #expect(rec.duration >= minSeconds, "\(name) duration \(rec.duration)")
            #expect(!rec.audioParts.isEmpty)
            let part = try CaptureTestSupport.frames(of: h.recordingsDirectory.appendingPathComponent(id.uuidString)
                .appendingPathComponent(rec.audioParts[0]))
            #expect(part.rate == 16_000 && part.channels == 1)
        }
        // Same file again: deduplicated by content hash.
        let src = try TestAudio.copy("hebrew_sample.wav", into: h.sandbox.root)
        let again = await h.importer().importFiles([src], language: .auto, allowDuplicate: false)
        guard case .duplicate? = again.first else { Issue.record("expected duplicate, got \(again)"); return }
    }

    // MARK: - Apple Speech

    @Test func appleSpeechEndsInAWellDefinedStateWithAudioIntact() async throws {
        let h = try E2E()
        let id = try await h.importFile("test-sentences-en.wav", language: LanguageChoice(rawValue: "en"))
        let before = try #require(try await h.store.recording(id))
        h.makeScheduler(engines: [AppleSpeechEngine()], intelligence: MeetingAnalyzer(store: h.store))
        h.activeModel = AppleSpeechEngine.modelID
        await h.scheduler.enqueue(id)
        await h.scheduler.waitUntilIdle()

        let rec = try #require(try await h.store.recording(id))
        let status = await AppleSpeechAssets.status(for: LanguageChoice(rawValue: "en"))
        print("[e2e] Apple speech asset status for en: \(status); recording -> \(rec.status) \(rec.errorCode ?? "-")")

        // Whatever happened, the audio is untouched and the recording is not stuck mid-flight.
        #expect(rec.audioParts == before.audioParts)
        for part in rec.audioParts {
            #expect(FileManager.default.fileExists(atPath: h.recordingsDirectory.appendingPathComponent(id.uuidString)
                .appendingPathComponent(part).path))
        }
        #expect(![.queued, .transcribing, .enriching].contains(rec.status))

        if case .installed = status {
            #expect(rec.status == .ready)
            let segs = try await h.segments(id)
            #expect(!segs.isEmpty)
            Self.assertTimeline(segs, duration: rec.duration)
            #expect(segs.fullText.lowercased().contains("the"))
        } else {
            // No assets: recoverable failure, never a download, and retry is allowed.
            #expect(rec.status == .failed)
            #expect(rec.errorCode == WhispererErrorCode.modelMissing.rawValue || rec.errorCode == WhispererErrorCode.asrUnsupportedLanguage.rawValue,
                    "errorCode \(rec.errorCode ?? "nil")")
            #expect(h.state.items[id]?.errorCode != nil)
            #expect(try await h.segments(id).isEmpty)
            // The scheduler writes a revision/job only when the first batch commits, so a run that never
            // started leaves the recording exactly as it was: no phantom empty transcript.
            #expect(rec.currentRevisionID == nil)
            #expect(try await h.store.jobs(recordingID: id).filter { $0.state == .running }.isEmpty)
            // Retry re-enters the queue (and fails the same way) without losing anything.
            await h.scheduler.retry(id)
            await h.scheduler.waitUntilIdle()
            #expect(try await h.store.recording(id)?.audioParts == before.audioParts)
        }
    }

    // MARK: - whisper.cpp

    @Test(.enabled(if: whisperModelPresent, "whisper.cpp end-to-end skipped: needs an installed ggml-large-v3-turbo-q5_0.bin and WHISPERER_E2E_WHISPER=1"))
    func whisperTranscribesEnglishWithMonotonicTimestampsAndCleanSeams() async throws {
        let h = try E2E()
        let models = try #require(LocalModels.linkedModelsDirectory(in: h.sandbox.root))
        let engine = WhisperCppEngine(modelsDirectory: models, residency: Keep.alive(ModelResidency()))
        h.activeModel = engine.id

        // Reference: one 30 s window (the whole 17.7 s file, no seam).
        let ref = try await h.importFile("test-sentences-en.wav", language: LanguageChoice(rawValue: "en"))
        h.makeScheduler(engines: [engine], chunkSeconds: 30)
        await h.scheduler.enqueue(ref)
        await h.scheduler.waitUntilIdle()
        let refRec = try #require(try await h.store.recording(ref))
        print("[e2e] whisper reference: status=\(refRec.status) err=\(refRec.errorCode ?? "-")")
        try #require(refRec.status == .ready, "whisper.cpp did not run on the simulator: \(refRec.errorCode ?? "?")")
        let refSegs = try await h.segments(ref)
        print("[e2e] whisper reference text: \(refSegs.fullText)")
        #expect(!refSegs.isEmpty)
        Self.assertTimeline(refSegs, duration: refRec.duration)
        #expect(Words.tokens(refSegs.fullText).count >= 15)
        #expect(refRec.detectedLanguages.contains("en"))

        // Seams: 5 s windows with a 1 s overlap on the same audio (allowDuplicate to re-import).
        let src = try TestAudio.copy("test-sentences-en.wav", into: h.sandbox.root)
        let outcomes = await h.importer().importFiles([src], language: LanguageChoice(rawValue: "en"), allowDuplicate: true)
        guard case .imported(let seamID, _)? = outcomes.first else { Issue.record("re-import failed"); return }
        h.makeScheduler(engines: [engine], chunkSeconds: 5)
        await h.scheduler.enqueue(seamID)
        await h.scheduler.waitUntilIdle()
        let seamRec = try #require(try await h.store.recording(seamID))
        #expect(seamRec.status == .ready)
        let seamSegs = try await h.segments(seamID)
        print("[e2e] whisper 5s-seam text: \(seamSegs.fullText)")
        Self.assertTimeline(seamSegs, duration: seamRec.duration)
        #expect(seamSegs.count >= 3, "5 s windows over 17.7 s should yield several segments")
        #expect(Words.adjacentRepeat(seamSegs.fullText) == nil, "duplicated text at a seam: \(Words.adjacentRepeat(seamSegs.fullText) ?? [])")
        let sim = Words.similarity(refSegs.fullText, seamSegs.fullText)
        print("[e2e] seam vs reference word similarity: \(sim)")
        #expect(sim >= 0.8, "text lost or duplicated at chunk seams (similarity \(sim))")
        let tokensRef = Words.tokens(refSegs.fullText).count, tokensSeam = Words.tokens(seamSegs.fullText).count
        #expect(abs(tokensRef - tokensSeam) <= max(4, tokensRef / 5), "word count \(tokensSeam) vs \(tokensRef)")
    }

    @Test(.enabled(if: whisperModelPresent, "whisper.cpp Hebrew skipped: needs an installed ggml-large-v3-turbo-q5_0.bin and WHISPERER_E2E_WHISPER=1"))
    func whisperTranscribesHebrewAndPinsTheLanguage() async throws {
        let h = try E2E()
        let models = try #require(LocalModels.linkedModelsDirectory(in: h.sandbox.root))
        let engine = WhisperCppEngine(modelsDirectory: models, residency: Keep.alive(ModelResidency()))
        h.activeModel = engine.id
        let id = try await h.importFile("hebrew_sample.wav")
        h.makeScheduler(engines: [engine], chunkSeconds: 30, intelligence: MeetingAnalyzer(store: h.store))
        await h.scheduler.enqueue(id)
        await h.scheduler.waitUntilIdle()
        let rec = try #require(try await h.store.recording(id))
        try #require(rec.status == .ready, "whisper.cpp failed on the simulator: \(rec.errorCode ?? "?")")
        let segs = try await h.segments(id)
        print("[e2e] whisper hebrew text: \(segs.fullText)")
        #expect(!segs.isEmpty)
        Self.assertTimeline(segs, duration: rec.duration)
        #expect(rec.detectedLanguages.contains("he"), "detected \(rec.detectedLanguages)")
        let hebrew = segs.fullText.unicodeScalars.filter { (0x0590...0x05FF).contains($0.value) }.count
        #expect(hebrew >= 8, "expected Hebrew script in the transcript")
        #expect(try await h.store.latestArtifact(recordingID: id) != nil)
    }

    // MARK: - Shared assertions

    static func assertTimeline(_ segs: [TranscriptSegment], duration: TimeInterval,
                               sourceLocation: SourceLocation = #_sourceLocation) {
        var lastStart = -1.0
        for s in segs {
            #expect(s.start >= 0 && s.end > s.start, "bad span \(s.start)-\(s.end)", sourceLocation: sourceLocation)
            #expect(s.start >= lastStart - 0.001, "non-monotonic start \(s.start) after \(lastStart)", sourceLocation: sourceLocation)
            #expect(s.end <= duration + 0.5, "segment ends \(s.end) past duration \(duration)", sourceLocation: sourceLocation)
            lastStart = s.start
        }
        #expect(Set(segs.map(\.key)).count == segs.count, "duplicate keys", sourceLocation: sourceLocation)
        #expect(segs.map(\.key) == (0..<segs.count).map { "s\($0)" }, "keys not contiguous", sourceLocation: sourceLocation)
    }
}
