//
//  WhispererIOSUITests.swift
//  WhispererIOSUITests
//
//  Capture flow against in-memory services (`-uiTestingPreviewServices`):
//  onboarding → Home → New meeting → Start → Stop → Processing, plus the sample path.
//

import XCTest

final class WhispererIOSUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    private func launchApp(freshOnboarding: Bool = true) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-uiTestingPreviewServices"]
        if freshOnboarding {
            // Argument-domain overrides: onboarding not completed, consent not yet shown.
            app.launchArguments += ["-ios.onboardingCompleted", "NO", "-ios.consentReminderAcknowledged", "NO"]
        }
        app.launch()
        return app
    }

    @MainActor
    private func completeOnboarding(_ app: XCUIApplication) {
        let getStarted = app.buttons["onboarding.getStarted"]
        if getStarted.waitForExistence(timeout: 5) {
            getStarted.tap()
        }
        // The step index is persisted (resumable), so tap Continue until Done shows.
        let done = app.buttons["onboarding.done"]
        let next = app.buttons["onboarding.continue"]
        for _ in 0..<6 where !done.exists {
            if next.waitForExistence(timeout: 2) { next.tap() }
        }
        XCTAssertTrue(done.waitForExistence(timeout: 5), "Onboarding should reach the Done step")
        done.tap()
    }

    @MainActor
    func testOnboardingToRecordingToProcessing() throws {
        let app = launchApp()
        completeOnboarding(app)

        let newMeeting = app.buttons["home.newMeeting"]
        XCTAssertTrue(newMeeting.waitForExistence(timeout: 5), "Home should show New meeting")
        newMeeting.tap()

        let start = app.buttons["setup.start"]
        XCTAssertTrue(start.waitForExistence(timeout: 5), "Setup sheet should show Start")
        start.tap()

        let stop = app.buttons["capture.stop"]
        XCTAssertTrue(stop.waitForExistence(timeout: 5), "Active meeting should show Stop")
        XCTAssertTrue(app.staticTexts["capture.timer"].exists || app.otherElements["capture.timer"].exists
                      || app.descendants(matching: .any)["capture.timer"].exists)
        stop.tap()

        let processingTitle = app.descendants(matching: .any)["processing.title"]
        XCTAssertTrue(processingTitle.waitForExistence(timeout: 5), "Processing screen should appear after Stop")

        // Preview processing finishes in ~1.5 s and offers the notes.
        XCTAssertTrue(app.buttons["processing.openNotes"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testTrySampleFromOnboarding() throws {
        let app = launchApp()
        let trySample = app.buttons["onboarding.trySample"]
        guard trySample.waitForExistence(timeout: 5) else {
            throw XCTSkip("Onboarding resumed past Welcome from an earlier run")
        }
        trySample.tap()
        XCTAssertFalse(trySample.waitForExistence(timeout: 2), "Onboarding should close for the sample")
    }

    @MainActor
    func testMinimizeShowsRecordingBar() throws {
        let app = launchApp()
        completeOnboarding(app)
        app.buttons["home.newMeeting"].tap()
        app.buttons["setup.start"].tap()
        let minimize = app.buttons["capture.minimize"]
        XCTAssertTrue(minimize.waitForExistence(timeout: 5))
        minimize.tap()
        let bar = app.buttons["recordingBar.open"]
        XCTAssertTrue(bar.waitForExistence(timeout: 5), "Recording bar should appear while capture runs")
        app.buttons["recordingBar.stop"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["processing.title"].waitForExistence(timeout: 5))
    }
}
