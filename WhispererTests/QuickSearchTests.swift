//
//  QuickSearchTests.swift
//  WhispererTests
//
//  Shortcut rules, search across both stores, passage selection and citations, the cloud permission step,
//  and the panel driven by real key and mouse events.
//

import AppKit
import Carbon.HIToolbox
import CoreData
import SwiftUI
import XCTest
@testable import whisperer

private struct StubProvider: MeetingIntelligenceProvider {
    var id: AIProviderID { .anthropicKey }
    func readiness() async -> ProviderReadiness { .ready(detail: nil) }
    func generateNotes(_ input: MeetingNotesInput, onTitle: @escaping @Sendable (String) -> Void) async throws -> MeetingNotes {
        throw MeetingAIProviderError.cancelled
    }
    func ask(_ input: MeetingAskInput, onPartial: @escaping @Sendable (String) -> Void) async throws -> String { "" }
    func complete(instructions: String, input: String, jsonSchema: String?) async throws -> String {
        input.contains("<passages>") ? "Launch pricing stays until March [1]. Also [99]." : "charge, cost"
    }
}

@MainActor
final class QuickSearchTests: XCTestCase {

    /// Main-actor objects are kept for the process: deallocating one inside a test aborts the host.
    private static var keepAlive: [AnyObject] = []

    private func shortcut(_ key: Int, _ flags: NSEvent.ModifierFlags) -> QuickSearchShortcut {
        QuickSearchShortcut(keyCode: UInt16(key), modifierFlags: flags.rawValue)
    }

    // MARK: Shortcut

    func testDefaultShortcutIsFree() {
        let value = QuickSearchShortcut.defaultShortcut
        XCTAssertEqual(value.displayString, "⌥⌘K")
        XCTAssertEqual(QuickSearchShortcutCheck.check(value), .ok)
    }

    func testRefusesShortcutsThatBelongToSomeoneElse() {
        XCTAssertEqual(QuickSearchShortcutCheck.check(shortcut(kVK_ANSI_K, [.shift])), .needsModifier)
        XCTAssertEqual(QuickSearchShortcutCheck.check(shortcut(kVK_Space, [.command])), .usedByMacOS("Spotlight"))
        XCTAssertEqual(QuickSearchShortcutCheck.check(shortcut(kVK_ANSI_C, [.command])), .usedByMacOS("Copy"))
        let chosen = shortcut(kVK_ANSI_J, [.control, .option])
        XCTAssertEqual(QuickSearchShortcutCheck.check(chosen, systemHotKeys: [(chosen.keyCode, chosen.carbonModifiers)]),
                       .usedByMacOS("a system shortcut"))
        XCTAssertEqual(QuickSearchShortcutCheck.check(chosen, ownShortcuts: [("dictation", chosen.keyCode, chosen.carbonModifiers)]),
                       .usedByWhisperer("dictation"))
    }

    func testShortcutSurvivesRestart() {
        let defaults = UserDefaults(suiteName: "QuickSearch-\(UUID().uuidString)")!
        XCTAssertEqual(QuickSearchShortcut.load(from: defaults), .defaultShortcut)
        var value = shortcut(kVK_ANSI_J, [.control, .option])
        value.isEnabled = false
        value.save(to: defaults)
        XCTAssertEqual(QuickSearchShortcut.load(from: defaults), value)
    }

    // MARK: Search

    private func seededDatabase() async throws -> HistoryDatabase {
        let database = HistoryDatabase(inMemory: true)
        let context = database.newBackgroundContext()
        try await context.perform {
            let meeting = MeetingEntity(context: context)
            meeting.id = UUID(); meeting.title = "Pricing review"; meeting.createdAt = Date()
            meeting.duration = 2_520; meeting.language = "en"; meeting.modelUsed = "V3"
            let segments = [
                MeetingSegment(id: UUID(), timestamp: 5, endTimestamp: 10, text: "Hello everyone", speakerName: "Speaker 1", speakerIndex: 0, tags: []),
                MeetingSegment(id: UUID(), timestamp: 872, endTimestamp: 880, text: "Keep the launch pricing until March", speakerName: "Speaker 2", speakerIndex: 1, tags: []),
            ]
            meeting.segmentsJSON = String(decoding: try JSONEncoder().encode(segments), as: UTF8.self)

            let dictation = TranscriptionEntity(context: context)
            dictation.id = UUID(); dictation.timestamp = Date(); dictation.createdAt = Date(); dictation.lastModifiedAt = Date()
            dictation.transcription = "I checked the invoice and the pricing matches"; dictation.language = "en"
            dictation.modelUsed = "V3"; dictation.duration = 4
            try context.save()
        }
        return database
    }

