//
//  QuickSearchShortcut.swift
//  Whisperer
//
//  The system-wide Quick Search shortcut: what it is, what it may not be, and its Carbon registration.
//  `RegisterEventHotKey` only — no event taps and no keystroke monitoring (Guideline 2.4.5).
//

import AppKit
import Carbon.HIToolbox

nonisolated struct QuickSearchShortcut: Codable, Equatable, Sendable {
    var keyCode: UInt16
    var modifierFlags: UInt
    var isEnabled: Bool = true

    /// ⌥⌘K: easy to reach, and unused by macOS.
    static let defaultShortcut = QuickSearchShortcut(
        keyCode: UInt16(kVK_ANSI_K),
        modifierFlags: NSEvent.ModifierFlags([.option, .command]).rawValue)

    static let storageKey = "quickSearchShortcut"

    static func load(from defaults: UserDefaults = .standard) -> QuickSearchShortcut {
        guard let data = defaults.data(forKey: storageKey),
              let value = try? JSONDecoder().decode(QuickSearchShortcut.self, from: data) else { return .defaultShortcut }
        return value
    }

    func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.storageKey) }
    }

    var modifiers: NSEvent.ModifierFlags {
        NSEvent.ModifierFlags(rawValue: modifierFlags).intersection([.control, .option, .shift, .command])
    }

    var carbonModifiers: UInt32 {
        var value = 0
        if modifiers.contains(.command) { value |= cmdKey }
        if modifiers.contains(.option) { value |= optionKey }
        if modifiers.contains(.control) { value |= controlKey }
        if modifiers.contains(.shift) { value |= shiftKey }
        return UInt32(value)
    }

    var keyCaps: [String] {
        var parts: [String] = []
        if modifiers.contains(.control) { parts.append("⌃") }
        if modifiers.contains(.option) { parts.append("⌥") }
        if modifiers.contains(.shift) { parts.append("⇧") }
        if modifiers.contains(.command) { parts.append("⌘") }
        parts.append(keyCodeToDisplayString(keyCode))
        return parts
    }

    var displayString: String { keyCaps.joined() }

    func sameKeys(keyCode: UInt16, carbonModifiers: UInt32) -> Bool {
        self.keyCode == keyCode && self.carbonModifiers == carbonModifiers
    }
}

// MARK: - Conflicts

