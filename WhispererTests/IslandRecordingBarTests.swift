//
//  IslandRecordingBarTests.swift
//  WhispererTests
//
//  Renders the real recording bar and measures, in pixels, the space between its edges and its
//  first and last marks. TEST_RUNNER_ISLAND_SNAPSHOT=<dir> also writes the pictures.
//

import XCTest
import SwiftUI
@testable import whisperer

@MainActor
final class IslandRecordingBarTests: XCTestCase {
    private static var keepAlive: [AnyObject] = []
    private let height = IslandGeometryProvider.C.peekHeight

    func testEdgeInsetsMatchOnBothSides() throws {
        for (clock, paused) in [("0:32", false), ("8:08", true), ("48:59", false), ("1:11:11", false)] {
            let width = IslandNubMetrics.width(clockText: clock)
            let rep = try render(bar(clock, paused: paused), width: width)
            let insets = try XCTUnwrap(inkInsets(rep, width: width))
            XCTAssertEqual(insets.leading, insets.trailing, accuracy: 1, "\(clock): \(insets)")
            XCTAssertGreaterThanOrEqual(insets.leading, 11, "\(clock): \(insets)")
            XCTAssertGreaterThanOrEqual(insets.trailing, 11, "\(clock): \(insets)")
        }
    }

    func testRowFitsInsideTheBar() {
        for clock in ["0:00", "88:88", "8:88:88"] {
            let hosting = NSHostingView(rootView: bar(clock, paused: false).fixedSize(horizontal: true, vertical: false))
            Self.keepAlive.append(hosting)
            XCTAssertLessThanOrEqual(hosting.fittingSize.width, IslandNubMetrics.width(clockText: clock) + 0.5, clock)
        }
    }

    func testWidthIgnoresWhichDigitsAreShowing() {
        XCTAssertEqual(IslandNubMetrics.width(clockText: "1:11"), IslandNubMetrics.width(clockText: "8:08"))
    }

    func testCapsuleSnapshot() throws {
        guard let dir = ProcessInfo.processInfo.environment["ISLAND_SNAPSHOT"] else {
            throw XCTSkip("set TEST_RUNNER_ISLAND_SNAPSHOT=<dir>")
        }
        let rows = VStack(spacing: 10) {
            ForEach(["0:32", "48:59", "1:11:11"], id: \.self) { clock in
                self.bar(clock, paused: false)
                    .frame(width: IslandNubMetrics.width(clockText: clock), height: self.height)
                    .background(Color(red: 0.078, green: 0.078, blue: 0.169))
                    .clipShape(Capsule(style: .continuous))
                    .overlay(Capsule(style: .continuous).strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75)
                        .allowsHitTesting(false))
            }
        }
        .padding(16)
        .background(Color(white: 0.45))
        let renderer = ImageRenderer(content: rows)
        renderer.scale = 4
        let image = try XCTUnwrap(renderer.cgImage)
        try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: dir).appendingPathComponent("capsules.png"))
    }

    private func bar(_ clock: String, paused: Bool) -> IslandRecordingBar {
        IslandRecordingBar(clockText: clock, capture: paused ? .paused : .recording,
                           isPaused: paused, isMuted: false, level: 0)
    }

    private func render(_ bar: IslandRecordingBar, width: CGFloat) throws -> NSBitmapImageRep {
        let view = bar
            .frame(width: width, height: height)
            .background(Color(red: 0.078, green: 0.078, blue: 0.169))
            .environment(\.colorScheme, .dark)
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: CGRect(x: 40, y: 40, width: width, height: height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.orderFrontRegardless()
        Self.keepAlive += [hosting, window]
        let until = Date().addingTimeInterval(0.6)
        while Date() < until { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02)) }

        let scale = 4
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(width) * scale, pixelsHigh: Int(height) * scale,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = NSSize(width: CGFloat(Int(width)), height: height)
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        if let dir = ProcessInfo.processInfo.environment["ISLAND_SNAPSHOT"] {
            let name = "bar-\(Int(width))-\(bar.clockText.replacingOccurrences(of: ":", with: "")).png"
            try rep.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
        }
        return rep
    }

    /// Distance in points from each edge to the first column that differs from the background.
    private func inkInsets(_ rep: NSBitmapImageRep, width: CGFloat) -> (leading: CGFloat, trailing: CGFloat)? {
        guard let background = rep.colorAt(x: 1, y: 1) else { return nil }
        let columns = (0..<rep.pixelsWide).filter { x in
            (0..<rep.pixelsHigh).contains { y in
                guard let c = rep.colorAt(x: x, y: y) else { return false }
                return abs(c.redComponent - background.redComponent)
                    + abs(c.greenComponent - background.greenComponent)
                    + abs(c.blueComponent - background.blueComponent) > 0.25
            }
        }
        guard let first = columns.first, let last = columns.last else { return nil }
        let scale = CGFloat(rep.pixelsWide) / CGFloat(Int(width))
        return (CGFloat(first) / scale, CGFloat(rep.pixelsWide - 1 - last) / scale)
    }
}
