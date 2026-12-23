//
//  QuickSearchSettingsCard.swift
//  Whisperer
//
//  Settings → Quick Search: turn it on, see the shortcut, record another one.
//

import Carbon.HIToolbox
import SwiftUI

struct QuickSearchSettingsCard: View {
    let colorScheme: ColorScheme
    @ObservedObject private var controller = QuickSearchController.shared
    @State private var recording = false
    @State private var problem: String?
    @State private var monitor: Any?

    var body: some View {
        SettingsCard(colorScheme: colorScheme) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    SettingsSectionHeader(icon: "magnifyingglass", title: "Quick Search", colorScheme: colorScheme,
                                          color: WhispererColors.accentBlue)
                    Spacer()
                    Toggle("Quick Search shortcut", isOn: Binding(
                        get: { controller.shortcut.isEnabled },
                        set: { var value = controller.shortcut; value.isEnabled = $0; controller.update(value) }))
                        .toggleStyle(.switch).labelsHidden()
                }

                SettingsRow(colorScheme: colorScheme) {
                    HStack(spacing: 10) {
                        if recording {
                            Text("Press the new shortcut…  esc cancels")
                                .font(.system(size: 13, weight: .medium)).foregroundColor(.orange)
                        } else {
                            ForEach(controller.shortcut.keyCaps, id: \.self) { QuickKeyCap($0) }
                        }
                        Spacer()
                        if !recording, controller.shortcut.keyCode != QuickSearchShortcut.defaultShortcut.keyCode
                            || controller.shortcut.modifierFlags != QuickSearchShortcut.defaultShortcut.modifierFlags {
                            textButton("Use ⌥⌘K", id: "reset") {
                                var value = QuickSearchShortcut.defaultShortcut
                                value.isEnabled = controller.shortcut.isEnabled
                                apply(value)
                            }
                        }
                        textButton(recording ? "Cancel" : "Change", id: "change") {
                            if recording { stop() } else { start() }
                        }
                        textButton("Try it", id: "try") { controller.show() }
                    }
                }
                .opacity(controller.shortcut.isEnabled ? 1 : 0.5)

                if let problem = problem ?? (controller.registrationFailed
                    ? "Another app is holding this shortcut. Choose a different one." : nil) {
                    Text(problem).font(.system(size: 12)).foregroundColor(.orange)
                }

                Text(AskSession.isAvailable
                    ? "Press it in any app to search your dictations, meetings and files, or to ask AI about your meetings. Inside Whisperer, ⌘K does the same."
                    : "Press it in any app to search your dictations, meetings and files. Inside Whisperer, ⌘K does the same.")
                    .font(.system(size: 12))
                    .foregroundColor(WhispererColors.secondaryText(colorScheme))
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onDisappear { if recording { stop() } }
    }

    private func textButton(_ title: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 11, weight: .medium)).foregroundColor(WhispererColors.accentBlue)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 7).fill(WhispererColors.accentBlue.opacity(0.15)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).pointerOnHover()
        .uiTestFrame("settings.quicksearch.\(id)")
    }

    private func start() {
        problem = nil
        recording = true
        controller.suspendShortcut()
        // A local monitor sees only events already bound for Whisperer's own windows.
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if Int(event.keyCode) == kVK_Escape {
                stop()
            } else {
                apply(QuickSearchShortcut(keyCode: event.keyCode,
                                          modifierFlags: event.modifierFlags.intersection([.control, .option, .shift, .command]).rawValue,
                                          isEnabled: controller.shortcut.isEnabled))
            }
            return nil
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = false
        controller.resumeShortcut()
    }

    /// Keeps recording after a refused combination, so the next press is the next try.
    private func apply(_ value: QuickSearchShortcut) {
        let check = QuickSearchShortcutCheck.check(
            value, systemHotKeys: QuickSearchShortcutCheck.enabledSystemHotKeys(), ownShortcuts: ownShortcuts())
        problem = check.message
        guard check == .ok else { return }
        // A modifiers-only dictation shortcut starts recording as soon as those keys are down.
        let dictation = ShortcutConfig.load()
        let held = dictation.modifiers.intersection([.control, .option, .shift, .command])
        if dictation.keyCode == 0, !dictation.useFnKey, !held.isEmpty, value.modifiers.isSuperset(of: held) {
            problem = "Dictation starts when you hold \(dictation.displayString), so this would start it too."
            return
        }
        controller.update(value)
        if recording { stop() }
    }

    private func ownShortcuts() -> [(name: String, keyCode: UInt16, carbonModifiers: UInt32)] {
        var list: [(String, UInt16, UInt32)] = [("the transcription picker", UInt16(kVK_ANSI_V), UInt32(optionKey))]
        let dictation = ShortcutConfig.load()
        if dictation.keyCode != 0 {
            list.append(("dictation", dictation.keyCode,
                         QuickSearchShortcut(keyCode: dictation.keyCode, modifierFlags: dictation.modifierFlags).carbonModifiers))
        }
        let rewrite = RewriteShortcutConfig.load()
        if rewrite.isEnabled {
            list.append(("rewrite", rewrite.keyCode,
                         QuickSearchShortcut(keyCode: rewrite.keyCode, modifierFlags: rewrite.modifierFlags).carbonModifiers))
        }
        return list.map { (name: $0.0, keyCode: $0.1, carbonModifiers: $0.2) }
    }
}
