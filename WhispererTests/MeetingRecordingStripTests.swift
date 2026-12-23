//
//  MeetingRecordingStripTests.swift
//  WhispererTests
//
//  The popover's recording line must fit the popover and keep the same side inset as the rest of
//  it. TEST_RUNNER_STRIP_SNAPSHOT=<dir> also writes the picture.
//

import XCTest
import SwiftUI
@testable import whisperer

@MainActor
final class MeetingRecordingStripTests: XCTestCase {
    private static var keepAlive: [AnyObject] = []

    func testRowFitsWithEveryButtonShowing() throws {
        try withHiddenBar { session in
            let hosting = NSHostingView(rootView: MeetingRecordingStrip(session: session)
                .fixedSize(horizontal: true, vertical: false))
            Self.keepAlive.append(hosting)
            XCTAssertLessThanOrEqual(hosting.fittingSize.width, MeetingRecordingStrip.popoverWidth)
        }
    }

    func testSideInsetsMatchThePopover() throws {
        try withHiddenBar { session in
            let width = MeetingRecordingStrip.popoverWidth
            let hosting = NSHostingView(rootView: MeetingRecordingStrip(session: session)
                .frame(width: width)
                .background(Color(red: 0.047, green: 0.047, blue: 0.102))
                .environment(\.colorScheme, .dark))
            let size = NSSize(width: width, height: hosting.fittingSize.height)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = hosting
            window.orderFrontRegardless()
            Self.keepAlive += [hosting, window]
            let until = Date().addingTimeInterval(0.6)
            while Date() < until { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02)) }

            let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            if let dir = ProcessInfo.processInfo.environment["STRIP_SNAPSHOT"] {
                try rep.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: dir).appendingPathComponent("strip.png"))
            }

            let background = try XCTUnwrap(rep.colorAt(x: 1, y: 1))
            // The bottom rows hold the full-width divider.
            let columns = (0..<rep.pixelsWide).filter { x in
                (0..<rep.pixelsHigh - 6).contains { y in
                    guard let c = rep.colorAt(x: x, y: y) else { return false }
                    return abs(c.redComponent - background.redComponent)
                        + abs(c.greenComponent - background.greenComponent)
                        + abs(c.blueComponent - background.blueComponent) > 0.09
                }
            }
            let scale = CGFloat(rep.pixelsWide) / width
            let leading = CGFloat(try XCTUnwrap(columns.first)) / scale
            let trailing = CGFloat(rep.pixelsWide - 1 - (try XCTUnwrap(columns.last))) / scale
            XCTAssertEqual(leading, MeetingRecordingStrip.sideInset, accuracy: 1)
            XCTAssertEqual(trailing, MeetingRecordingStrip.sideInset, accuracy: 1)
        }
    }

    /// The bar hidden and the window closed is the widest row: three buttons.
    private func withHiddenBar(_ body: (MeetingSession) throws -> Void) throws {
        let appState = AppState.shared
        let saved = appState.meetingIndicatorHidden
        defer { appState.meetingIndicatorHidden = saved }
        appState.meetingIndicatorHidden = true
        try XCTSkipIf(appState.meetingWindowIsVisible, "a meeting window is open")
        let session = MeetingSession()
        Self.keepAlive.append(session)
        try body(session)
    }
}
