//
//  WorkspaceSidebarTests.swift
//  WhispererTests
//
//  The Workspace sidebar's two widths: when it starts collapsed, that the user's own choice wins and
//  is remembered, and, in a real window with real clicks, that the collapse button and the icons work
//  and that the icons stay exactly where they were when the labels fold away.
//

import AppKit
import SwiftUI
import XCTest
@testable import whisperer

final class WorkspaceSidebarModeTests: XCTestCase {

    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() {
        suite = "sidebar-mode-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }
    override func tearDown() { defaults.removePersistentDomain(forName: suite) }

    func testNarrowWindowStartsAsARailUntilTheUserChooses() {
        XCTAssertTrue(WorkspaceSidebarMode.isCollapsed(userChoice: nil, windowWidth: 1070))
        XCTAssertFalse(WorkspaceSidebarMode.isCollapsed(userChoice: nil, windowWidth: 1100), "the default window keeps the full sidebar")
        XCTAssertFalse(WorkspaceSidebarMode.isCollapsed(userChoice: nil, windowWidth: 1600))
        XCTAssertFalse(WorkspaceSidebarMode.isCollapsed(userChoice: nil, windowWidth: 0), "not measured yet: no flash of the rail")
    }

    func testTheUsersChoiceBeatsTheWindowWidth() {
        XCTAssertFalse(WorkspaceSidebarMode.isCollapsed(userChoice: false, windowWidth: 900))
        XCTAssertTrue(WorkspaceSidebarMode.isCollapsed(userChoice: true, windowWidth: 2000))
    }

    func testChoiceIsStoredAndNilWhenNeverMade() {
        XCTAssertNil(WorkspaceSidebarMode.storedChoice(in: defaults))
        WorkspaceSidebarMode.store(true, in: defaults)
        XCTAssertEqual(WorkspaceSidebarMode.storedChoice(in: defaults), true)
        WorkspaceSidebarMode.store(false, in: defaults)
        XCTAssertEqual(WorkspaceSidebarMode.storedChoice(in: defaults), false, "an explicit expand is a choice too")
    }

    func testWidths() {
        XCTAssertEqual(WorkspaceSidebarMode.width(collapsed: false), 220)
        XCTAssertEqual(WorkspaceSidebarMode.width(collapsed: true), 68)
        XCTAssertLessThan(WorkspaceSidebarMode.minWindowWidth(collapsed: true), WorkspaceSidebarMode.minWindowWidth(collapsed: false))
        XCTAssertLessThan(WorkspaceSidebarMode.autoCollapseBelow, WorkspaceSidebarMode.minWindowWidth(collapsed: false) + 100,
                          "a window near the full sidebar's minimum is the one that collapses")
    }

    func testCompactNumbers() {
        XCTAssertEqual(WorkspaceSidebar.compact(999), "999")
        XCTAssertEqual(WorkspaceSidebar.compact(1_500), "1.5K")
    }
}

@MainActor
final class WorkspaceSidebarClickTests: XCTestCase {

    private static var keepAlive: [AnyObject] = []
    private var window: NSWindow!
    private var scope = ""

    private struct Harness: View {
        @State var selection: HistorySidebarItem = .recordings
        @State var collapsed = false
        let probe: Probe
        var body: some View {
            HStack(spacing: 0) {
                WorkspaceSidebar(selection: $selection, collapsed: collapsed, statistics: nil, onToggle: { collapsed.toggle() })
                Color.clear
            }
            .frame(width: 600, height: 700)
            .onChange(of: selection) { _, new in probe.selection = new }
            .onChange(of: collapsed) { _, new in probe.collapsed = new }
        }
    }
    @MainActor final class Probe { var selection: HistorySidebarItem = .recordings; var collapsed = false }
    private var probe: Probe!

    override func setUp() async throws {
        scope = "sidebar-\(UUID().uuidString)"
        probe = Probe()
        let host = NSHostingView(rootView: Harness(probe: probe).environment(\.uiTestScope, scope))
        host.frame = NSRect(x: 0, y: 0, width: 600, height: 700)
        window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.appearance = NSAppearance(named: .darkAqua)
        window.makeKeyAndOrderFront(nil)
        Self.keepAlive += [window, host, probe]
        pump(0.6)
    }

    override func tearDown() async throws { window?.orderOut(nil) }

    private func pump(_ seconds: TimeInterval) {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
    }

    private func frame(_ id: String) -> CGRect? { UITestFrames.frames[UITestFrames.key(scope: scope, id: id)] }

    private func click(_ id: String) throws {
        pump(0.3)
        let f = try XCTUnwrap(frame(id), "no frame for \(id)")
        let point = NSPoint(x: f.midX, y: (window.contentView?.bounds.height ?? 0) - f.midY)
        for (type, hold) in [(NSEvent.EventType.mouseMoved, 0.08), (.leftMouseDown, 0.08), (.leftMouseUp, 0.05)] {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            pump(hold)
        }
        pump(0.6)
    }

    func testCollapseAndExpandWithTheButton() throws {
        let full = try XCTUnwrap(frame("workspace.nav.Recordings"))
        XCTAssertEqual(full.width, 220 - 24, accuracy: 1, "the full sidebar's rows span its width")

        try click("workspace.sidebar.toggle")
        XCTAssertTrue(probe.collapsed)
        let rail = try XCTUnwrap(frame("workspace.nav.Recordings"))
        XCTAssertEqual(rail.width, 68 - 24, accuracy: 1, "the rail's rows are 44pt wide")
        XCTAssertEqual(rail.minX, full.minX, accuracy: 0.5, "the icons do not move when the labels fold away")
        XCTAssertEqual(rail.minY, full.minY, accuracy: 0.5)

        try click("workspace.sidebar.toggle")
        XCTAssertFalse(probe.collapsed)
        XCTAssertEqual(try XCTUnwrap(frame("workspace.nav.Recordings")).width, full.width, accuracy: 1)
    }

    func testEveryItemIsReachableAndSelectableInTheRail() throws {
        try click("workspace.sidebar.toggle")
        for item in HistorySidebarItem.visibleItems {
            XCTAssertNotNil(frame("workspace.nav.\(item.rawValue)"), "\(item.rawValue) is in the rail")
        }
        try click("workspace.nav.Calendar")
        XCTAssertEqual(probe.selection, .calendar, "an icon in the rail selects its page")
        try click("workspace.nav.Settings")
        XCTAssertEqual(probe.selection, .settings)
    }

    func testItemsAreReachableInTheFullSidebarToo() throws {
        try click("workspace.nav.Dictionary")
        XCTAssertEqual(probe.selection, .dictionary)
    }
}
