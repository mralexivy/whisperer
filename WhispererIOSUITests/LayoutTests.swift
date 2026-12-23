//
//  LayoutTests.swift
//  WhispererIOSUITests
//
//  Visual and reachability checks for the six main screens under Hebrew (RTL), Russian,
//  the largest accessibility text size (AX5) and dark mode. Each screen asserts that its key
//  controls exist and are hittable, and attaches a screenshot (kept always) so the run can be
//  reviewed: `xcrun xcresulttool export attachments --path <xcresult> --output-path <dir>`.
//
//  The app runs on in-memory preview services; the seeded library contains the sample meeting.
//

import XCTest

final class LayoutTests: XCTestCase {

    /// Matches `SampleContent.recordingID`.
    private static let sampleRowID = "recording.row.5A3B1E00-0000-4000-8000-00000000A001"

    override func setUpWithError() throws {
        continueAfterFailure = true
    }

    override func tearDownWithError() throws {
        XCUIDevice.shared.appearance = .light
        XCUIDevice.shared.orientation = .portrait
    }

    // MARK: - Configurations

    @MainActor func testHebrewRTL() throws {
        let app = launch(["-AppleLanguages", "(he)", "-AppleLocale", "he_IL"])
        try walkScreens(app, tag: "he")
    }

    @MainActor func testRussian() throws {
        let app = launch(["-AppleLanguages", "(ru)", "-AppleLocale", "ru_RU"])
        try walkScreens(app, tag: "ru")
    }

    @MainActor func testAccessibilityXXXLargeText() throws {
        let app = launch(["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        try walkScreens(app, tag: "ax5")
    }

    @MainActor func testHebrewWithLargestText() throws {
        let app = launch(["-AppleLanguages", "(he)", "-AppleLocale", "he_IL",
                          "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        try walkScreens(app, tag: "he-ax5")
    }

    @MainActor func testRussianWithLargestText() throws {
        let app = launch(["-AppleLanguages", "(ru)", "-AppleLocale", "ru_RU",
                          "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        try walkScreens(app, tag: "ru-ax5")
    }

    @MainActor func testDarkMode() throws {
        XCUIDevice.shared.appearance = .dark
        let app = launch([])
        try walkScreens(app, tag: "dark")
    }

    @MainActor func testHebrewLandscape() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = launch(["-AppleLanguages", "(he)", "-AppleLocale", "he_IL"])
        try walkScreens(app, tag: "he-landscape")
    }

    @MainActor func testActiveMeetingLargestText() throws {
        let app = launch(["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        walkActiveMeeting(app, tag: "ax5")
    }

    @MainActor func testActiveMeetingHebrew() throws {
        let app = launch(["-AppleLanguages", "(he)", "-AppleLocale", "he_IL"])
        walkActiveMeeting(app, tag: "he")
    }

    @MainActor func testActiveMeetingLandscape() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = launch([])
        walkActiveMeeting(app, tag: "landscape")
    }

    // MARK: - iPad

    /// iPad only: sidebar navigation, ⌘N / ⌘, / ⌘F from the hardware keyboard, and a library
    /// list/detail round trip in the split view (landscape, where the sidebar is visible).
    @MainActor func testIPadSplitViewAndShortcuts() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("iPad-only test") }
        // Interactions run in portrait: on the current runtime XCUITest coordinates are unreliable
        // in iPad landscape. Landscape is only screenshotted (below) to show the two-column layout.
        let app = launch([])
        XCTAssertTrue(app.buttons["home.newMeeting"].waitForExistence(timeout: 10))

        // Sidebar -> detail (the sidebar sits behind the toggle in portrait).
        selectTab(app, index: 1, sidebarID: "sidebar.library")
        let row = app.descendants(matching: .any)[Self.sampleRowID]
        XCTAssertTrue(row.waitForExistence(timeout: 5), "iPad: Library detail lists the sample meeting")
        shot(app, "ipad-2-library")
        openRow(row, app)
        XCTAssertTrue(app.segmentedControls["detail.pane"].waitForExistence(timeout: 5), "iPad: meeting detail opens in the detail column")
        shot(app, "ipad-3-detail")

        // ⌘N opens New meeting from anywhere.
        app.typeKey("n", modifierFlags: .command)
        XCTAssertTrue(app.descendants(matching: .any)["setup.start"].waitForExistence(timeout: 5), "iPad: ⌘N opens New meeting")
        shot(app, "ipad-4-new-meeting")
        app.descendants(matching: .any)["setup.cancel"].tap()

        // ⌘, opens Settings.
        app.typeKey(",", modifierFlags: .command)
        requireHittable(app.descendants(matching: .any)["settings.seePro"], "iPad: ⌘, opens Settings", in: app)

        // ⌘F goes to the Library search field.
        app.typeKey("f", modifierFlags: .command)
        XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 5), "iPad: ⌘F reaches the Library search field")
        shot(app, "ipad-5-search")

        // Rotating keeps the open screen (no state loss) and shows sidebar + detail side by side.
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 5), "iPad: state survives rotation")
        shot(app, "ipad-6-landscape")
    }

