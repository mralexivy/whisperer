//
//  Theme.swift
//  WhispererIOS
//
//  Spec §2 design tokens. iOS uses this restrained editorial palette, NOT the macOS
//  navy palette in DESIGN.md. Every color adapts to light/dark and increased
//  contrast. State is never encoded by color alone: pair with a symbol or label.
//

import SwiftUI
import UIKit

enum Palette {
    static let canvas = dynamic(light: 0xF7F7F5, dark: 0x111211)
    static let surface = dynamic(light: 0xFFFFFF, dark: 0x1C1E1C)
    static let textPrimary = dynamic(light: 0x171A18, dark: 0xF4F5F2)
    static let textSecondary = dynamic(light: 0x606762, dark: 0xA7AEA8, highContrastLight: 0x3F4541, highContrastDark: 0xC9CFCA)
    static let accent = dynamic(light: 0x176B52, dark: 0x77D7B0, highContrastLight: 0x0E4D3A, highContrastDark: 0x9BE8C8)
    static let recording = dynamic(light: 0xC92D3B, dark: 0xFF6975, highContrastLight: 0x9E1C29, highContrastDark: 0xFF8C95)
    static let separator = Color(uiColor: .separator)
    static let warning = dynamic(light: 0x9A6200, dark: 0xF2B35B)

    private static func dynamic(light: UInt32, dark: UInt32,
                                highContrastLight: UInt32? = nil, highContrastDark: UInt32? = nil) -> Color {
        Color(uiColor: UIColor { traits in
            let high = traits.accessibilityContrast == .high
            switch (traits.userInterfaceStyle == .dark, high) {
            case (true, true): return UIColor(hex: highContrastDark ?? dark)
            case (true, false): return UIColor(hex: dark)
            case (false, true): return UIColor(hex: highContrastLight ?? light)
            case (false, false): return UIColor(hex: light)
            }
        })
    }
}

private extension UIColor {
    convenience init(hex: UInt32) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

/// 4/8/12/16/24/32.
enum Space {
    static let xxs: CGFloat = 4, xs: CGFloat = 8, sm: CGFloat = 12, md: CGFloat = 16, lg: CGFloat = 24, xl: CGFloat = 32
}

enum Radius {
    static let small: CGFloat = 12, medium: CGFloat = 16, large: CGFloat = 24
}

/// Minimum touch target (spec §2).
let minTouchTarget: CGFloat = 44

/// Dynamic Type roles: 34 large title, 22 section, 17 body, 13 metadata at default size.
enum TypeRole {
    static let largeTitle = Font.largeTitle.weight(.bold)
    static let section = Font.title2.weight(.semibold)
    static let body = Font.body
    static let bodyEmphasis = Font.body.weight(.semibold)
    static let metadata = Font.footnote
    static let timer = Font.system(.largeTitle, design: .rounded).weight(.light).monospacedDigit()
}

enum Motion {
    /// 180–250 ms; Reduce Motion swaps movement for fades (use `.motionAware`).
    static let standard = Animation.easeInOut(duration: 0.22)
    static let quick = Animation.easeOut(duration: 0.18)
}

extension View {
    /// Applies `animation` unless Reduce Motion is on, in which case a plain fade is used.
    func motionAware<V: Equatable>(_ animation: Animation = Motion.standard, value: V) -> some View {
        modifier(MotionAware(animation: animation, value: value))
    }

    /// Canvas background used by every screen.
    func canvasBackground() -> some View {
        background(Palette.canvas.ignoresSafeArea())
    }
}

private struct MotionAware<V: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let animation: Animation
    let value: V
    func body(content: Content) -> some View {
        content.animation(reduceMotion ? .linear(duration: 0.15) : animation, value: value)
    }
}

// MARK: - Haptics

@MainActor enum Haptics {
    static var enabled = true
    static func recordingStarted() { guard enabled else { return }; UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
    static func recordingStopped() { guard enabled else { return }; UIImpactFeedbackGenerator(style: .rigid).impactOccurred() }
    static func copied() { guard enabled else { return }; UINotificationFeedbackGenerator().notificationOccurred(.success) }
    static func warning() { guard enabled else { return }; UINotificationFeedbackGenerator().notificationOccurred(.warning) }
}

// MARK: - Shared components

/// Primary filled button, full width, ≥44pt.
struct PrimaryButtonStyle: ButtonStyle {
    var tint: Color = Palette.accent
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(TypeRole.bodyEmphasis)
            .frame(maxWidth: .infinity, minHeight: minTouchTarget)
            .padding(.horizontal, Space.md)
            .foregroundStyle(Color(uiColor: .systemBackground))
            .background(tint.opacity(configuration.isPressed ? 0.8 : 1), in: RoundedRectangle(cornerRadius: Radius.small, style: .continuous))
    }
}

struct SecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(TypeRole.bodyEmphasis)
            .frame(maxWidth: .infinity, minHeight: minTouchTarget)
            .padding(.horizontal, Space.md)
            .foregroundStyle(Palette.textPrimary)
            .background(Palette.surface.opacity(configuration.isPressed ? 0.7 : 1), in: RoundedRectangle(cornerRadius: Radius.small, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Radius.small, style: .continuous).strokeBorder(Palette.separator))
    }
}

/// Status label that never relies on color alone (icon + text).
struct StatusBadge: View {
    let status: RecordingStatus
    var body: some View {
        Label(title, systemImage: symbol)
            .font(TypeRole.metadata)
            .foregroundStyle(color)
            .labelStyle(.titleAndIcon)
            .accessibilityLabel(title)
    }
    private var title: String {
        switch status {
        case .ready: String(localized: "Ready")
        case .queued: String(localized: "Queued")
        case .transcribing: String(localized: "Transcribing")
        case .enriching: String(localized: "Writing notes")
        case .recording: String(localized: "Recording")
        case .paused: String(localized: "Paused")
        case .interrupted: String(localized: "Interrupted")
        case .failed: String(localized: "Needs attention")
        case .canceled: String(localized: "Canceled")
        case .created, .finalized: String(localized: "Saved")
        }
    }
    private var symbol: String {
        switch status {
        case .ready: "checkmark.circle"
        case .queued: "clock"
        case .transcribing, .enriching: "waveform"
        case .recording: "record.circle"
        case .paused: "pause.circle"
        case .interrupted, .failed: "exclamationmark.triangle"
        case .canceled: "xmark.circle"
        case .created, .finalized: "tray.full"
        }
    }
    private var color: Color {
        switch status {
        case .recording: Palette.recording
        case .interrupted, .failed: Palette.warning
        case .ready: Palette.accent
        default: Palette.textSecondary
        }
    }
}

nonisolated enum Formatters {
    static func duration(_ seconds: TimeInterval) -> String {
        let s = Int(seconds.rounded())
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%02d:%02d", s / 60, s % 60)
    }
    static func shortDuration(_ seconds: TimeInterval) -> String {
        let m = Int(seconds / 60)
        return m >= 1 ? String(localized: "\(m) min") : String(localized: "\(Int(seconds)) s")
    }
}

// MARK: - Readable width

extension View {
    /// Caps long-form content at a comfortable measure (~680 pt) and centres it, so text is not
    /// stretched across a full iPad detail column or landscape screen. Apply before `canvasBackground()`
    /// so the background still fills the whole area.
    func readableContentWidth(_ width: CGFloat = 680) -> some View {
        frame(maxWidth: width).frame(maxWidth: .infinity)
    }
}
