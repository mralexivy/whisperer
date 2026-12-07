//
//  MeetingIndicatorTests.swift
//  WhispererTests
//
//  How a recording meeting shows itself: the "open the window automatically" preference, the bar's X,
//  and the menu bar icon with its recording dot.
//

import AppKit
import XCTest
@testable import whisperer

final class MeetingIndicatorTests: XCTestCase {

    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() {
        suite = "meeting-indicator-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }
    override func tearDown() { defaults.removePersistentDomain(forName: suite) }

    // MARK: Window preference

    func testTheWindowOpensByDefaultAsItAlwaysHas() {
        XCTAssertTrue(MeetingWindowPreference.autoOpens(in: defaults))
    }

    func testTheChoiceIsStoredBothWays() {
        MeetingWindowPreference.setAutoOpens(false, in: defaults)
        XCTAssertFalse(MeetingWindowPreference.autoOpens(in: defaults))
        MeetingWindowPreference.setAutoOpens(true, in: defaults)
        XCTAssertTrue(MeetingWindowPreference.autoOpens(in: defaults))
    }

    func testOnlyADetectedCallOrABarStartRaisesTheWindow() {
        XCTAssertTrue(MeetingWindowPreference.shouldOpenLiveWindow(surface: .floatingWindow, autoOpen: true))
        XCTAssertFalse(MeetingWindowPreference.shouldOpenLiveWindow(surface: .floatingWindow, autoOpen: false),
                       "switched off: record quietly, the bar is the surface")
        XCTAssertFalse(MeetingWindowPreference.shouldOpenLiveWindow(surface: .workspace, autoOpen: true),
                       "started in the Workspace: it is already on screen there")
        XCTAssertFalse(MeetingWindowPreference.shouldOpenLiveWindow(surface: .workspace, autoOpen: false))
    }

    // MARK: The bar's X

    func testTheBarsXAsksToHideTheIndicator() {
        var m = IslandModel.initial
        _ = IslandReducer.reduce(&m, .meetingStarted(sessionID: UUID()))
        _ = IslandReducer.reduce(&m, .captureConfirmed)
        let before = m
        let effects = IslandReducer.reduce(&m, .hideIndicatorRequested)
        XCTAssertEqual(effects, [.hideMeetingIndicator])
        XCTAssertEqual(m.capture, before.capture, "hiding the bar never touches the recording")
    }

    // MARK: Menu bar icon

    func testIconNamesAndLabels() {
        XCTAssertEqual(MenuBarIconStyle.assetName(recordingMeeting: false), "MenuBarIcon")
        XCTAssertEqual(MenuBarIconStyle.assetName(recordingMeeting: true), "MenuBarIconRecording")
        XCTAssertEqual(MenuBarIconStyle.accessibilityLabel(recordingMeeting: false), "Whisperer")
        XCTAssertTrue(MenuBarIconStyle.accessibilityLabel(recordingMeeting: true).contains("recording"))
    }

    func testBothIconsExistAreTemplatesOfTheSameSizeAndDiffer() throws {
        let normal = try XCTUnwrap(NSImage(named: MenuBarIconStyle.normalName), "normal icon asset")
        let recording = try XCTUnwrap(NSImage(named: MenuBarIconStyle.recordingName), "recording icon asset")
        XCTAssertEqual(normal.size, recording.size, "swapping icons must not make the menu bar item jump")
        func bytes(_ image: NSImage) -> Data? { image.tiffRepresentation }
        XCTAssertNotEqual(bytes(normal), bytes(recording), "the recording icon carries the dot")
    }

    // MARK: Menu bar strip

    func testStripClock() {
        XCTAssertEqual(MeetingRecordingStrip.clock(0), "0:00")
        XCTAssertEqual(MeetingRecordingStrip.clock(75), "1:15")
        XCTAssertEqual(MeetingRecordingStrip.clock(3_725), "1:02:05")
        XCTAssertEqual(MeetingRecordingStrip.clock(-4), "0:00")
    }
}
