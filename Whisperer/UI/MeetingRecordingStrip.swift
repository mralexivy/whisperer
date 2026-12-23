//
//  MeetingRecordingStrip.swift
//  Whisperer
//
//  The menu bar popover's line for a meeting being recorded: that it is recording, for how long, and
//  the three things the user may need from here when the window and the bar are both closed: open the
//  meeting, bring the bar back, stop. Deliberately no transcript or waveform — a meeting recorded
//  quietly must not leak its content into the menu.
//

import SwiftUI

struct MeetingRecordingStrip: View {
    @ObservedObject var session: MeetingSession
    @ObservedObject private var appState = AppState.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    private var barIsHidden: Bool { appState.meetingIndicatorHidden && !appState.meetingWindowIsVisible }

    /// The popover's width, and the side inset every section in it uses. A row wider than the
    /// popover is centred and clipped, which eats the inset on both sides.
    static let popoverWidth: CGFloat = 360
    static let sideInset: CGFloat = 16

    var body: some View {
        HStack(spacing: 0) {
            Circle()
                .fill(Color(red: 1, green: 0.36, blue: 0.36))
                .frame(width: 8, height: 8)
                .opacity(pulse ? 0.45 : 1)
                .animation(reduceMotion ? nil : .easeInOut(duration: 1.0).repeatForever(autoreverses: true), value: pulse)
                .onAppear { pulse = true }
                .padding(.trailing, 10)
            VStack(alignment: .leading, spacing: 1) {
                Text(appState.isPaused ? "Meeting paused" : "Recording a meeting")
                    .font(.system(size: 12.5, weight: .semibold)).foregroundColor(MBColors.textPrimary)
                    .lineLimit(1)
                Text(Self.clock(session.elapsedSeconds))
                    .font(.system(size: 11, weight: .medium).monospacedDigit()).foregroundColor(MBColors.textSecondary)
            }
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                if barIsHidden {
                    // Icon only: all three have to fit beside the title.
                    stripButton("Show bar", systemImage: "rectangle.bottomthird.inset.filled", iconOnly: true) {
                        appState.meetingIndicatorHidden = false
                    }
                }
                stripButton("Open", systemImage: "arrow.up.forward.app") {
                    MeetingLiveWindowManager.shared.show(session: session)
                }
                stripButton("Stop", systemImage: "stop.fill", tint: Color(red: 1, green: 0.36, blue: 0.36)) {
                    appState.stopActiveRecording()
                }
            }
        }
        .padding(.horizontal, Self.sideInset).padding(.vertical, 10)
        .background(Color(red: 1, green: 0.36, blue: 0.36).opacity(0.10))
        .overlay(alignment: .bottom) { Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1) }
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: barIsHidden)
        .accessibilityElement(children: .contain)
    }

    private func stripButton(_ title: String, systemImage: String, tint: Color = MBColors.textPrimary,
                             iconOnly: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage).font(.system(size: 10, weight: .semibold))
                if !iconOnly { Text(title).font(.system(size: 11.5, weight: .semibold)).lineLimit(1) }
            }
            .fixedSize()
            .foregroundColor(tint)
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(Capsule().fill(Color.white.opacity(0.08)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain).pointerOnHover()
        .help(title == "Show bar" ? "Show the recording bar again" : title)
        .accessibilityLabel(title)
    }

    static func clock(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }
}
