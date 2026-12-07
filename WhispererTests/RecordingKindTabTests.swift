//
//  RecordingKindTabTests.swift
//  WhispererTests
//
//  The Recordings list tabs: their order and plural names, and that the tab the user last chose
//  is the one the workspace opens on.
//

import XCTest
@testable import whisperer

@MainActor
final class RecordingKindTabTests: XCTestCase {

    private static var keepAlive: [AnyObject] = []
    private var suite = ""
    private var defaults: UserDefaults!
    private var database: HistoryDatabase!

    override func setUp() async throws {
        suite = "kind-tab-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        database = HistoryDatabase(inMemory: true)
        Self.keepAlive.append(database)
    }

    override func tearDown() async throws { defaults.removePersistentDomain(forName: suite) }

    private func makeModel(restore: Bool) -> RecordingsWorkspaceModel {
        let m = RecordingsWorkspaceModel(history: HistoryManager(database: database), meetings: MeetingManager(database: database),
                                         defaults: defaults, restoreKindFilter: restore)
        Self.keepAlive.append(m)
        return m
    }

    func testTabsAreInOrderAndPlural() {
        XCTAssertEqual(RecordingKindFilter.allCases.map(\.title), ["All", "Dictations", "Meetings", "Files"])
        XCTAssertEqual(RecordingKindFilter.allCases.map(\.rawValue), ["All", "Dictation", "Meetings", "Files"],
                       "storage keys and test ids do not change with the wording")
    }

    func testStartsOnAllWhenNothingIsRemembered() {
        XCTAssertEqual(makeModel(restore: true).kindFilter, .all)
    }

    func testAChosenTabIsRememberedAndRestored() {
        let first = makeModel(restore: true)
        first.chooseKindFilter(.meetings)
        XCTAssertEqual(first.kindFilter, .meetings)
        XCTAssertEqual(makeModel(restore: true).kindFilter, .meetings, "the next launch opens on Meetings")
        first.chooseKindFilter(.all)
        XCTAssertEqual(makeModel(restore: true).kindFilter, .all)
    }

    func testAnUnknownStoredValueFallsBackToAll() {
        defaults.set("Podcasts", forKey: RecordingKindFilter.storageKey)
        XCTAssertEqual(makeModel(restore: true).kindFilter, .all)
    }

    func testOnlyTheAppsOwnModelRestores() {
        defaults.set(RecordingKindFilter.files.rawValue, forKey: RecordingKindFilter.storageKey)
        XCTAssertEqual(makeModel(restore: false).kindFilter, .all, "a model built for a test starts on All")
    }

    func testResettingToAllToRevealARecordingDoesNotForgetTheChoice() {
        let model = makeModel(restore: true)
        model.chooseKindFilter(.files)
        model.open(RecordingID(store: .meeting, uuid: UUID()))   // a meeting a Files tab would hide
        XCTAssertEqual(model.kindFilter, .all, "the list shows it")
        XCTAssertEqual(RecordingKindFilter.remembered(in: defaults), .files, "but the saved choice stays")
    }
}
