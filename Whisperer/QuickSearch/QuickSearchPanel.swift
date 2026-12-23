//
//  QuickSearchPanel.swift
//  Whisperer
//
//  The floating panel, the controller that summons it from anywhere, and the hand-off into the Workspace.
//

import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

/// Takes the keyboard without activating Whisperer, so the app the user was in stays frontmost and can be
/// pasted into.
final class QuickSearchPanel: NSPanel {
    var onKey: (QuickSearchModel.Key) -> Bool = { _ in false }

    static let size = NSSize(width: 880, height: 580)

    init(content: NSView) {
        super.init(contentRect: NSRect(origin: .zero, size: Self.size),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .utilityWindow
        contentView = content
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Clicking anywhere else puts the panel away, as Spotlight does.
    override func resignKey() {
        super.resignKey()
        orderOut(nil)
    }

    /// Only this window's own key events are read here; nothing is monitored.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, handle(event) { return }
        super.sendEvent(event)
    }

    private func handle(_ event: NSEvent) -> Bool {
        // An input method composing a word (Hebrew, Chinese…) owns Return, arrows and Escape.
        let editor = firstResponder as? NSTextView
        if editor?.hasMarkedText() == true { return false }

        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let command = flags.contains(.command)
        switch Int(event.keyCode) {
        case kVK_UpArrow where flags.isEmpty: return onKey(.up)
        case kVK_DownArrow where flags.isEmpty: return onKey(.down)
        case kVK_Tab where !command: return onKey(.tab(backwards: flags.contains(.shift)))
        case kVK_Return, kVK_ANSI_KeypadEnter: return onKey(.enter(command: command, shift: flags.contains(.shift)))
        case kVK_Escape: return onKey(.escape)
        default: break
        }
        guard flags == .command else { return false }
        // The app is not active, so its Edit menu never sees these.
        let selector: Selector
        switch Int(event.keyCode) {
        case kVK_ANSI_C:
            if (editor?.selectedRange().length ?? 0) == 0, onKey(.copy) { return true }
            selector = #selector(NSText.copy(_:))
        case kVK_ANSI_V: selector = #selector(NSText.paste(_:))
        case kVK_ANSI_X: selector = #selector(NSText.cut(_:))
        case kVK_ANSI_A: selector = #selector(NSText.selectAll(_:))
        default: return false
        }
        return firstResponder?.tryToPerform(selector, with: nil) ?? false
    }
}

/// Which Workspace page someone outside it asked for. Published rather than posted, because a Workspace
/// window created by the request subscribes only after it.
@MainActor
final class WorkspaceRouter: ObservableObject {
    static let shared = WorkspaceRouter()
    @Published var requested: HistorySidebarItem?
}

@MainActor
final class QuickSearchController: ObservableObject {
    static let shared = QuickSearchController()

    @Published private(set) var shortcut = QuickSearchShortcut.load()
    /// Set when macOS refused to register the shortcut.
    @Published private(set) var registrationFailed = false

    let model = QuickSearchModel()
    private let hotKey = QuickSearchHotKey()
    private let injector = TextInjector()
    private var panel: QuickSearchPanel?
    private lazy var meetingSession = MeetingSession()

    private init() {
        model.onClose = { [weak self] in self?.hide() }
        model.onOpen = { [weak self] hit, terms in self?.open(hit, terms: terms) }
        model.onPaste = { [weak self] text in self?.paste(text) }
    }

    func start() {
        hotKey.onPress = { [weak self] in self?.toggle() }
        register()
    }

    // MARK: Shortcut

    func update(_ value: QuickSearchShortcut) {
        shortcut = value
        value.save()
        register()
    }

    /// While Settings records a new combination, the current one must reach the recorder.
    func suspendShortcut() { hotKey.unregister() }
    func resumeShortcut() { register() }

    private func register() {
        registrationFailed = !hotKey.register(shortcut)
    }

    // MARK: Panel

    func toggle() {
        if panel?.isVisible == true { hide() } else { show() }
    }

    func show() {
        injector.captureTargetApp()
        let panel = panel ?? makePanel()
        self.panel = panel
        model.reset()
        position(panel)
        panel.makeKeyAndOrderFront(nil)
    }

    func hide() {
        panel?.orderOut(nil)
    }

    private func makePanel() -> QuickSearchPanel {
        let host = NSHostingView(rootView: QuickSearchView(model: model))
        host.sizingOptions = []
        let panel = QuickSearchPanel(content: host)
        panel.onKey = { [weak model] key in model?.handle(key) ?? false }
        return panel
    }

    /// Upper centre of the screen the pointer is on.
    private func position(_ panel: NSPanel) {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { return }
        let area = screen.visibleFrame
        let size = NSSize(width: min(QuickSearchPanel.size.width, area.width - 32),
                          height: min(QuickSearchPanel.size.height, area.height - 32))
        let origin = NSPoint(x: area.midX - size.width / 2,
                             y: max(area.minY + 16, area.maxY - size.height - area.height * 0.12))
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
    }

    // MARK: Results

    private func open(_ hit: QuickHit, terms: [String]) {
        hide()
        if let action = hit.action { return perform(action) }
        guard let recording = hit.recording else { return }
        openRecording(recording, time: hit.time, terms: terms)
    }

    func openRecording(_ id: RecordingID, time: Double?, terms: [String] = []) {
        hide()
        let workspace = RecordingsWorkspaceModel.shared
        workspace.open(id)
        workspace.pendingReveal = .init(id: id, time: time, terms: terms)
        showWorkspace(.recordings)
    }

    func showWorkspace(_ item: HistorySidebarItem) {
        hide()
        WorkspaceRouter.shared.requested = item
        HistoryWindowManager.shared.showWindow()
    }

    private func perform(_ action: QuickAction) {
        switch action {
        case .startMeeting:
            showWorkspace(.recordings)
            if ProAccess.allows(.meetings) {
                RecordingStarter.startMeeting(session: AppState.shared.activeMeetingSession ?? meetingSession)
            } else {
                // As "Meeting or call" does in the New menu: Apple's purchase sheet names the price.
                Task { try? await StoreManager.shared.purchase() }
            }
        case .transcribeFile:
            RecordingsWorkspaceModel.shared.isImporting = true
            showWorkspace(.recordings)
        case .openDictionary: showWorkspace(.dictionary)
        case .openWorkspace: showWorkspace(.recordings)
        case .openSettings: showWorkspace(.settings)
        }
    }

    /// Into the app the user was in. The App Store build (and a build without Accessibility) copies instead.
    private func paste(_ text: String) {
        hide()
        Task { [injector] in
            do { try await injector.insertText(text) }
            catch { Logger.warning("Quick Search paste failed: \(error.localizedDescription)", subsystem: .textInjection) }
        }
    }
}