/// Why a combination cannot be Quick Search's. Pure, so every rule is testable.
nonisolated enum QuickSearchShortcutCheck: Equatable {
    case ok
    case needsModifier
    case usedByMacOS(String)
    case usedByWhisperer(String)

    var message: String? {
        switch self {
        case .ok: return nil
        case .needsModifier: return "Use ⌘, ⌥ or ⌃ together with a key."
        case .usedByMacOS(let what): return "macOS already uses this for \(what). Pick another combination."
        case .usedByWhisperer(let what): return "Whisperer already uses this for \(what). Pick another combination."
        }
    }

    /// `systemHotKeys` are the ones macOS reports as switched on; `ownShortcuts` are Whisperer's other ones.
    static func check(_ shortcut: QuickSearchShortcut,
                      systemHotKeys: [(keyCode: UInt16, carbonModifiers: UInt32)] = [],
                      ownShortcuts: [(name: String, keyCode: UInt16, carbonModifiers: UInt32)] = []) -> QuickSearchShortcutCheck {
        guard !shortcut.modifiers.intersection([.command, .option, .control]).isEmpty else { return .needsModifier }
        if let own = ownShortcuts.first(where: { shortcut.sameKeys(keyCode: $0.keyCode, carbonModifiers: $0.carbonModifiers) }) {
            return .usedByWhisperer(own.name)
        }
        if let known = wellKnown.first(where: { shortcut.sameKeys(keyCode: UInt16($0.key), carbonModifiers: UInt32($0.mods)) }) {
            return .usedByMacOS(known.name)
        }
        if systemHotKeys.contains(where: { shortcut.sameKeys(keyCode: $0.keyCode, carbonModifiers: $0.carbonModifiers) }) {
            return .usedByMacOS("a system shortcut")
        }
        return .ok
    }

    /// Combinations every Mac app relies on, which `CopySymbolicHotKeys` does not list, plus the system ones
    /// worth naming.
    private static let wellKnown: [(key: Int, mods: Int, name: String)] = {
        var list: [(Int, Int, String)] = [
            (kVK_Space, cmdKey, "Spotlight"),
            (kVK_Space, cmdKey | optionKey, "Finder search"),
            (kVK_Space, cmdKey | controlKey, "the emoji picker"),
            (kVK_Space, controlKey, "switching input source"),
            (kVK_Space, controlKey | optionKey, "switching input source"),
            (kVK_Tab, cmdKey, "switching apps"),
            (kVK_Escape, cmdKey | optionKey, "Force Quit"),
            (kVK_ANSI_Q, cmdKey | controlKey, "Lock Screen"),
            (kVK_ANSI_D, cmdKey | optionKey, "hiding the Dock"),
            (kVK_ANSI_H, cmdKey | optionKey, "Hide Others"),
            (kVK_ANSI_M, cmdKey | optionKey, "Minimize All"),
            (kVK_ANSI_3, cmdKey | shiftKey, "screenshots"),
            (kVK_ANSI_4, cmdKey | shiftKey, "screenshots"),
            (kVK_ANSI_5, cmdKey | shiftKey, "screenshots"),
        ]
        let editing: [(Int, String)] = [
            (kVK_ANSI_A, "Select All"), (kVK_ANSI_C, "Copy"), (kVK_ANSI_V, "Paste"), (kVK_ANSI_X, "Cut"),
            (kVK_ANSI_Z, "Undo"), (kVK_ANSI_S, "Save"), (kVK_ANSI_F, "Find"), (kVK_ANSI_Q, "Quit"),
            (kVK_ANSI_W, "Close Window"), (kVK_ANSI_H, "Hide"), (kVK_ANSI_M, "Minimize"), (kVK_ANSI_N, "New"),
            (kVK_ANSI_O, "Open"), (kVK_ANSI_P, "Print"), (kVK_ANSI_T, "New Tab"), (kVK_ANSI_K, "search inside apps"),
        ]
        list += editing.map { ($0.0, cmdKey, $0.1) }
        return list.map { (key: $0.0, mods: $0.1, name: $0.2) }
    }()

    /// The keyboard shortcuts macOS currently has switched on (System Settings → Keyboard Shortcuts).
    static func enabledSystemHotKeys() -> [(keyCode: UInt16, carbonModifiers: UInt32)] {
        var unmanaged: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&unmanaged) == noErr,
              let entries = unmanaged?.takeRetainedValue() as? [[String: Any]] else { return [] }
        let relevant = UInt32(cmdKey | optionKey | controlKey | shiftKey)
        return entries.compactMap { entry in
            guard entry[kHISymbolicHotKeyEnabled] as? Bool == true,
                  let code = entry[kHISymbolicHotKeyCode] as? Int, code >= 0, code < 0xFFFF,
                  let modifiers = entry[kHISymbolicHotKeyModifiers] as? Int else { return nil }
            return (UInt16(code), UInt32(truncatingIfNeeded: modifiers) & relevant)
        }
    }
}

// MARK: - Registration

/// One Carbon hotkey, separate from dictation's listener so search works when system-wide dictation is off.
@MainActor
final class QuickSearchHotKey {
    private static let identifier: UInt32 = 10
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    var onPress: (() -> Void)?

    /// False when macOS refused the registration (another app holds it exclusively).
    @discardableResult
    func register(_ shortcut: QuickSearchShortcut) -> Bool {
        unregister()
        guard shortcut.isEnabled else { return true }
        installHandlerIfNeeded()
        let id = EventHotKeyID(signature: OSType(0x57485350), id: Self.identifier)  // "WHSP"
        let status = RegisterEventHotKey(UInt32(shortcut.keyCode), shortcut.carbonModifiers, id,
                                         GetApplicationEventTarget(), 0, &hotKey)
        if status != noErr {
            Logger.warning("Quick Search hotkey \(shortcut.displayString) not registered: \(status)", subsystem: .keyListener)
        }
        return status == noErr
    }

    func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
    }

    private func installHandlerIfNeeded() {
        guard handler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData -> OSStatus in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard status == noErr, id.id == 10 else { return OSStatus(eventNotHandledErr) }
            let owner = Unmanaged<QuickSearchHotKey>.fromOpaque(userData).takeUnretainedValue()
            // Carbon delivers application-target events on the main thread.
            MainActor.assumeIsolated { owner.onPress?() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }
}
