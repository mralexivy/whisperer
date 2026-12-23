//
//  IslandLayout.swift
//  Whisperer
//
//  The live-activity chain — three-tier layout for the bottom-anchored Island.
//
//  Tier routing by vm.presentation:
//   .peek     → peekBody  (pulsing dot + level glow, ~120×10 pt)
//   .compact  → compactBody (state-branching recording/status rows)
//   .expanded → compactBody + secondaryRow
//
//  Compact recording row (always visible while recording):
//    [● pulse] [~~~waveform~~~] [0:06] [⏸ pause] [■ stop]
//
//  Expanded secondary row (added by tap / hover dwell / scroll):
//    [🎤 Mic] [🔈 Speaker] [↗ Open]
//
//  There is no camera-housing dead zone — the Island is bottom-anchored with no notch.
//

import SwiftUI

// MARK: - Root layout view

struct IslandLayout: View {

    @ObservedObject var coordinator: IslandCoordinator
    @ObservedObject var levelBridge: IslandLevelBridge
    @ObservedObject var clock: IslandElapsedTimer

    /// Row metrics for the compact strip.
    var metrics: IslandRowMetrics

    /// True while the idle Island is resting as the handle rather than the launcher row.
    var isIdleHandle: Bool = false

    private var vm: IslandViewModel    { coordinator.currentViewModel }
    private var isExpanded: Bool       { vm.presentation == .expanded }
    private var isPeek: Bool           { vm.presentation == .peek }
    private var isVertical: Bool       { coordinator.placement.isVertical }
    private var isHovering: Bool       { coordinator.isHovering }

    // Swap transition between capture states
    private var swapTransition: AnyTransition {
        .asymmetric(
            insertion: AnyTransition
                .modifier(active: BlurFadeModifier(radius: 3), identity: BlurFadeModifier(radius: 0))
                .combined(with: .opacity)
                .combined(with: .scale(scale: 0.965, anchor: .center))
                .animation(.spring(response: 0.34, dampingFraction: 0.88)),
            removal:   .opacity.combined(with: .scale(scale: 0.92, anchor: .center))
                .animation(.smooth(duration: 0.22))
        )
    }

