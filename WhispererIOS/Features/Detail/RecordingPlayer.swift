//
//  RecordingPlayer.swift
//  WhispererIOS
//
//  Plays a recording's audio parts (`FileLocations.recordingDirectory(id)`) as one
//  continuous timeline: the parts are stitched into an AVMutableComposition. Owned
//  by MeetingDetailView as @State, so playback position survives tab switches and
//  pushes within the detail. Recordings without audio (the sample meeting) report
//  `availability == .unavailable` and the bar explains it instead of failing.
//

import AVFoundation
import SwiftUI

@MainActor @Observable
final class RecordingPlayer {
    enum Availability: Equatable { case loading, ready, unavailable(String) }

    static let rates: [Float] = [0.75, 1, 1.25, 1.5, 2]

    private(set) var availability: Availability = .loading
    private(set) var isPlaying = false
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    var rate: Float = 1 {
        didSet {
            player?.defaultRate = rate
            if isPlaying { player?.rate = rate }
        }
    }

    @ObservationIgnored private var player: AVPlayer?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var loadedID: UUID?

    func load(_ recording: Recording) async {
        guard loadedID != recording.id else { return }
        loadedID = recording.id
        duration = recording.duration
        guard !recording.audioParts.isEmpty else {
            availability = .unavailable(recording.id == SampleContent.recordingID
                                        ? String(localized: "The sample meeting has no audio.")
                                        : String(localized: "No audio for this recording."))
            return
        }
        let directory = FileLocations.recordingDirectory(recording.id)
        let urls = recording.audioParts.map { directory.appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !urls.isEmpty else {
            availability = .unavailable(String(localized: "The audio files for this recording are missing."))
            Logger.warning("Detail player: audio parts missing on disk", subsystem: .ui)
            return
        }
        do {
            let composition = AVMutableComposition()
            guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw WhispererErrorCode.writeFailed
            }
            var cursor = CMTime.zero
            for url in urls {
                let asset = AVURLAsset(url: url)
                guard let source = try await asset.loadTracks(withMediaType: .audio).first else { continue }
                let length = try await asset.load(.duration)
                try track.insertTimeRange(CMTimeRange(start: .zero, duration: length), of: source, at: cursor)
                cursor = cursor + length
            }
            let item = AVPlayerItem(asset: composition)
            let player = AVPlayer(playerItem: item)
            player.defaultRate = rate
            self.player = player
            if cursor.seconds.isFinite, cursor.seconds > 0 { duration = cursor.seconds }
            timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
                                                          queue: .main) { [weak self] time in
                MainActor.assumeIsolated { self?.currentTime = time.seconds.isFinite ? time.seconds : 0 }
            }
            endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                                                                 object: item, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.isPlaying = false }
            }
            availability = .ready
        } catch {
            availability = .unavailable(String(localized: "This audio couldn't be opened."))
            Logger.warning("Detail player: composition failed \(type(of: error))", subsystem: .ui)
        }
    }

    func togglePlay(captureActive: Bool) {
        isPlaying ? pause() : play(captureActive: captureActive)
    }

    func play(captureActive: Bool) {
        guard availability == .ready, let player, !captureActive else { return }
        // Only claim playback when nothing is recording; capture owns the session then.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try? AVAudioSession.sharedInstance().setActive(true)
        if duration > 0, currentTime >= duration - 0.25 { seek(to: 0) }
        player.playImmediately(atRate: rate)
        isPlaying = true
    }

    func pause() {
        player?.pause()
        isPlaying = false
    }

    func seek(to time: TimeInterval) {
        let clamped = max(0, duration > 0 ? min(time, duration) : time)
        currentTime = clamped
        player?.seek(to: CMTime(seconds: clamped, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func skip(_ delta: TimeInterval) { seek(to: currentTime + delta) }

    /// Seeks and starts playing (evidence chips, tap-to-seek).
    func play(from time: TimeInterval, captureActive: Bool) {
        seek(to: time)
        if availability == .ready { play(captureActive: captureActive) }
    }

    func tearDown() {
        player?.pause()
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        timeObserver = nil
        endObserver = nil
        player = nil
        isPlaying = false
    }
}

// MARK: - Bar

struct PlayerBar: View {
    @Bindable var player: RecordingPlayer
    var captureActive: Bool

    var body: some View {
        VStack(spacing: Space.xs) {
            switch player.availability {
            case .loading:
                ProgressView().frame(maxWidth: .infinity, minHeight: minTouchTarget)
            case .unavailable(let reason):
                Label(reason, systemImage: "speaker.slash")
                    .font(TypeRole.metadata)
                    .foregroundStyle(Palette.textSecondary)
                    .frame(maxWidth: .infinity, minHeight: minTouchTarget)
            case .ready:
                controls
            }
        }
        .padding(.horizontal, Space.md)
        .readableContentWidth()
        .padding(.vertical, Space.xs)
        // A pinned bar of fixed-size transport controls cannot grow with text without pushing the
        // content off screen, so its text stops scaling at AX1 (the controls stay 44 pt targets).
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .background(.bar)
    }

    /// The scrubber, elapsed time and skip buttons are forced left-to-right in every language: audio
    /// time runs left to right, so "back 15" must point left and the thumb must advance rightwards
    /// even in Hebrew. Labels outside this group (the "playback is off" note) follow the UI language.
    @ViewBuilder private var controls: some View {
        transport.environment(\.layoutDirection, .leftToRight)
        if captureActive {
            Text("Playback is off while recording.")
                .font(TypeRole.metadata)
                .foregroundStyle(Palette.textSecondary)
        }
    }

    @ViewBuilder private var transport: some View {
        Slider(value: Binding(get: { player.currentTime }, set: { player.seek(to: $0) }),
               in: 0...max(player.duration, 1)) {
            Text("Playback position")
        }
        .tint(Palette.accent)
        .accessibilityValue("\(Formatters.duration(player.currentTime)) of \(Formatters.duration(player.duration))")
        HStack {
            Text(Formatters.duration(player.currentTime))
                .font(TypeRole.metadata.monospacedDigit())
                .foregroundStyle(Palette.textSecondary)
            Spacer()
            Button { player.skip(-15) } label: { Image(systemName: "gobackward.15") }
                .accessibilityLabel("Back 15 seconds")
                .frame(minWidth: minTouchTarget, minHeight: minTouchTarget)
            Button { player.togglePlay(captureActive: captureActive) } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").font(.title2)
            }
            .disabled(captureActive)
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
            .frame(minWidth: minTouchTarget, minHeight: minTouchTarget)
            Button { player.skip(15) } label: { Image(systemName: "goforward.15") }
                .accessibilityLabel("Forward 15 seconds")
                .frame(minWidth: minTouchTarget, minHeight: minTouchTarget)
            Spacer()
            Menu {
                Picker("Speed", selection: $player.rate) {
                    ForEach(RecordingPlayer.rates, id: \.self) { Text(Self.rateLabel($0)).tag($0) }
                }
            } label: {
                Text(Self.rateLabel(player.rate))
                    .font(TypeRole.metadata.monospacedDigit().weight(.semibold))
                    .frame(minWidth: minTouchTarget, minHeight: minTouchTarget)
            }
            .accessibilityLabel("Playback speed \(Self.rateLabel(player.rate))")
        }
        .foregroundStyle(Palette.textPrimary)
    }

    static func rateLabel(_ rate: Float) -> String {
        rate == rate.rounded() ? "\(Int(rate))×" : String(format: "%g×", rate)
    }
}