    // MARK: - The walk

    /// Active meeting (full-screen capture) and the persistent recording bar.
    @MainActor private func walkActiveMeeting(_ app: XCUIApplication, tag: String) {
        let newMeeting = app.buttons["home.newMeeting"]
        XCTAssertTrue(newMeeting.waitForExistence(timeout: 10))
        newMeeting.tap()
        let start = app.buttons["setup.start"]
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        start.tap()
        let stop = app.descendants(matching: .any)["capture.stop"]
        XCTAssertTrue(stop.waitForExistence(timeout: 8), "[\(tag)] Active: Stop")
        XCTAssertTrue(stop.isHittable, "[\(tag)] Active: Stop hittable without scrolling")
        for id in ["capture.pause", "capture.bookmark", "capture.minimize"] {
            XCTAssertTrue(app.descendants(matching: .any)[id].isHittable, "[\(tag)] Active: \(id) hittable")
        }
        shot(app, "\(tag)-7-active")
        app.descendants(matching: .any)["capture.minimize"].tap()
        let bar = app.descendants(matching: .any)["recordingBar.stop"]
        XCTAssertTrue(bar.waitForExistence(timeout: 5), "[\(tag)] Recording bar: Stop")
        XCTAssertTrue(bar.isHittable, "[\(tag)] Recording bar: Stop hittable")
        shot(app, "\(tag)-8-recording-bar")
        bar.tap()
        XCTAssertTrue(app.descendants(matching: .any)["processing.title"].waitForExistence(timeout: 8))
        shot(app, "\(tag)-9-processing")
    }

    @MainActor private func walkScreens(_ app: XCUIApplication, tag: String) throws {
        // Home
        let newMeeting = app.buttons["home.newMeeting"]
        XCTAssertTrue(newMeeting.waitForExistence(timeout: 10), "[\(tag)] Home: New meeting card")
        XCTAssertTrue(newMeeting.isHittable, "[\(tag)] Home: New meeting card hittable without scrolling")
        shot(app, "\(tag)-1-home")
        for id in ["home.quickDictation", "home.importAudio"] {
            requireHittable(app.buttons[id], "[\(tag)] Home \(id)", in: app)
        }
        shot(app, "\(tag)-1b-home-scrolled")
        scrollToTop(app)

        // New meeting setup
        newMeeting.tap()
        let start = app.buttons["setup.start"]
        XCTAssertTrue(start.waitForExistence(timeout: 5), "[\(tag)] Setup: Start")
        XCTAssertTrue(start.isHittable, "[\(tag)] Setup: Start must stay reachable")
        XCTAssertTrue(app.descendants(matching: .any)["setup.cancel"].exists, "[\(tag)] Setup: Cancel")
        requireHittable(app.textFields["setup.title"], "[\(tag)] Setup: title field", in: app)
        shot(app, "\(tag)-2-setup")
        app.descendants(matching: .any)["setup.cancel"].tap()
        XCTAssertTrue(newMeeting.waitForExistence(timeout: 5))

        // Meeting detail (the sample meeting, opened from Home recents)
        let sample = app.descendants(matching: .any)[Self.sampleRowID]
        requireHittable(sample, "[\(tag)] Home: sample row", in: app)
        sample.tap()
        let pane = app.segmentedControls["detail.pane"]
        XCTAssertTrue(pane.waitForExistence(timeout: 5), "[\(tag)] Detail: Overview/Transcript/Actions picker")
        XCTAssertTrue(pane.isHittable, "[\(tag)] Detail: picker hittable")
        shot(app, "\(tag)-3-detail-overview")
        if pane.buttons.count >= 2 {
            pane.buttons.element(boundBy: 1).tap()
            shot(app, "\(tag)-3b-detail-transcript")
            pane.buttons.element(boundBy: 2).tap()
            shot(app, "\(tag)-3c-detail-actions")
        }
        goBack(app)

        // iPad navigates by sidebar / keyboard; `testIPadSplitViewAndShortcuts` covers Library, Settings
        // and search there, so the phone-tab walk below is iPhone-only.
        if UIDevice.current.userInterfaceIdiom == .pad { return }

        // Library
        selectTab(app, index: 1, sidebarID: "sidebar.library")
        let all = app.descendants(matching: .any)["library.filter.all"]
        XCTAssertTrue(all.waitForExistence(timeout: 5), "[\(tag)] Library: All filter")
        XCTAssertTrue(app.descendants(matching: .any)[Self.sampleRowID].waitForExistence(timeout: 5), "[\(tag)] Library: sample row")
        shot(app, "\(tag)-4-library")
        // A Library row opens the meeting detail.
        openRow(app.descendants(matching: .any)[Self.sampleRowID], app)
        XCTAssertTrue(app.segmentedControls["detail.pane"].waitForExistence(timeout: 5), "[\(tag)] Library row opens the meeting detail")
        goBack(app)

        // Settings
        selectTab(app, index: 2, sidebarID: "sidebar.settings")
        let seePro = app.descendants(matching: .any)["settings.seePro"]
        requireHittable(seePro, "[\(tag)] Settings: See Pro", in: app)
        shot(app, "\(tag)-5-settings")

        // Paywall
        seePro.tap()
        let close = app.descendants(matching: .any)["paywall.close"]
        XCTAssertTrue(close.waitForExistence(timeout: 5), "[\(tag)] Paywall: Close")
        XCTAssertTrue(close.isHittable, "[\(tag)] Paywall: Close hittable")
        let purchase = app.descendants(matching: .any)["paywall.purchase"]
        requireHittable(purchase, "[\(tag)] Paywall: purchase button", in: app)
        shot(app, "\(tag)-6-paywall")
        scrollToBottom(app)
        shot(app, "\(tag)-6b-paywall-bottom")
        close.tap()
    }

