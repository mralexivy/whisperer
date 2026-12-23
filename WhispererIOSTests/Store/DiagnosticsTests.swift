//
//  DiagnosticsTests.swift
//  WhispererIOSTests
//
//  The support bundle must never contain content: titles, transcript text,
//  notes, file names, or free-form error text.
//

import Foundation
import Testing
@testable import WhispererIOS

@Suite struct DiagnosticsTests {
    private func makeLog() -> DiagnosticsLog {
        let name = "DiagnosticsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return DiagnosticsLog(defaults: defaults)
    }

    @Test func bundleContainsNoContentStrings() async throws {
        let store = InMemoryLibraryStore()
        store.seedSample()
        let secretTitle = "Board meeting about Project Falcon"
        try await store.upsert(Recording(kind: .imported, title: secretTitle, status: .failed,
                                         sourceFileName: "falcon-secret.m4a", errorCode: "asrFailed"))
        let log = makeLog()
        log.record(code: "asrFailed", stage: "transcribe", duration: 12.34)
        // Attempted leaks through the error log are neutralized.
        log.record(code: "Thanks everyone. The goal today", stage: "transcribe", duration: nil)
        log.record(code: "modelMissing", stage: "Project Falcon notes", duration: nil)

        let bundle = await LocalDiagnostics(library: store, log: log).supportBundle()

        var forbidden = SampleContent.segments.map(\.rawText)
        forbidden += [SampleContent.recording.title, secretTitle, "falcon-secret", "Falcon",
                      SampleContent.artifact.artifact.summary, "Thanks everyone"]
        forbidden += SampleContent.artifact.artifact.actions.map(\.task)
        for text in forbidden {
            #expect(!bundle.localizedCaseInsensitiveContains(text), "bundle leaked: \(text)")
        }
        #expect(bundle.contains("asrFailed"))
        #expect(bundle.contains("invalid"))
        #expect(bundle.contains("recordings: 3"))
        #expect(bundle.contains("12.3s"))
    }

    @Test func logKeepsOnlyTheLastFifty() {
        let log = makeLog()
        for i in 0..<60 { log.record(code: "code\(i)", stage: "transcribe", duration: nil) }
        let entries = log.entries()
        #expect(entries.count == 50)
        #expect(entries.first?.code == "code10")
        #expect(entries.last?.code == "code59")
    }

    @Test func sanitizeAllowsOnlyTokenCharacters() {
        #expect(DiagnosticsLog.sanitize("notesMalformed") == "notesMalformed")
        #expect(DiagnosticsLog.sanitize("whisper-v3-q5.1_0") == "whisper-v3-q5.1_0")
        #expect(DiagnosticsLog.sanitize("hello world") == "invalid")
        #expect(DiagnosticsLog.sanitize("שלום") == "invalid")
        #expect(DiagnosticsLog.sanitize("") == "invalid")
        #expect(DiagnosticsLog.sanitize(String(repeating: "a", count: 49)) == "invalid")
    }
}
