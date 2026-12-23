//
//  AudioSessionController.swift
//  WhispererIOS
//
//  The app's one AVAudioSession client (spec S04: one mic session per device). Configures
//  `.playAndRecord`, activates and deactivates, asks for the microphone only when the user starts
//  a recording, and turns system notifications into capture decisions:
//
//  - interruption began        → `onInterruption`        (caller pauses with `.interruption`)
//  - interruption ended        → `onInterruptionEnded`   (caller stays paused: never auto-resume)
//  - route: old device gone    → `onRouteLost`           (caller pauses with `.routeLost`)
//  - route: anything else      → `onRouteChanged`        (input name refresh)
//  - media services were reset → `onMediaServicesReset`  (caller rebuilds the engine, pauses)
//

import AVFAudio
import Foundation

@MainActor
final class AudioSessionController {
    var onInterruption: (() -> Void)?
    var onInterruptionEnded: ((_ systemSuggestsResume: Bool) -> Void)?
    var onRouteLost: (() -> Void)?
    var onRouteChanged: (() -> Void)?
    var onMediaServicesReset: (() -> Void)?

    private let session = AVAudioSession.sharedInstance()
    private var observers: [NSObjectProtocol] = []
    private(set) var isActive = false

    init() {}

    // MARK: - Permission

    /// Asks only if undetermined. Call from a user-initiated start.
    func ensureMicrophonePermission() async throws {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return
        case .denied:
            throw WhispererErrorCode.microphoneDenied
        case .undetermined:
            let granted = await AVAudioApplication.requestRecordPermission()
            guard granted else { throw WhispererErrorCode.microphoneDenied }
        @unknown default:
            throw WhispererErrorCode.microphoneDenied
        }
    }

    // MARK: - Activation

    /// Configures and activates the session. Throws `.audioSessionFailed` (e.g. a call is active).
    func activate() throws {
        do {
            try session.setCategory(.playAndRecord, mode: .default,
                                    options: [.allowBluetoothHFP, .defaultToSpeaker])
            try session.setPreferredIOBufferDuration(0.02)
            try session.setActive(true)
            isActive = true
            startObserving()
        } catch {
            Logger.error("Capture: audio session activation failed — \((error as NSError).domain) \((error as NSError).code)", subsystem: .audio)
            throw WhispererErrorCode.audioSessionFailed
        }
    }

    func deactivate() {
        stopObserving()
        guard isActive else { return }
        isActive = false
        do {
            try session.setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            Logger.warning("Capture: audio session deactivation failed — \((error as NSError).code)", subsystem: .audio)
        }
    }

    /// The current input's user-visible name ("iPhone Microphone", "AirPods Pro").
    var currentInputName: String? {
        session.currentRoute.inputs.first?.portName
    }

    // MARK: - Notifications

    private func startObserving() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification,
                                            object: session, queue: .main) { [weak self] note in
            let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let rawOptions = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            MainActor.assumeIsolated { self?.handleInterruption(rawType: rawType, rawOptions: rawOptions) }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification,
                                            object: session, queue: .main) { [weak self] note in
            let rawReason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            MainActor.assumeIsolated { self?.handleRouteChange(rawReason: rawReason) }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
                                            object: session, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleMediaServicesReset() }
        })
    }

    private func stopObserving() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
    }

    private func handleInterruption(rawType: UInt?, rawOptions: UInt?) {
        guard let rawType, let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
        switch type {
        case .began:
            Logger.info("Capture: audio interruption began", subsystem: .audio)
            onInterruption?()
        case .ended:
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions ?? 0)
            Logger.info("Capture: audio interruption ended (system suggests resume: \(options.contains(.shouldResume)))", subsystem: .audio)
            onInterruptionEnded?(options.contains(.shouldResume))
        @unknown default:
            break
        }
    }

    private func handleRouteChange(rawReason: UInt?) {
        guard let rawReason, let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason) else { return }
        if reason == .oldDeviceUnavailable {
            Logger.info("Capture: input route lost", subsystem: .audio)
            onRouteLost?()
        } else {
            onRouteChanged?()
        }
    }

    private func handleMediaServicesReset() {
        Logger.warning("Capture: media services were reset", subsystem: .audio)
        isActive = false
        onMediaServicesReset?()
    }
}