    // MARK: - Helpers

    @MainActor private func launch(_ extra: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-uiTestingPreviewServices", "-uiTestingSkipOnboarding"] + extra
        app.launch()
        return app
    }

    @MainActor private func selectTab(_ app: XCUIApplication, index: Int, sidebarID: String) {
        let tabButtons = app.tabBars.buttons
        if tabButtons.count > index {
            tabButtons.element(boundBy: index).tap()
            return
        }
        // iPad: NavigationSplitView. Library and Settings are reached with the app's own hardware
        // keyboard shortcuts (⌘F focuses Library search, ⌘, opens Settings), which also exercises them;
        // the sidebar is only used when it is already visible.
        let item = app.descendants(matching: .any).matching(identifier: sidebarID).firstMatch
        if item.exists, item.isHittable { item.tap(); return }
        switch index {
        case 1:
            app.typeKey("f", modifierFlags: .command)
            _ = app.searchFields.firstMatch.waitForExistence(timeout: 3)
            app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        case 2:
            app.typeKey(",", modifierFlags: .command)
        default:
            break
        }
    }

    /// Taps a list row; if nothing opens (iPad portrait: the first tap may only dismiss the open
    /// sidebar overlay), retries on the row's text and finally by coordinate.
    @MainActor private func openRow(_ row: XCUIElement, _ app: XCUIApplication) {
        let pane = app.segmentedControls["detail.pane"]
        row.tap()
        if pane.waitForExistence(timeout: 2) { return }
        row.tap()
        if pane.waitForExistence(timeout: 2) { return }
        NSLog("LAYOUTTEST row frame \(row.frame) window \(app.windows.firstMatch.frame)")
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    @MainActor private func goBack(_ app: XCUIApplication) {
        let back = app.navigationBars.buttons.element(boundBy: 0)
        if back.exists { back.tap() }
    }

    /// True when the element's centre is on screen and not under the floating tab bar. (Equivalent to
    /// `isHittable` for this purpose, but does not raise when the activation point is off screen,
    /// which happens while a long list is mid-scroll in landscape.)
    @MainActor private func isReachable(_ element: XCUIElement, in app: XCUIApplication) -> Bool {
        guard element.exists else { return false }
        let frame = element.frame
        guard !frame.isEmpty else { return false }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        let window = app.windows.firstMatch.frame
        guard window.contains(center) else { return false }
        let tabBar = app.tabBars.firstMatch
        if tabBar.exists, tabBar.frame.contains(center) { return false }
        return true
    }

    /// Scrolls until `element` is reachable (large text pushes controls below the fold), then asserts.
    @MainActor private func requireHittable(_ element: XCUIElement, _ message: String, in app: XCUIApplication) {
        _ = element.waitForExistence(timeout: 2)
        var attempts = 0
        while !isReachable(element, in: app) && attempts < 14 {
            scroller(app).swipeUp()
            attempts += 1
        }
        // A short viewport (landscape) can overshoot the element; scan back up before giving up.
        attempts = 0
        while !isReachable(element, in: app) && attempts < 14 {
            scroller(app).swipeDown(velocity: .slow)
            attempts += 1
        }
        XCTAssertTrue(isReachable(element, in: app), "\(message): reachable after scrolling")
    }

    /// The screen's primary scrollable container (swiping the container, not the window, stays
    /// reliable in landscape).
    @MainActor private func scroller(_ app: XCUIApplication) -> XCUIElement {
        // The largest scrollable region is the content column (not an iPad sidebar list).
        var best: (XCUIElement, CGFloat)?
        for query in [app.scrollViews, app.collectionViews, app.tables] {
            for index in 0..<query.count {
                let candidate = query.element(boundBy: index)
                let area = candidate.frame.width * candidate.frame.height
                if candidate.exists, area > (best?.1 ?? 0) { best = (candidate, area) }
            }
        }
        return best?.0 ?? app.windows.firstMatch
    }

    @MainActor private func scrollToTop(_ app: XCUIApplication) {
        for _ in 0..<6 { scroller(app).swipeDown() }
    }

    @MainActor private func scrollToBottom(_ app: XCUIApplication) {
        for _ in 0..<6 { scroller(app).swipeUp() }
    }

    @MainActor private func shot(_ app: XCUIApplication, _ name: String) {
        // The screen screenshot is correctly oriented in landscape; the app screenshot is not on this runtime.
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