    var body: some View {
        if isIdleHandle {
            handleBody
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if isPeek {
            peekBody
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if isVertical {
            verticalStack
        } else {
            horizontalStack
        }
    }

    // MARK: - Tier stacks
    //
    // The compact strip must always be sized on the pill's THICK axis, and the expanded
    // controls must grow along it. For a horizontal pill the thick axis is height, so the
    // strip is framed by height and the secondary row stacks under it. For a vertical pill
    // the thick axis is width — framing that one by height instead squeezed the 147 pt
    // four-glyph launcher column into a 32 pt slot, and `.clipped()` then ate the first two
    // glyphs. That is why left/right placement was showing only Paste Bin and Workspace.

    private var horizontalStack: some View {
        VStack(spacing: 0) {
            compactBody
                .frame(height: IslandContentSizer.compactHeight(for: vm.capture))

            if isExpanded {
                secondaryRow
                    .frame(maxWidth: .infinity)
                    .frame(height: IslandContentSizer.expandedExtraHeight)
                    .overlay(alignment: .top) {
                        Rectangle()
                            .fill(IC.secondary.opacity(0.16))
                            .frame(height: 1)
                            .padding(.horizontal, 18)
                    }
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .clipped()
    }

    /// Vertical pill. The strip hugs the anchored edge and the controls open inward, which
    /// is the direction `IslandContentSizer` actually grows the pill: leftCenter widens
    /// rightward, rightCenter widens leftward.
    private var verticalStack: some View {
        let anchorTrailing = coordinator.placement == .rightCenter
        return HStack(spacing: 0) {
            if anchorTrailing, isExpanded { verticalSecondary }

            compactBody
                .frame(width: IslandContentSizer.compactHeight(for: vm.capture))

            if !anchorTrailing, isExpanded { verticalSecondary }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity,
               alignment: anchorTrailing ? .trailing : .leading)
        .clipped()
    }

    private var verticalSecondary: some View {
        let anchorTrailing = coordinator.placement == .rightCenter
        return secondaryRow
            .frame(maxHeight: .infinity)
            .frame(width: IslandContentSizer.expandedExtraHeight)
            .overlay(alignment: anchorTrailing ? .trailing : .leading) {
                Rectangle()
                    .fill(IC.secondary.opacity(0.16))
                    .frame(width: 1)
                    .padding(.vertical, 18)
            }
            .transition(.opacity.combined(
                with: .move(edge: anchorTrailing ? .leading : .trailing)))
    }

    // MARK: - Idle handle (always-on resting affordance)

    /// The resting state is an empty solid capsule — no glyph, no line, no progress track.
    ///
    /// The iPhone Dynamic Island at rest is a single unbroken shape; anything drawn inside it
    /// at this size (a hairline, a dwell bar) reads as a scrollbar grabber rather than a
    /// surface waiting to open. The surface itself carries the whole affordance, and
    /// `IslandContentView` handles the tonal hover response.
    private var handleBody: some View {
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    // MARK: - Peek body (recording only — idle always shows the compact launcher bar)

    private var peekBody: some View { recordingNubBody }

    private var recordingNubBody: some View {
        IslandRecordingBar(
            clockText: clock.displayText,
            capture: vm.capture,
            isPaused: vm.isPaused,
            isMuted: vm.isMicMuted,
            level: levelBridge.peekLevel,
            isVertical: isVertical,
            onPauseResume: { coordinator.send(.pauseResumeRequested(sessionID: vm.sessionID)) },
            onStop: { coordinator.send(.stopRequested(sessionID: vm.sessionID)) },
            onOpen: { coordinator.send(.openWindowRequested) },
            onHide: { coordinator.send(.hideIndicatorRequested) }
        )
    }

    // MARK: - Compact body (state-branching)

    @ViewBuilder
    private var compactBody: some View {
        switch vm.capture {
        case .recording:
            recordingRow(isPaused: false).transition(swapTransition)
        case .paused:
            recordingRow(isPaused: true).transition(swapTransition)
        case .starting:
            statusRow(IslandProgressRule(tint: IC.accent,
                                         label: vm.statusLabel.isEmpty ? "Starting…" : vm.statusLabel,
                                         fraction: vm.preparationProgress))
                .transition(swapTransition)
        case .permissionRequired:
            statusRow(permissionRow).transition(swapTransition)
        case .finalizing:
            statusRow(IslandProgressRule(tint: IC.processing, label: "Finishing…", fraction: nil))
                .transition(swapTransition)
        case .failed(let msg):
            statusRow(failedRow(msg)).transition(swapTransition)
        case .idle:
            idleLauncherRow.transition(swapTransition)
        }
    }

    // MARK: - Idle launcher row

    /// Four bare glyphs, grouped: the two that *start* a capture, a hairline, then the two
    /// that *open* a surface. Horizontal by default; stacks vertically for left/right placements.
    private var idleLauncherRow: some View {
        Group {
            if isVertical {
                VStack(spacing: 6) { launcherItems }
                    .padding(.vertical, 14)
            } else {
                HStack(spacing: 6) { launcherItems }
                    .padding(.horizontal, 14)
                    .environment(\.layoutDirection, .leftToRight)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var launcherItems: some View {
        launcherItem(
            icon: "mic.fill",
            title: "Dictate",
            tint: IC.dictate,
            help: "Start dictation — click the stop button in the recording bar to finish",
            delay: 0.00
        ) {
            coordinator.send(.dictateRequested)
        }

        launcherItem(
            icon: "person.2.fill",
            title: "Meeting",
            tint: IC.meeting,
            help: "Start a meeting recording",
            delay: 0.04
        ) {
            coordinator.send(.startMeetingRequested)
        }

        if isVertical { launcherDividerV } else { launcherDivider }

        launcherItem(
            icon: "list.clipboard.fill",
            title: "Paste Bin",
            tint: IC.pasteBin,
            help: "Open recent transcriptions",
            delay: 0.09
        ) {
            coordinator.send(.openPasteBinRequested)
        }

        launcherItem(
            icon: "square.grid.2x2.fill",
            title: "Workspace",
            tint: IC.workspace,
            help: "Open the Whisperer workspace",
            delay: 0.14
        ) {
            coordinator.send(.openWorkspaceRequested)
        }
    }

    private func launcherItem(
        icon: String,
        title: String,
        tint: Color,
        help: String,
        delay: Double = 0,
        action: @escaping () -> Void
    ) -> some View {
        LauncherItem(
            coordinator: coordinator,
            icon: icon,
            title: title,
            tint: tint,
            help: help,
            action: action
        )
        .transition(.materialize(delay: delay))
    }

    /// A hairline, not a rule. It only has to say "these two belong together and those two
    /// don't" — at 0.18 on a 16 pt run it was reading as a fifth element in the row, so it is
    /// now fainter and taller than the glyphs it separates, which is what makes it recede.
    private var launcherDivider: some View {
        Rectangle()
            .fill(IC.primary.opacity(0.14))
            .frame(width: 1, height: 22)
            .padding(.horizontal, 8)
            .accessibilityHidden(true)
    }

    private var launcherDividerV: some View {
        Rectangle()
            .fill(IC.primary.opacity(0.14))
            .frame(width: 22, height: 1)
            .padding(.vertical, 8)
            .accessibilityHidden(true)
    }

    /// Simplified strip without the notch dead zone — content spans the full width.
    private func strip<Leading: View, Trailing: View>(
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(spacing: 0) {
            leading()
                .frame(width: metrics.rowHeight, height: metrics.rowHeight)
                .padding(.leading, 10)

            trailing()
                .frame(maxWidth: .infinity, alignment: .trailing)
                .frame(height: metrics.rowHeight)
                .padding(.trailing, 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func statusRow<Content: View>(_ content: Content) -> some View {
        strip(leading: { Color.clear }, trailing: { content })
    }

    // MARK: - Recording / Paused row

    @ViewBuilder
    private func recordingRow(isPaused: Bool) -> some View {
        if isVertical {
            verticalRecordingRow(isPaused: isPaused)
        } else {
            horizontalRecordingRow(isPaused: isPaused)
        }
    }

    private func horizontalRecordingRow(isPaused: Bool) -> some View {
        strip {
            RecordingDot(isPaused: isPaused)
        } trailing: {
            HStack(spacing: 8) {
                IslandWaveform(levelBridge: levelBridge,
                               isPaused: isPaused || vm.isMicMuted)
                    .frame(maxWidth: .infinity)
                    .frame(height: metrics.rowHeight)

                Text(clock.displayText)
                    .font(.system(size: 13, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundColor(IC.primary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minWidth: 40, alignment: .trailing)
                    .contentTransition(.identity)

                IslandHoverButton(
                    icon: isPaused ? "play.fill" : "pause.fill",
                    diameter: metrics.controlSize,
                    // Same colour logic as the HUD's pause control, and the same tinted-disc
                    // rendering: blue while running, orange once paused. It used to be a bare
                    // white glyph, which was the one control in the row with no colour identity.
                    iconColor: isPaused ? IC.attention : IC.accent,
                    tinted: true
                ) {
                    coordinator.send(.pauseResumeRequested(sessionID: vm.sessionID))
                }
                .help(isPaused ? "Resume recording" : "Pause recording")
                .accessibilityLabel(isPaused ? "Resume recording" : "Pause recording")

                inlineStopButton
            }
        }
    }

    private func verticalRecordingRow(isPaused: Bool) -> some View {
        VStack(spacing: 8) {
            RecordingDot(isPaused: isPaused)
                .padding(.top, 10)

            // Waveform rotated -90° so bars run along the pill's long axis.
            IslandWaveform(levelBridge: levelBridge,
                           isPaused: isPaused || vm.isMicMuted)
                .frame(maxHeight: .infinity)
                .frame(width: metrics.rowHeight)
                .rotationEffect(.degrees(-90))

            Text(clock.displayText)
                .font(.system(size: 11, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundColor(IC.primary)
                .lineLimit(1)
                .fixedSize()
                .contentTransition(.identity)
                .rotationEffect(.degrees(-90))

            IslandHoverButton(
                icon: isPaused ? "play.fill" : "pause.fill",
                diameter: metrics.controlSize,
                // Same colour logic as the HUD's pause control: blue while running, orange
                // once paused, so the state is legible from the colour alone.
                iconColor: isPaused ? IC.attention : IC.accent,
                tinted: true
            ) {
                coordinator.send(.pauseResumeRequested(sessionID: vm.sessionID))
            }
            .help(isPaused ? "Resume recording" : "Pause recording")
            .accessibilityLabel(isPaused ? "Resume recording" : "Pause recording")

            inlineStopButton
                .padding(.bottom, 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Inline stop button

    private var inlineStopButton: some View {
        IslandStopButton(diameter: metrics.controlSize,
                         isFinalizing: vm.capture == .finalizing) {
            coordinator.send(.stopRequested(sessionID: vm.sessionID))
        }
    }

    // MARK: - Permission row

    private var permissionRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "mic.slash.fill")
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(IC.attention)

            Text("Microphone access needed")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(IC.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Failed row

    private func failedRow(_ msg: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(IC.error)

            Text(msg.isEmpty ? "Recording failed" : msg)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(IC.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .minimumScaleFactor(0.75)

            Spacer(minLength: 6)

            // Offered only for verdicts the app can actually act on (input muted, gain at
            // zero). A "Retry" that just rebuilds the same dead engine is what produced the
            // four useless rebuilds on 2026-09-14 — don't put that button in front of the user.
            if vm.captureCanRepair {
                IslandHoverButton(icon: "mic.fill", iconColor: IC.dictate, tinted: true) {
                    coordinator.send(.repairCaptureRequested)
                }
                .help("Turn the microphone back on")
                .accessibilityLabel("Turn the microphone back on")
            }

            IslandHoverButton(icon: "xmark", iconColor: IC.secondary) {
                coordinator.send(.dismissFailure)
            }
            .help("Dismiss")
            .accessibilityLabel("Dismiss")
        }
    }

    // MARK: - Secondary (expanded) row

    @ViewBuilder
    private var secondaryRow: some View {
        if isVertical {
            VStack(spacing: 18) { secondaryItems }
                .frame(maxHeight: .infinity)
        } else {
            HStack(spacing: 24) { secondaryItems }
                .frame(maxWidth: .infinity)
                .environment(\.layoutDirection, .leftToRight)
        }
    }

    @ViewBuilder
    private var secondaryItems: some View {
        Group {
            IslandHoverButton(
                icon: vm.isMicMuted ? "mic.slash.fill" : "mic.fill",
                label: vm.isMicMuted ? "Unmute" : "Mic",
                scale: .large,
                // Green for `mic.fill`, as everywhere else; orange once muted, which is the
                // HUD's convention for a control that is currently suppressing audio.
                iconColor: vm.isMicMuted ? IC.attention : IC.dictate,
                tinted: true
            ) {
                coordinator.send(.micMuteRequested(sessionID: vm.sessionID))
            }
            .help(vm.isMicMuted ? "Unmute microphone" : "Mute microphone")

            IslandHoverButton(
                icon: vm.isOutputMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                label: vm.isOutputMuted ? "Muted" : "Speaker",
                scale: .large,
                // The menu bar's "Audio" card is `speaker.wave.2.fill` in `.orange`, but orange
                // is already this row's muted state — so the live state takes the HUD's blue and
                // orange stays reserved for "currently muted".
                iconColor: vm.isOutputMuted ? IC.attention : IC.accent,
                tinted: true
            ) {
                coordinator.send(.outputMuteRequested(sessionID: vm.sessionID))
            }
            .help(vm.isOutputMuted ? "Capture system audio" : "Mute system audio")

            IslandHoverButton(
                icon: "rectangle.on.rectangle",
                label: "Open",
                scale: .large,
                // Opens the meeting window — same cyan the sidebar gives Meeting Studio.
                iconColor: IC.meeting,
                tinted: true
            ) {
                coordinator.send(.openWindowRequested)
            }
            .help("Open the meeting window")
        }
    }
}

// MARK: - Recording bar

/// Horizontal measurements of the recording bar. The bar's width is derived from these, never
/// typed in by hand: a fixed width narrower than its row silently eats the edge padding.
nonisolated enum IslandNubMetrics {
    /// Leading edge to the dot's 18 pt slot: the 8 pt dot sits 5 pt inside it, so 12 pt visible.
    static let leadingInset: CGFloat = 7
    /// Trailing edge to the close button: its glyph sits about 4.5 pt inside, so 12 pt visible.
    static let trailingInset: CGFloat = 7.5
    static let dotSlot: CGFloat = 18
    static let dotToClock: CGFloat = 4
    static let clockToControls: CGFloat = 8
    static let controlDiameter: CGFloat = 22
    static let closeDiameter: CGFloat = 18
    static let controlSpacing: CGFloat = 1
    static let clockFontSize: CGFloat = 11

    /// Pause, stop, open, close.
    static let controlsWidth = controlDiameter * 3 + closeDiameter + controlSpacing * 3

    /// Depends only on how many digits the clock has, so the bar holds still while it ticks.
    static func clockWidth(_ text: String) -> CGFloat {
        let template = String(text.map { $0.isNumber ? "0" : $0 })
        let base = NSFont.monospacedDigitSystemFont(ofSize: clockFontSize, weight: .semibold)
        let font = base.fontDescriptor.withDesign(.rounded)
            .flatMap { NSFont(descriptor: $0, size: clockFontSize) } ?? base
        return ceil((template as NSString).size(withAttributes: [.font: font]).width)
    }

    static func width(clockText: String) -> CGFloat {
        // Whole points: a fractional width puts the capsule's edge between pixels.
        ceil(leadingInset + dotSlot + dotToClock + clockWidth(clockText)
            + clockToControls + controlsWidth + trailingInset)
    }
}

/// The recording bar — one fixed element, never grown by hover: a dot that breathes with the
/// voice, the clock, and what a recording needs from here: pause/resume, stop, open, hide.
struct IslandRecordingBar: View {
    let clockText: String
    let capture: IslandCaptureState
    let isPaused: Bool
    let isMuted: Bool
    let level: Float
    var isVertical = false
    var onPauseResume: () -> Void = {}
    var onStop: () -> Void = {}
    var onOpen: () -> Void = {}
    var onHide: () -> Void = {}

    private var isLive: Bool { capture == .recording || capture == .paused }

    var body: some View {
        Group {
            if isVertical {
                VStack(spacing: 6) {
                    LiveRecordingDot(level: level, capture: capture, isMuted: isMuted)
                    Spacer(minLength: 0)
                    VStack(spacing: 2) { controls }
                }
                .padding(.vertical, 7)
            } else {
                HStack(spacing: 0) {
                    LiveRecordingDot(level: level, capture: capture, isMuted: isMuted)
                        .padding(.trailing, IslandNubMetrics.dotToClock)
                    clock
                    Spacer(minLength: IslandNubMetrics.clockToControls)
                    HStack(spacing: IslandNubMetrics.controlSpacing) { controls }
                }
                .padding(.leading, IslandNubMetrics.leadingInset)
                .padding(.trailing, IslandNubMetrics.trailingInset)
                .environment(\.layoutDirection, .leftToRight)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: isPaused)
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: capture)
    }

    /// Digits swap in place. A content transition here re-blurs them every second.
    private var clock: some View {
        Group {
            if capture == .finalizing {
                Text("Saving\u{2026}")
            } else {
                Text(clockText)
                    .frame(width: IslandNubMetrics.clockWidth(clockText), alignment: .leading)
            }
        }
        .font(.system(size: IslandNubMetrics.clockFontSize, weight: .semibold, design: .rounded).monospacedDigit())
        .foregroundColor(IC.primary.opacity(isPaused ? 0.5 : 0.85))
        .lineLimit(1)
        .fixedSize()
        .contentTransition(.identity)
        .transaction(value: clockText) { $0.animation = nil }
    }

    @ViewBuilder
    private var controls: some View {
        if isLive {
            IslandHoverButton(icon: isPaused ? "play.fill" : "pause.fill",
                              diameter: IslandNubMetrics.controlDiameter,
                              iconColor: isPaused ? IC.attention : IC.primary.opacity(0.85),
                              tinted: isPaused, action: onPauseResume)
                .help(isPaused ? "Resume recording" : "Pause recording")
                .accessibilityLabel(isPaused ? "Resume recording" : "Pause recording")

            IslandHoverButton(icon: "stop.fill", diameter: IslandNubMetrics.controlDiameter,
                              iconColor: Color(red: 1, green: 0.36, blue: 0.36), action: onStop)
                .help("Stop and save the meeting")
                .accessibilityLabel("Stop recording")
        }

        IslandHoverButton(icon: "arrow.up.forward.app", diameter: IslandNubMetrics.controlDiameter,
                          iconColor: IC.primary.opacity(0.75), action: onOpen)
            .help("Open the meeting")
            .accessibilityLabel("Open the meeting")

        // Only for a live recording: closing the bar must never hide a status the user still has to read.
        if isLive {
            IslandHoverButton(icon: "xmark", diameter: IslandNubMetrics.closeDiameter,
                              iconColor: IC.primary.opacity(0.45), action: onHide)
                .help("Hide this bar. Recording continues, and the menu bar icon shows it.")
                .accessibilityLabel("Hide the recording bar")
        }
    }
}

// MARK: - Launcher item

/// One glyph in the idle launcher bar, wired to the floating hint label.
///
/// The glyph tracks its own centre in panel coordinates so the label can sit directly over
/// it rather than over the middle of the bar. `.help` is deliberately not used: the system
/// tooltip would fade in a second later on top of the hint and say the same thing twice.
private struct LauncherItem: View {
    @ObservedObject var coordinator: IslandCoordinator
    let icon: String
    let title: String
    let tint: Color
    let help: String
    let action: () -> Void

    private var isVertical: Bool { coordinator.placement.isVertical }

    var body: some View {
        IslandHoverButton(
            icon: icon,
            diameter: IslandContentSizer.launcherItemWidth,
            iconColor: tint,
            tinted: true,
            action: action
        )
        // Published every layout pass rather than snapshotted on hover. A snapshot taken at
        // hover time is either unset (the bar had not laid out yet — the chip then rendered
        // at the panel's far edge) or mid-spring stale, and neither can be corrected until
        // the next geometry callback lands.
        .background(
            GeometryReader { geo in
                let f = geo.frame(in: .named(IslandPanelSpace.name))
                Color.clear.preference(
                    key: LauncherAnchorKey.self,
                    value: [title: isVertical ? f.midY : f.midX]
                )
            }
        )
        .onHover { hovering in
            if hovering {
                coordinator.setLauncherHint(title)
            } else {
                coordinator.clearLauncherHint(ifTitleIs: title)
            }
        }
        .accessibilityLabel(help)
    }
}

// MARK: - Materialize transition (blur + scale + offset, with optional stagger delay)

private struct BlurFadeModifier: ViewModifier {
    let radius: CGFloat
    func body(content: Content) -> some View {
        content.blur(radius: radius)
    }
}

extension AnyTransition {
    /// Spring-in with blur, scale, and upward offset; instant fade out.
    /// The delay parameter staggers icons so they appear in a left-to-right wave.
    fileprivate static func materialize(delay: Double = 0) -> AnyTransition {
        .asymmetric(
            insertion: AnyTransition
                .modifier(active: BlurFadeModifier(radius: 3), identity: BlurFadeModifier(radius: 0))
                .combined(with: .opacity)
                .combined(with: .scale(scale: 0.80, anchor: .center))
                .combined(with: .offset(y: 5))
                .animation(.spring(response: 0.38, dampingFraction: 0.78).delay(delay)),
            removal: .opacity
                .animation(.easeOut(duration: 0.12))
        )
    }
}

// MARK: - Launcher anchor plumbing

/// Named coordinate space covering the whole Island panel. The hint chip and the glyphs must
/// measure against the same origin; the glyphs used `.global` while the chip offset itself
/// against a *computed* envelope width, so the two only agreed by coincidence.
enum IslandPanelSpace {
    static let name = "islandPanel"
}

/// Live centre of every launcher glyph, keyed by title.
struct LauncherAnchorKey: PreferenceKey {
    static let defaultValue: [String: CGFloat] = [:]
    static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) {
        value.merge(nextValue()) { _, new in new }
    }
}

// MARK: - Launcher hint label

/// The floating name of the hovered glyph. Deliberately tiny: a hairline-bordered glass
/// chip with one word in it, so it reads as a caption for the bar rather than as a second
/// piece of chrome competing with it.
struct IslandLauncherHintLabel: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .medium, design: .rounded))
            .foregroundColor(IC.primary.opacity(0.92))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background {
                ZStack {
                    Capsule().fill(.ultraThinMaterial).environment(\.colorScheme, .dark)
                    Capsule().fill(IC.surface.opacity(0.42))
                }
            }
            .overlay {
                Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
            }
            .compositingGroup()
            .shadow(color: .black.opacity(0.22), radius: 8, y: 2)
            .allowsHitTesting(false)
    }
}

// MARK: - Peek level meter

/// Five bars driven by the 12 Hz `peekLevel` — the nub's cheap stand-in for the 20-bar,
/// 60 Hz waveform that only runs once the compact row is open.
private struct PeekLevelMeter: View {
    var level: Float
    var isPaused: Bool

    private static let weights: [CGFloat] = [0.45, 0.75, 1.0, 0.7, 0.4]

    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(Self.weights.enumerated()), id: \.offset) { _, weight in
                Capsule()
                    .fill(IC.primary.opacity(isPaused ? 0.22 : 0.78))
                    .frame(width: 2.5,
                           height: max(3, CGFloat(level) * 14 * weight + 3))
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .animation(.easeOut(duration: 0.12), value: level)
        .animation(.easeOut(duration: 0.2), value: isPaused)
    }
}

// MARK: - Waveform

private struct IslandWaveform: View {
    @ObservedObject var levelBridge: IslandLevelBridge
    var isPaused: Bool

    var body: some View {
        WaveformView(waveformState: levelBridge.waveform)
            .opacity(isPaused ? 0.35 : 1)
            .animation(.easeOut(duration: 0.2), value: isPaused)
    }
}

// MARK: - Color palette

/// The Island's palette, drawn from the same dark-navy system as the Overlay HUD
/// (`DESIGN.md` §1). The Island used to be built from neutral blacks and greys, which read as a
/// different product sitting next to the navy HUD; every surface below is now a navy token and
/// every accent is the exact value `OverlayView` uses.
enum IC {
    /// Deepest navy — `#0C0C1A`, the DESIGN "Background" token.
    static let surface   = Color(red: 0.047, green: 0.047, blue: 0.102)
    /// `#14142B` — the DESIGN "Card surface" token, and literally the HUD capsule's fill.
    /// This is the Island's own body colour at rest and open alike.
    static let raised    = Color(red: 0.078, green: 0.078, blue: 0.169)
    /// `#1C1C3A` — the DESIGN "Elevated" token. Hover states lift to this.
    static let elevated  = Color(red: 0.110, green: 0.110, blue: 0.227)
    static let primary   = Color(red: 0.961, green: 0.961, blue: 0.969)
    static let secondary = Color(red: 0.631, green: 0.631, blue: 0.671)
    /// `#5B6CF7` — matches `OverlayView.blueAccent`.
    static let accent    = Color(red: 0.357, green: 0.424, blue: 0.969)
    /// `#8B5CF6` — matches `OverlayView.purpleAccent`. The HUD uses purple for its
    /// "Processing" / "Loading model" capsules, so the Island's finalizing tier uses it too.
    static let processing = Color(red: 0.545, green: 0.361, blue: 0.965)
    /// `#49D281` — matches `OverlayView.accentGreen` (the done/checkmark state).
    static let success   = Color(red: 0.286, green: 0.824, blue: 0.506)
    /// The HUD's destructive affordance is plain `Color.red`; the Island used a softer salmon,
    /// which made the same action look like two different severities across the two surfaces.
    static let error     = Color.red
    /// The launcher bar only exists on screen while the pointer is over it, so its glyphs
    /// are legible from the moment they appear; the per-button hover state is what picks
    /// one out of the row, not a rest-vs-active brightness jump for the whole bar.
    ///
    /// All four glyphs share one colour on purpose. Tinting Dictate blue to mark it as the
    /// default action just made one icon look mismatched against the glass — the divider
    /// already carries the grouping, so the row reads better as a single neutral set.
    static let glyph            = Color(red: 0.961, green: 0.961, blue: 0.969).opacity(0.72)
    static let glyphHover       = Color(red: 0.961, green: 0.961, blue: 0.969)
    /// The HUD marks the paused / muted state with `Color.orange`; the Island's custom amber
    /// was close enough to look like a mistake rather than a distinction.
    static let attention = Color.orange

    // MARK: Per-element launcher colours
    //
    // DESIGN.md §1 "Per-Element Colorful Icons". The launcher row used to be four identical
    // white glyphs, which made four unrelated actions read as one control group.
    //
    // These are NOT new colours. Each one is lifted from wherever the app already renders the
    // same concept, so the Island agrees with the menu bar and the workspace sidebar instead of
    // inventing a fifth palette:

    /// `mic.fill` — the menu bar's Transcribe card, which is the same action this button fires,
    /// draws its `mic.fill` in `MBColors.accent` (`WhispererApp.swift:1080-1085`). The old
    /// `Color.green` came from the *Microphone device* settings card, a different concept.
    static let dictate   = accent
    /// The workspace sidebar's "Meeting Studio" section is `Color(hex: "06B6D4")`
    /// (`HistoryWindowView.swift:123`).
    static let meeting   = Color(hex: "06B6D4")
    /// The Paste Bin opens recent transcriptions. The sidebar paints that section in
    /// `accentBlue`, but Dictate already owns the accent here, so it takes the app's green
    /// token — `Color(hex: "22C55E")` (`HistoryWindowView.swift:129`) — not SwiftUI's raw
    /// `.green`, which is a brighter, more saturated hue that does not belong to this palette.
    static let pasteBin  = Color(hex: "22C55E")
    /// The menu bar's Workspace button (`square.grid.2x2.fill`) is a blue→purple gradient
    /// (`WhispererApp.swift:775`). A single glyph takes the purple end.
    static let workspace = processing
}

// MARK: - Stop button

/// The recording row's stop control, drawn the way `OverlayView.CloseButton` draws the HUD's.
///
/// It used to carry a hard 0.85 red ring at rest and react to nothing but the press, so it sat
/// louder than every other control in the row and gave no hover feedback. Now the rest state is
/// a quiet tinted disc and the ring, glow and lift are the hover response — the same three-part
/// reaction the HUD uses. The glyph stays a square: this stops a recording, it does not close
/// a window.
private struct IslandStopButton: View {
    let diameter: CGFloat
    let isFinalizing: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(IC.error.opacity(isFinalizing ? 0.06 : (isHovering ? 0.25 : 0.12)))

                RoundedRectangle(cornerRadius: max(3, diameter * 0.1), style: .continuous)
                    .fill(IC.error.opacity(isFinalizing ? 0.5 : (isHovering ? 1 : 0.8)))
                    .frame(width: diameter * 0.38, height: diameter * 0.38)
                    .scaleEffect(isFinalizing ? 0.84 : 1.0)
            }
            .frame(width: diameter, height: diameter)
            // Glow ring in `.background` so its extra 6 pt never widens the row.
            .background(
                Circle()
                    .stroke(IC.error.opacity(isHovering && !isFinalizing ? 0.30 : 0), lineWidth: 1.5)
                    .frame(width: diameter + 6, height: diameter + 6)
                    .blur(radius: 2)
            )
            .scaleEffect(isHovering && !isFinalizing ? 1.08 : 1.0)
            .shadow(color: isHovering && !isFinalizing ? IC.error.opacity(0.20) : .clear,
                    radius: 6, y: 2)
            .contentShape(Circle())
        }
        .buttonStyle(IslandInlineStopStyle())
        .disabled(isFinalizing)
        .onHover { hovering in
            withAnimation(.bouncy.speed(1.2)) { isHovering = hovering }
        }
        .help("Stop recording")
        .accessibilityLabel("Stop recording")
    }
}

// MARK: - Stop button style

private struct IslandInlineStopStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.90 : 1.0)
            .animation(.easeOut(duration: 0.07), value: configuration.isPressed)
    }
}

// MARK: - Pulsing dot

/// The recording dot. It pulsed forever, and the Island is on screen for a meeting's whole length:
/// a never-ending animation makes WindowServer re-composite the panel every frame (an idle live
/// bubble doubled WindowServer's CPU, 2026-11-09). A few pulses announce the recording, then it
/// holds solid — as macOS's own microphone indicator does.
struct PulsingModifier: ViewModifier {
    @State private var pulsing = false

    func body(content: Content) -> some View {
        content
            .scaleEffect(pulsing ? 1.0 : 0.8)
            .opacity(pulsing ? 1.0 : 0.55)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.85).repeatCount(5, autoreverses: false)) {
                    pulsing = true
                }
            }
    }
}

struct RecordingDot: View {
    var isPaused: Bool
    var isStarting: Bool = false
    var body: some View {
        if isStarting {
            // Grey until audio is confirmed — red means "recording", and it is not yet.
            Circle().fill(Color.white.opacity(0.45)).frame(width: 8, height: 8).modifier(PulsingModifier())
        } else if isPaused {
            // Amber, matching every other "paused" in the app (HUD, LIVE badge).
            Circle().fill(Color(red: 0.961, green: 0.620, blue: 0.043)).frame(width: 8, height: 8)
        } else {
            Circle().fill(Color.red).frame(width: 8, height: 8).modifier(PulsingModifier())
        }
    }
}

/// The recording bar's status light. Red while recording, with a soft halo that follows the
/// voice (so the bar shows it is hearing you without a meter); amber when paused; grey while
/// starting or muted; a slow pulse while saving.
private struct LiveRecordingDot: View {
    var level: Float
    var capture: IslandCaptureState
    var isMuted: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var color: Color {
        switch capture {
        case .paused: return Color(red: 0.961, green: 0.620, blue: 0.043)
        case .recording where !isMuted: return Color(red: 1, green: 0.27, blue: 0.27)
        default: return Color.white.opacity(0.5)
        }
    }

    var body: some View {
        let halo = capture == .recording && !isMuted ? CGFloat(min(max(level, 0), 1)) : 0
        ZStack {
            Circle()
                .fill(color.opacity(0.35))
                .frame(width: 8 + 10 * halo, height: 8 + 10 * halo)
                .opacity(halo > 0.02 ? 1 : 0)
            if capture == .paused {
                Circle().fill(color).frame(width: 8, height: 8)
            } else {
                Circle().fill(color).frame(width: 8, height: 8).modifier(PulsingModifier())
            }
        }
        .frame(width: 18, height: 18)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: halo)
        .animation(.easeInOut(duration: 0.2), value: capture)
        .accessibilityLabel(capture == .paused ? "Paused" : "Recording")
    }
}

// MARK: - Progress rule

struct IslandProgressRule: View {
    var tint: Color
    var label: String
    /// nil = indeterminate sweep; 0–1 = determinate fill
    var fraction: Double?

    private let ruleHeight: CGFloat = 3

    var body: some View {
        HStack(spacing: 10) {
            if let fraction {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(tint.opacity(0.18)).frame(height: ruleHeight)
                        Capsule()
                            .fill(tint)
                            .frame(width: geo.size.width * min(max(fraction, 0), 1),
                                   height: ruleHeight)
                            .animation(.smooth(duration: 0.4), value: fraction)
                    }
                    .frame(height: geo.size.height, alignment: .center)
                }
                .frame(height: ruleHeight)
            } else {
                rule(fadingTowards: .leading)
            }

            Text(label.uppercased())
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .tracking(0.5)
                .foregroundStyle(tint)
                .lineLimit(1)
                .fixedSize()

            if fraction == nil {
                rule(fadingTowards: .trailing)
            }
        }
        .frame(maxWidth: .infinity)
        .allowsHitTesting(false)
    }

    private func rule(fadingTowards edge: UnitPoint) -> some View {
        Capsule(style: .continuous)
            .fill(
                LinearGradient(
                    colors: [tint.opacity(0.5), tint.opacity(0.12)],
                    startPoint: edge == .leading ? .trailing : .leading,
                    endPoint: edge
                )
            )
            .frame(height: ruleHeight)
    }
}
