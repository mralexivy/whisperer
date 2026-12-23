//
//  MenuBarFooterTests.swift
//  WhispererTests
//
//  The popover's footer must fit the popover: a row too wide is clipped on both sides.
//

import XCTest
import SwiftUI
@testable import whisperer

@MainActor
final class MenuBarFooterTests: XCTestCase {
    private static var keepAlive: [AnyObject] = []

    func testRowFitsThePopover() throws {
        let hosting = NSHostingView(rootView: MenuBarFooter().fixedSize(horizontal: true, vertical: false))
        Self.keepAlive.append(hosting)
        XCTAssertLessThanOrEqual(hosting.fittingSize.width, MeetingRecordingStrip.popoverWidth)

        if let dir = ProcessInfo.processInfo.environment["STRIP_SNAPSHOT"] {
            let renderer = ImageRenderer(content: MenuBarFooter().frame(width: MeetingRecordingStrip.popoverWidth)
                .environment(\.colorScheme, .dark))
            renderer.scale = 2
            try NSBitmapImageRep(cgImage: XCTUnwrap(renderer.cgImage)).representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent("footer.png"))
        }
    }
}