    func testFindsEveryWordInAnyOrderAcrossBothStores() async throws {
        let database = try await seededDatabase()
        let hits = await QuickSearchIndex.search("march pricing", database: database)
        XCTAssertEqual(hits.map(\.kind), [.meeting])
        XCTAssertEqual(hits.first?.time, 872)
        let both = await QuickSearchIndex.search("pricing", database: database)
        XCTAssertEqual(both.map(\.kind), [.meeting, .dictation])
        // JSON field names are not words anyone said.
        let fields = await QuickSearchIndex.search("speakerName", database: database)
        XCTAssertTrue(fields.isEmpty)
    }

    func testEmptyQueryShowsRecentsAndActions() async throws {
        let database = try await seededDatabase()
        let hits = await QuickSearchIndex.search("", database: database)
        XCTAssertEqual(hits.filter { $0.kind == .meeting }.count, 1)
        XCTAssertEqual(hits.filter { $0.kind == .action }.count, QuickAction.allCases.count)
    }

    // MARK: Retrieval

    private func document(_ title: String, daysAgo: Double, _ text: String, summary: String? = nil) -> AskDocument {
        AskDocument(recording: .meeting(UUID()), title: title, date: Date(timeIntervalSinceNow: -daysAgo * 86_400),
                    lines: [AskLine(time: 1, speaker: "A", text: text)], summary: summary)
    }

    func testSelectsMatchingPassagesAndStaysInBudget() {
        let documents = [
            document("Lunch", daysAgo: 1, "We talked about the weather and lunch"),
            document("Sync", daysAgo: 2, "The prices for the launch stay until March"),
        ]
        let found = AskRetriever.select(documents, terms: AskRetriever.terms("What did we decide about pricing?"), characterBudget: 5_000)
        XCTAssertEqual(found.first?.title, "Lunch", "Too few matches are topped up with the newest, listed newest first")
        XCTAssertTrue(found.contains { $0.title == "Sync" })
        XCTAssertEqual(found.map(\.number), Array(1...found.count))
        let tight = AskRetriever.select(documents, terms: ["prices"], characterBudget: 60)
        XCTAssertEqual(tight.map(\.title), ["Sync"])
    }

    func testGeneralQuestionFallsBackToSummaries() {
        let documents = [document("Review", daysAgo: 1, "Numbers numbers", summary: "Decision: ship it")]
        let found = AskRetriever.select(documents, terms: [], characterBudget: 5_000)
        XCTAssertTrue(found.first?.text.contains("Decision: ship it") == true)
    }

    func testCitationsNameOnlyRealPassages() {
        let passages = AskRetriever.select([document("A", daysAgo: 1, "one"), document("B", daysAgo: 2, "two")],
                                           terms: [], characterBudget: 500)
        XCTAssertEqual(AskRetriever.cited(in: "x [2, 1] y [2] z [7]", from: passages).map(\.number), [2, 1])
    }

    // MARK: Ask

