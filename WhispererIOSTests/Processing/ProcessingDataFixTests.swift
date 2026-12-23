//
//  ProcessingDataFixTests.swift
//  WhispererIOSTests
//
//  #6 background submissions, #20 no silent downloads (source guards: the Apple asset APIs cannot run in a unit test).
//

import Foundation
import Testing
@testable import WhispererIOS

@Suite("Background submissions")
struct ContinuedSubmissionsTests {
    @Test func aRecordingNeverHasTwoRequestsInFlightAndEveryIdentifierIsFresh() {
        var s = ContinuedSubmissions()
        let rec = UUID()
        let first = s.begin(rec, prefix: BackgroundProcessing.continuedPrefix)
        #expect(first?.hasPrefix(BackgroundProcessing.continuedPrefix) == true)
        #expect(s.begin(rec, prefix: BackgroundProcessing.continuedPrefix) == nil, "no duplicate while pending")
        s.finish(rec)
        let second = s.begin(rec, prefix: BackgroundProcessing.continuedPrefix)
        #expect(second != nil && second != first, "a resubmission never reuses an identifier")
        #expect(s.begin(UUID(), prefix: BackgroundProcessing.continuedPrefix) != nil)
    }
}

@Suite("No silent downloads")
struct NoSilentDownloadTests {
    private func source(_ relative: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("WhispererIOS/\(relative)"), encoding: .utf8)
    }

    @Test func onlyTheExplicitInstallCallsDownloadAndInstall() throws {
        let engine = try source("Processing/AppleSpeechEngine.swift")
        #expect(engine.components(separatedBy: "downloadAndInstall()").count - 1 == 1, "only `install(for:)` may download")
        let installRange = try #require(engine.range(of: "static func install("))
        let allocateRange = try #require(engine.range(of: "static func allocateInstalled("))
        #expect(engine.range(of: "downloadAndInstall()")!.lowerBound > installRange.lowerBound)
        #expect(engine.range(of: "downloadAndInstall()")!.lowerBound < allocateRange.lowerBound)
        #expect(try !source("Capture/CaptureLivePreview.swift").contains("downloadAndInstall"))
    }
}
