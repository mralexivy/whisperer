//
//  CaptureIntents.swift
//  WhispererIOS
//
//  Shortcuts / Siri entry points (spec S05). They only open the app at the right
//  screen: starting the microphone stays a user action inside the app, so the
//  privacy indicator and consent reminder are always seen first.
//

import AppIntents
import Observation

/// Hand-off from an intent to the running UI. RootView observes `pending`.
@MainActor @Observable
final class IntentInbox {
    static let shared = IntentInbox()
    enum Action: Equatable { case newMeeting, quickDictation, importAudio }
    var pending: Action?
}

struct StartMeetingIntent: AppIntent {
    static let title: LocalizedStringResource = "New Meeting"
    static let description = IntentDescription("Opens Whisperer ready to record a meeting.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        IntentInbox.shared.pending = .newMeeting
        return .result()
    }
}

struct QuickDictationIntent: AppIntent {
    static let title: LocalizedStringResource = "Quick Dictation"
    static let description = IntentDescription("Opens Whisperer's quick dictation.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        IntentInbox.shared.pending = .quickDictation
        return .result()
    }
}

struct ImportAudioIntent: AppIntent {
    static let title: LocalizedStringResource = "Import Audio"
    static let description = IntentDescription("Opens Whisperer's audio import.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        IntentInbox.shared.pending = .importAudio
        return .result()
    }
}

struct WhispererShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartMeetingIntent(),
                    phrases: ["Start a meeting in \(.applicationName)", "New \(.applicationName) meeting"],
                    shortTitle: "New Meeting", systemImageName: "record.circle")
        AppShortcut(intent: QuickDictationIntent(),
                    phrases: ["Dictate with \(.applicationName)", "\(.applicationName) dictation"],
                    shortTitle: "Quick Dictation", systemImageName: "mic")
        AppShortcut(intent: ImportAudioIntent(),
                    phrases: ["Import audio into \(.applicationName)"],
                    shortTitle: "Import Audio", systemImageName: "square.and.arrow.down")
    }
}