    func testCloudProviderAsksPermissionOnceThenAnswersAndSaves() async throws {
        let database = try await seededDatabase()
        ProAccess.testOverride = true
        MeetingIntelligenceRouter._testProvider = StubProvider()
        defer { ProAccess.testOverride = nil; MeetingIntelligenceRouter._testProvider = nil }
        let store = AskThreadStore(url: FileManager.default.temporaryDirectory.appending(path: "ask-\(UUID()).json"))
        let session = AskSession(store: store, database: database,
                                 defaults: UserDefaults(suiteName: "Ask-\(UUID().uuidString)")!)
        Self.keepAlive.append(session)

        session.ask("What did we decide about pricing?")
        await session.waitForAnswer()
        XCTAssertEqual(session.consent?.provider, .anthropicKey)
        XCTAssertTrue(store.load().isEmpty, "Nothing is sent or saved before permission")

        session.allowAndContinue()
        await session.waitForAnswer()
        let turn = try XCTUnwrap(session.thread.turns.first)
        XCTAssertFalse(turn.failed)
        XCTAssertEqual(turn.sources.map(\.number), [1])
        XCTAssertEqual(store.load().first?.turns.first?.answer, turn.answer)

        session.ask("And who owns it?")
        await session.waitForAnswer()
        XCTAssertNil(session.consent)
        XCTAssertEqual(session.thread.turns.count, 2)

        session.forget(recording: turn.sources[0].uuid)
        XCTAssertTrue(store.load().allSatisfy { $0.turns.allSatisfy { $0.sources.isEmpty } })
    }

    // MARK: Panel

    private func pump(_ seconds: TimeInterval) async {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
            await Task.yield()
        }
    }

    private func press(_ key: Int, _ flags: NSEvent.ModifierFlags = [], in panel: NSPanel) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: UInt16(key)))
        panel.sendEvent(event)
    }

    private func snapshot(_ view: NSView, _ name: String) throws {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let url = FileManager.default.temporaryDirectory.appending(path: "\(name).png")
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
        let attachment = XCTAttachment(contentsOfFile: url)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        NSLog("QuickSearch snapshot: %@", url.path)
    }

    func testPanelKeysAndClicks() async throws {
        let database = try await seededDatabase()
        let session = AskSession(store: AskThreadStore(url: FileManager.default.temporaryDirectory.appending(path: "ask-\(UUID()).json")),
                                 database: database, defaults: UserDefaults(suiteName: "Ask-\(UUID().uuidString)")!)
        let model = QuickSearchModel(ask: session, database: database)
        var closed = false
        var opened: QuickHit?
        model.onClose = { closed = true }
        model.onOpen = { hit, _ in opened = hit }

        let host = NSHostingView(rootView: QuickSearchView(model: model))
        host.sizingOptions = []
        let panel = QuickSearchPanel(content: host)
        panel.onKey = { model.handle($0) }
        panel.setFrame(NSRect(x: 60, y: 60, width: 880, height: 580), display: true)
        panel.makeKeyAndOrderFront(nil)
        Self.keepAlive += [session, model, panel]
        defer { panel.orderOut(nil) }

        model.reset()
        model.query = "pricing"
        await model.waitForResults()
        await pump(0.6)
        try snapshot(host, "quicksearch-results")

        XCTAssertEqual(model.selected?.kind, .meeting)
        try press(kVK_DownArrow, in: panel)
        XCTAssertEqual(model.selected?.kind, .dictation)
        try press(kVK_Return, in: panel)
        XCTAssertEqual(opened?.kind, .dictation)
        try press(kVK_Tab, in: panel)
        XCTAssertEqual(model.tab, .dictation)
        try press(kVK_Tab, [.shift], in: panel)
        XCTAssertNil(model.tab)

        // A real click on the Meetings tab.
        await pump(0.3)
        let frame = try XCTUnwrap(UITestFrames.frames.first { $0.key.hasSuffix("quicksearch.tab.meeting") }?.value)
        let point = NSPoint(x: frame.midX, y: host.bounds.height - frame.midY)
        for type in [NSEvent.EventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            panel.sendEvent(event)
            await pump(0.2)
        }
        XCTAssertEqual(model.tab, .meeting)

        try press(kVK_Escape, in: panel)
        XCTAssertTrue(closed)
    }

    func testSettingsCardRenders() async throws {
        let host = NSHostingView(rootView: QuickSearchSettingsCard(colorScheme: .dark)
            .padding(24).background(Color(hex: "0C0C1A")).environment(\.colorScheme, .dark))
        let window = NSWindow(contentRect: NSRect(x: 60, y: 60, width: 760, height: 230),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        Self.keepAlive += [window]
        defer { window.orderOut(nil) }
        await pump(0.5)
        try snapshot(host, "quicksearch-settings")
    }
}
