//
//  MeetingIndicator.swift
//  Whisperer
//
//  How a meeting recording presents itself when nothing else asks for the screen.
//
//  Three levels of presence, each one the user can turn down:
//    1. The live window beside the call. Opens by itself for a detected call unless the user turned
//       "Open the meeting window automatically" off, which starts the recording quietly instead.
//    2. The small bar at the bottom of the screen (the Island). Shown whenever no window is, until the
//       user presses its X for this recording.
//    3. The menu bar icon, which carries a recording dot for as long as a meeting is being recorded.
//       It is never hidden: it is the one signal that is always there and costs nobody any space.
//
//  Dismissing the bar is per recording, never stored: the next meeting starts with it again. A capture
//  failure still surfaces on the bar, because the user needs to know the recording is not hearing anything.
//

import Foundation

nonisolated enum MeetingWindowPreference {
    static let key = "meetingAutoOpenLiveWindow"

    /// On by default: a detected call gets its live window, as it always has.
    static func autoOpens(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) as? Bool ?? true
    }

    static func setAutoOpens(_ on: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(on, forKey: key)
    }

    /// Whether starting a recording raises the floating window. Only a detected call or a start from the
    /// bar uses it; a recording started in the Workspace is already on screen there.
    static func shouldOpenLiveWindow(surface: MeetingLiveSurface, autoOpen: Bool) -> Bool {
        surface == .floatingWindow && autoOpen
    }
}

nonisolated enum MenuBarIconStyle {
    static let normalName = "MenuBarIcon"
    static let recordingName = "MenuBarIconRecording"

    /// The asset for the menu bar icon: the waveform, with a recording dot while a meeting records.
    static func assetName(recordingMeeting: Bool) -> String {
        recordingMeeting ? recordingName : normalName
    }

    static func accessibilityLabel(recordingMeeting: Bool) -> String {
        recordingMeeting ? "Whisperer — recording a meeting" : "Whisperer"
    }
}
