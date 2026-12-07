//
//  AppState.swift
//  Whisperer
//
//  Global application state machine for recording workflow
//

import AppKit
import Combine
import FluidAudio
import Foundation
import IOKit.pwr_mgt
import os

enum ActiveMode: Equatable {
    case dictation
    case rewrite
}

enum RecordingState: Equatable {
    case idle
    case recording(startTime: Date)
    case stopping
    case transcribing(audioPath: URL)
    case inserting(text: String)
    case downloadingModel(progress: Double)
    case rewriting

    var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }

    var displayText: String {
        switch self {
        case .idle:
            return "Ready"
        case .recording:
            return "Listening..."
        case .stopping:
            return "Stopping..."
        case .transcribing:
            return "Transcribing..."
        case .inserting:
            return "Entering text..."
        case .downloadingModel(let progress):
            return "Downloading model... \(Int(progress * 100))%"
        case .rewriting:
            return "Rewriting..."
        }
    }
}

@MainActor
class AppState: ObservableObject {
    static let shared = AppState()

    @Published var state: RecordingState = .idle {
        didSet {
            if (oldValue == .idle) != (state == .idle) {
                // Fast polls only while something records (energy, 2026-11-09).
                DockPresenceMonitor.shared.setFastPolling(state != .idle)
                HealthManager.shared.setActiveCadence(state != .idle)
            }
            // Notify observers when state changes
            NotificationCenter.default.post(name: NSNotification.Name("AppStateChanged"), object: nil)
            if state == .idle, dictationPendingAfterMeetingStop, !isMeetingMode {
                DispatchQueue.main.async { [weak self] in self?.startDictationPendingAfterMeetingStop() }
            }
            if state == .idle, let backend = pendingActivationAfterDownload {
                // A download that finished mid-recording activates the moment the recording ends.
                pendingActivationAfterDownload = nil
                DispatchQueue.main.async { [weak self] in self?.activateBackendAfterDownload(backend) }
            }
            if case .recording = state {} else {
                micConnectingName = nil
                muteDeferredUntilInputLive = false
            }
            if state == .idle, captureFailure?.isTerminal == false {
                // A warning is about the recording in progress ("trying to restart the
                // microphone…"). With the recording over it is no longer true, and it sat on
                // the menu bar panel next to "Ready" (2026-11-09).
                captureFailure = nil
            }
            if state == .idle {
                // Zero waveform data without touching renderer count or the timer — the timer
                // stays running if the menu bar popover or dictation HUD is still visible.
                waveformState.resetAmplitudes()
                targetAppIcon = nil
                lastTargetAppBundleID = nil
                activeMode = .dictation
                activeAIModeName = nil
                isHandsFreeRecording = false
                showHandsFreeToast = false
                isMicMuted = false
                isPaused = false
                PermissionManager.shared.resumePolling()
                // Reset key listener state so hands-free flags don't get stuck when
                // recording ends naturally (stall watchdog) rather than via key press.
                keyListener?.resetToggleState()
            }
        }
    }
    let waveformState = WaveformState()
    @Published var errorMessage: String?

    @Published var privacyShield = PrivacyShieldSnapshot()
    var pendingMeetingStarts = 0
    @Published var privacyShieldInstallerBusy = false {
        didSet { shield_set_capture_blocked(privacyShieldInstallerBusy) }
    }

    func allowCaptureDuringAudioSetup() -> Bool {
        guard !privacyShieldInstallerBusy else {
            errorMessage = "Wait for the audio driver installation to finish before recording."
            return false
        }
        return true
    }


    /// Non-nil while the microphone is failing to deliver audio. Drives the Island's `.failed`
    /// row, which is the only failure surface that outlives `state == .idle` — the overlay
    /// panel and its silent-meeting toast both disappear the moment capture resets, which is
    /// why the 2026-09-14 failure was invisible for 68 minutes.
    @Published var captureFailure: CaptureFailure?

    /// A capture problem worth interrupting the user for.
    struct CaptureFailure: Equatable {
        let verdict: InputHealthVerdict
        /// False while recovery is still running — the message is a warning, not an epitaph.
        let isTerminal: Bool
        let occurredAt: Date

        var message: String { isTerminal ? verdict.terminalMessage : verdict.userMessage }
        /// Offer in-app repair only for the two conditions Whisperer can actually fix itself.
        var canSelfRepair: Bool { verdict.isSelfRepairable }
    }

    /// Capture went silent but recovery is still in progress. Warns without tearing anything down.
    func reportCaptureTrouble(_ verdict: InputHealthVerdict) {
        // Don't downgrade a terminal failure back to a warning.
        if captureFailure?.isTerminal == true { return }
        // Silence from a device that otherwise looks fine is something recovery fixes by moving
        // to another microphone, usually within a second. An error sound, a system notification
        // and a red banner for that is the ugly part — stay quiet, and say something only if the
        // recovery fails (`reportCaptureFailure`) or succeeds (`noteInputSwitched`).
        if verdict == .healthy {
            Logger.info("Input silent — recovering quietly", subsystem: .audio)
            return
        }
        captureFailure = CaptureFailure(verdict: verdict, isTerminal: false, occurredAt: Date())
        announceCaptureFailure(verdict, isTerminal: false)
    }

    /// Capture has failed for good.
    func reportCaptureFailure(_ verdict: InputHealthVerdict) {
        captureFailure = CaptureFailure(verdict: verdict, isTerminal: true, occurredAt: Date())
        errorMessage = verdict.terminalMessage
        announceCaptureFailure(verdict, isTerminal: true)
    }

    /// Short, calm note shown after recovery moved the recording to another microphone.
    @Published var inputSwitchNotice: String?
    /// Name of the Bluetooth microphone that is still waking up, or nil. The HUD shows
    /// "Connecting AirPods…" instead of "Listening…" so the user does not talk into a dead link.
    @Published var micConnectingName: String?
    /// Output muting waits for the Bluetooth input to carry sound: a call-mode link negotiating
    /// while its output is being muted is the worst moment to touch that device.
    private var muteDeferredUntilInputLive = false

    func noteInputConnecting(_ name: String?) {
        guard micConnectingName != name else { return }
        micConnectingName = name
        guard name == nil, muteDeferredUntilInputLive else { return }
        muteDeferredUntilInputLive = false
        if muteOtherAudioDuringRecording, case .recording = state { audioMuter?.muteSystemAudio() }
    }

    /// Mutes now, or once the Bluetooth input is live. Returns after scheduling either.
    private func muteOtherAudioWhenInputLive() {
        guard muteOtherAudioDuringRecording else { return }
        if audioRecorder?.isInputConnecting == true {
            muteDeferredUntilInputLive = true
        } else {
            audioMuter?.muteSystemAudio()
        }
    }
    private var inputSwitchNoticeTask: Task<Void, Never>?

    func noteInputSwitched(to deviceName: String) {
        Logger.info("Input switched to \(deviceName) — recording continues", subsystem: .audio)
        // The recording is healthy again; a lingering warning would contradict the notice.
        if captureFailure?.isTerminal == false { captureFailure = nil }
        showNotice("Your microphone wasn't responding — switched to \(deviceName).")
    }

    /// A calm, self-expiring line in the menu panel for something Whisperer fixed on its own.
    func showNotice(_ text: String) {
        inputSwitchNotice = text
        inputSwitchNoticeTask?.cancel()
        inputSwitchNoticeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled else { return }
            self?.inputSwitchNotice = nil
        }
    }

    /// The input hardware changed (plugged, unplugged, default switched): whatever a previous
    /// failure said about the old setup no longer applies, and leaving it up made the menu bar
    /// panel read "No sound is reaching Whisperer" next to "Ready".
    func clearStaleCaptureFailureAfterDeviceChange() {
        guard state == .idle, let failure = captureFailure else { return }
        if errorMessage == failure.message { errorMessage = nil }
        captureFailure = nil
    }

    /// Audio came back on its own.
    func clearCaptureFailure() {
        guard captureFailure != nil else { return }
        captureFailure = nil
        Logger.info("Capture recovered — audio is flowing again", subsystem: .audio)
    }

    /// Un-mute / restore the gain on the input device behind a self-repairable failure.
    ///
    /// Driven by the repair button on the Island failure row. On success the failure clears
    /// immediately; audio either resumes on the live engine or the next recording starts clean.
    func repairCaptureInput() {
        guard let failure = captureFailure, failure.canSelfRepair else { return }
        guard let deviceID = audioRecorder?.engineDeviceID
                ?? AudioDeviceManager.currentDefaultInputDeviceID() else {
            Logger.warning("Capture repair requested but no input device resolved", subsystem: .audio)
            return
        }

        var repaired = false
        switch failure.verdict {
        case .muted:
            repaired = InputHealthProbe.unmuteInput(deviceID: deviceID)
        case .gainZero:
            repaired = InputHealthProbe.restoreInputLevel(deviceID: deviceID, to: 0.75)
        default:
            return
        }

        if repaired {
            Logger.info("Capture repair applied for \(failure.verdict.logCode)", subsystem: .audio)
            clearCaptureFailure()
        } else {
            // The device refused the write — it is almost certainly muted in hardware or by
            // another app. Say so rather than silently doing nothing.
            Logger.warning("Capture repair for \(failure.verdict.logCode) was rejected by the device",
                           subsystem: .audio)
            errorMessage = "Couldn't turn the microphone back on — check System Settings ▸ Sound ▸ Input."
        }
    }

    /// The two channels that reach a user who is looking at Zoom full-screen, not at Whisperer.
    private func announceCaptureFailure(_ verdict: InputHealthVerdict, isTerminal: Bool) {
        soundPlayer?.playErrorSound()
        UserAlertNotifier.shared.post(
            title: isTerminal ? "Recording stopped — no audio" : "Whisperer isn't hearing anything",
            body: verdict.userMessage
        )
    }

    /// Languages already reported as unsupported by the active ASR model, so the notice is shown
    /// once per app session instead of on every recording.
    private var reportedUnforceableLanguages: Set<TranscriptionLanguage> = []

    /// The selected language has no prompt in the loaded model, so it transcribes unconditioned.
    /// Surfaced through `errorMessage` — the same banner every other transcription degradation uses.
    private func reportLanguageForcingUnavailable(_ language: TranscriptionLanguage) {
        guard reportedUnforceableLanguages.insert(language).inserted else { return }
        errorMessage = "\(language.displayName) isn't supported by the current speech model — transcription will be less accurate."
    }
    @Published var liveTranscription: String = ""  // Live transcription during recording
    @Published var recordingSessionID: UUID = UUID()  // Forces SwiftUI state reset between recordings

    /// Built on the first preview callback of a recording. Dictionary compilation has the same
    /// per-recording staleness contract as the meeting editor and must not repeat at 2–3 Hz.
    private var livePreviewProtectedCasingWords: Set<String>?

    /// The committed VAD chunks of the recording in progress, kept so the polisher can read the
    /// silence between them.
    ///
    /// A string cannot carry where the speaker stopped, and that is the one signal that says where
    /// a sentence ended. The chunks are already produced for history persistence; this only retains
    /// them until the endpoint. Cleared at every recording start — see `committedChunks(matching:)`
    /// for why a stale or divergent set is discarded rather than used.
    private var committedChunks: [DeterministicPolisher.Chunk] = []

    /// The in-flight history insert for the recording that just stopped.
    ///
    /// Held only so the post-processing update can await it. The insert and the update are both
    /// detached Tasks started microseconds apart against the same row, and nothing ordered them:
    /// when the update ran first it threw `recordNotFound` into a `try?` and the polished text was
    /// gone, leaving a row that showed the raw transcript with no enhancement marker. Ordering two
    /// writes to one record is the fix; making the failure loud is the backstop.
    private var historySaveTask: Task<Void, Never>?

    // Latest committed transcript for macOS Services provider
    private(set) var lastTranscribedText: String = ""
    private(set) var lastTranscriptionDate: Date?
    @Published var muteOtherAudioDuringRecording: Bool = true {  // Mute other audio sources during recording
        didSet {
            UserDefaults.standard.set(muteOtherAudioDuringRecording, forKey: "muteOtherAudioDuringRecording")
        }
    }
    @Published var liveTranscriptionEnabled: Bool = true {  // Show live transcription preview during recording
        didSet {
            UserDefaults.standard.set(liveTranscriptionEnabled, forKey: "liveTranscriptionEnabled")
        }
    }

    // Per-app writing style. Resolved once at recording start from the destination bundle ID,
    // which `TextInjector.captureTargetApp()` freezes before our overlay steals focus — the
    // frontmost app at *injection* time is us, so this cannot be read later.
    @Published var perAppStyleEnabled: Bool = true {
        didSet {
            UserDefaults.standard.set(perAppStyleEnabled, forKey: "perAppStyleEnabled")
        }
    }

    /// The destination app's profile for the recording in flight. `.unknown` — today's behaviour
    /// in every respect — whenever the feature is off, the app is unrecognised, or there is no
    /// destination at all.
    private(set) var currentStyleProfile: AppStyleProfile = .unknown

    // Prompt words — biases recognition toward specific vocabulary
    // Whisper: passed as initial_prompt. Parakeet: fed into CTC vocabulary boosting.
    @Published var promptWords: [String] = [] {
        didSet {
            UserDefaults.standard.set(promptWords, forKey: "promptWords")
            reconfigureVocabularyBoosting()
        }
    }
    @Published var promptWordsEnabled: Bool = true {
        didSet {
            UserDefaults.standard.set(promptWordsEnabled, forKey: "promptWordsEnabled")
            reconfigureVocabularyBoosting()
        }
    }

    /// Assembled prompt words string for whisper.cpp initial_prompt.
    /// Formatted as a simple comma-separated list — whisper treats this as "previous context"
    /// and biases recognition toward these words.
    var promptWordsString: String? {
        guard promptWordsEnabled, !promptWords.isEmpty else { return nil }
        return promptWords.joined(separator: ", ")
    }

    /// Approximate token count for prompt words (~4 characters per token, including ", " separators)
    var promptWordsTokenCount: Int {
        guard !promptWords.isEmpty else { return 0 }
        let totalChars = promptWords.joined(separator: ", ").count
        return max(1, (totalChars + 3) / 4)  // ceil(totalChars / 4)
    }

    /// Whisper initial_prompt hard limit: 224 tokens (model architecture constraint)
    static let maxPromptWordsTokens = 224

    // System-wide dictation opt-in (default OFF for App Store compliance)
    @Published var systemWideDictationEnabled: Bool = false {
        didSet {
            UserDefaults.standard.set(systemWideDictationEnabled, forKey: "systemWideDictationEnabled")
            if systemWideDictationEnabled {
                startGlobalDictation()
            } else {
                stopGlobalDictation()
            }
        }
    }

    #if !APP_STORE
    // Auto-paste opt-in — when enabled, uses Accessibility to simulate Cmd+V.
    // When disabled, transcribed text is copied to clipboard only.
    @Published var autoPasteEnabled: Bool = false {
        didSet {
            UserDefaults.standard.set(autoPasteEnabled, forKey: "autoPasteEnabled")
            if autoPasteEnabled {
                PermissionManager.shared.enableAccessibilityTracking()
            } else {
                PermissionManager.shared.disableAccessibilityTracking()
            }
        }
    }
    #endif

    // In-app transcription mode (no Accessibility required)
    @Published var isInAppMode: Bool = false
    @Published var lastInAppTranscription: String = ""

    // Onboarding
    @Published var hasCompletedOnboarding: Bool = false {
        didSet {
            UserDefaults.standard.set(hasCompletedOnboarding, forKey: "hasCompletedOnboarding")
        }
    }

    // Language selection for transcription
    @Published var selectedLanguage: TranscriptionLanguage = .english {
        didSet {
            UserDefaults.standard.set(selectedLanguage.rawValue, forKey: "selectedLanguage")

            // The built-in engine streams in the user's languages; install a newly chosen one.
            if systemLivePreviewInstance != nil, builtinEngineLanguages != Self.builtinLanguages(
                config: routingConfig, selected: oldValue, extras: extraLivePreviewLanguages) {
                startBuiltinEngine()
            }

            // SpeechAnalyzer needs re-prepare for new locale (model download may be required)
            if selectedBackendType == .speechAnalyzer && isModelLoaded && oldValue != selectedLanguage {
                Logger.info("Language changed to \(selectedLanguage.displayName), re-preparing SpeechAnalyzer", subsystem: .model)
                releaseCurrentBridge()
                preloadSpeechAnalyzer()
            }
            // The built-in engine streams in the user's languages; install any new one.
            if systemLivePreviewInstance != nil && oldValue != selectedLanguage {
                startBuiltinEngine()
            }
        }
    }

    // Model selection
    @Published var selectedModel: WhisperModel = .largeTurboQ5
    /// Every speech-model download in flight, one record per model. The single source of truth
    /// for download UI — see `ModelDownloadProgress.swift` for why there is no shared percent.
    @Published private(set) var modelDownloads: [ModelAsset: ModelDownloadProgress] = [:]
    /// Why a model's last download failed, until the user retries it. Shown inline on its row.
    @Published private(set) var modelDownloadFailures: [ModelAsset: String] = [:]
    private var modelDownloadTasks: [ModelAsset: Task<Void, Never>] = [:]
    /// A backend whose download finished while a recording was running; activated on idle.
    private var pendingActivationAfterDownload: BackendType?

    /// The Whisper model downloading, preferring the selected one when several are.
    var downloadingModel: WhisperModel? {
        if modelDownloads[.whisper(selectedModel)] != nil { return selectedModel }
        for asset in modelDownloads.keys { if case .whisper(let model) = asset { return model } }
        return nil
    }

    /// Fraction for the download the user is most likely waiting on: the selected engine's,
    /// else any. For single-number surfaces only; rows read `modelDownloads[asset]`.
    var downloadProgress: Double {
        if let asset = selectedEngineAsset, let progress = modelDownloads[asset] { return progress.fraction }
        return modelDownloads.values.first?.fraction ?? 0
    }
    /// Set when a Whisper model finishes downloading but hasn't been activated yet.
    /// Allows the user to keep recording on the current model and activate when ready.
    @Published var readyToActivateModel: WhisperModel? = nil

    // Component references
    var audioRecorder: AudioRecorder?
    var keyListener: GlobalKeyListener?
    var textInjector: TextInjector?
    var audioMuter: AudioMuter?
    var soundPlayer: SoundPlayer?

    // Audio device management
    let audioDeviceManager = AudioDeviceManager.shared

    // Main-thread watchdog: forces state to .idle if stuck in .recording/.stopping.
    // Uses DispatchSourceTimer on the main RunLoop — independent of Swift cooperative thread pool.
    private var stateWatchdog: DispatchSourceTimer?
    private var lastStopActivityTime: Date?
    private var stopWatchdogStartTime: Date?

    // Audio-progress watchdog: independent of AudioRecorder's internal state machine.
    // Bumped by every onAmplitudeUpdate callback. If 15s elapses with no bump while
    // state == .recording, we know the recording is stuck — dump state (DEBUG) and force idle.
    private var lastAmplitudeUpdateTime: Date?
    private let audioProgressStallTimeout: TimeInterval = 15.0

    // Audio quality watchdog: tracks when non-silent audio was last observed.
    // Distinct from lastAmplitudeUpdateTime — callbacks can arrive with rms=0 (broken pipeline).
    // When callbacks flow but amplitude is always zero for 5s+, dump state (DEBUG).
    private var lastNonSilentAmplitudeTime: Date?
    private var hasTriggeredSilentAudioDump: Bool = false

    /// Called from the onAmplitudeUpdate callback chain. Cheap; runs ~100x/sec.
    func noteAudioActivity(amplitude: Float) {
        lastAmplitudeUpdateTime = Date()
        if amplitude >= 0.001 {
            lastNonSilentAmplitudeTime = Date()
        }
        // RMS fallback for the silence watcher (no-op when VAD is available or speech latched).
        if isMeetingMode {
            meetingSilenceWatcher.feedRMS(amplitude)
            if let session = activeMeetingSession {
                meetingSilenceWatcher.updateElapsed(session.elapsedSeconds)
            }
        }
    }

    /// Read-only accessors for StuckStateDumper.
    var lastAmplitudeUpdateTimeForDebug: Date? { lastAmplitudeUpdateTime }
    var lastNonSilentAmplitudeTimeForDebug: Date? { lastNonSilentAmplitudeTime }
    var hasTriggeredSilentAudioDumpForDebug: Bool { hasTriggeredSilentAudioDump }
    var streamingTranscriberIsNil: Bool { streamingTranscriber == nil }
    var loadedModelForDebug: WhisperModel? { loadedModel }
    var sileroVADIsNilForDebug: Bool { sileroVAD == nil }
    var modelPoolForDebug: ModelPool? { modelPool }
    var llmEnabledForDebug: Bool { llmEnabled }
    var selectedLLMModelForDebug: LLMModelVariant { selectedLLMModel }
    var llmPostProcessorForDebug: LLMPostProcessor? { llmPostProcessor }

    // Pre-loaded transcription backend - keeps model in memory for instant recording start
    var whisperBridge: TranscriptionBackend?

    /// Read-only access to the pre-loaded backend for file transcription
    var fileTranscriptionBridge: TranscriptionBackend? { whisperBridge }

    /// Singleton manager for file-based transcription — owned here so state survives tab navigation
    let fileTranscriptionManager = FileTranscriptionManager()

    /// Shown when Fn/hotkey is pressed while file transcription is occupying the model
    @Published var showFileTranscribingToast: Bool = false {
        didSet {
            NotificationCenter.default.post(name: NSNotification.Name("AppStateChanged"), object: nil)
        }
    }

    /// Selected transcription backend engine
    @Published var selectedBackendType: BackendType = .whisperCpp
    @Published var selectedParakeetModel: ParakeetModelVariant = .v3

    /// Cached Apple Speech supported language codes (populated after SpeechAnalyzer prepares)
    @Published private(set) var speechAnalyzerSupportedLanguageCodes: Set<String> = []

    /// User-facing hint when the selected language isn't supported by the current backend
    var languageCompatibilityHint: String? {
        guard selectedLanguage != .auto else { return nil }
        guard !selectedBackendType.supportsLanguage(
            selectedLanguage,
            parakeetVariant: selectedParakeetModel,
            speechAnalyzerLanguageCodes: speechAnalyzerSupportedLanguageCodes
        ) else { return nil }

        switch selectedBackendType {
        case .whisperCpp, .nemotron, .nemotronHebrew, .qwen3asr, .whisperKit: return nil
        case .parakeet:
            return selectedParakeetModel == .v2
                ? "Parakeet v2 supports English only — language will be ignored"
                : "\(selectedLanguage.displayName) isn't supported by Parakeet — language will be auto-detected"
        case .speechAnalyzer:
            return "\(selectedLanguage.displayName) isn't available in Apple Speech — will use system language"
        }
    }

    /// Display name of the model actively used for transcription (for history records)
    var activeModelDisplayName: String {
        switch loadedBackendType ?? selectedBackendType {
        case .whisperCpp: return selectedModel.displayName
        case .parakeet: return selectedParakeetModel.displayName
        case .nemotron: return "Nemotron Multilingual"
        case .nemotronHebrew: return "Nemotron Hebrew"
        case .qwen3asr: return "Qwen3 ASR"
        case .speechAnalyzer: return "Apple Speech"
        case .whisperKit: return "WhisperKit Turbo"
        }
    }
    private var loadedModel: WhisperModel? = nil
    private var loadedParakeetModel: ParakeetModelVariant? = nil
    @Published var isModelLoaded: Bool = false {
        didSet {
            if isModelLoaded { showModelLoadingToast = false }
        }
    }
    @Published var showModelLoadingToast: Bool = false {
        didSet {
            NotificationCenter.default.post(name: NSNotification.Name("AppStateChanged"), object: nil)
        }
    }
    @Published var showClipboardToast: Bool = false {
        didSet {
            NotificationCenter.default.post(name: NSNotification.Name("AppStateChanged"), object: nil)
        }
    }
    @Published var isHandsFreeRecording: Bool = false
    @Published var isMicMuted: Bool = false { didSet { syncArchivePause() } }
    /// Pause recording (soft pause — engine runs, samples discarded, and not archived either).
    @Published var isPaused: Bool = false { didSet { syncArchivePause() } }

    /// Keeps the session file skipping exactly what the transcriber skips — see
    /// `AudioRecorder.isArchivePaused`. Mute counts: a muted mic must not keep recording to disk.
    private func syncArchivePause() {
        // In a meeting, mute silences only the microphone: the call goes on being recorded.
        let meetingMute = isMicMuted && isMeetingMode
        audioRecorder?.isMicSilenced = meetingMute
        audioRecorder?.isArchivePaused = isPaused || (isMicMuted && !meetingMute) || meetingInterlude == .listening
    }

    // MARK: Dictation during a meeting (state)

    /// A dictation the user started on top of a live meeting — see `beginMeetingInterlude()`.
    /// `nil` when none. Published for the HUD card and the meeting surfaces' "paused" badge.
    @Published private(set) var meetingInterlude: MeetingInterludePhase? {
        didSet {
            guard oldValue != meetingInterlude else { return }
            syncArchivePause()
            NotificationCenter.default.post(name: NSNotification.Name("AppStateChanged"), object: nil)
        }
    }
    /// Live text of the dictation running during a meeting. Separate from `liveTranscription`,
    /// which the meeting's own transcriber writes.
    @Published private(set) var interludeLiveText = ""
    /// The dictation's transcriber. Read from the audio thread by the meeting's sample closure,
    /// the same way `streamingTranscriber` is.
    private var interludeTranscriber: StreamingTranscriber?
    /// Meeting audio captured while the dictation's final decode runs. Fed to the meeting as soon
    /// as that decode returns, so the meeting loses nothing and never competes with it.
    private let interludeBacklog = MeetingSampleBacklog()
    /// The running finish (decode → cleanup → paste) of a meeting dictation, so a meeting stop
    /// can let it land before stopping a transcriber that shares its model.
    private var interludeFinishTask: Task<Void, Never>?
    /// Feeds the live meeting's diarizer. Stored so the post-dictation backlog reaches it too.
    private var meetingDiarizerFeed: (([Float]) -> Void)?
    /// The shortcut was pressed while a meeting was saving its last seconds; the dictation starts
    /// the moment the meeting lets go of the recorder, if the key is still held.
    private var dictationPendingAfterMeetingStop = false
    @Published var isOutputAudioMuted: Bool = true  // Runtime toggle for system audio mute during recording
    @Published var showHandsFreeToast: Bool = false {
        didSet {
            NotificationCenter.default.post(name: NSNotification.Name("AppStateChanged"), object: nil)
        }
    }

    // Dictionary learning notification — shown when a correction is promoted to an entry.
    //
    // Silent learning is indistinguishable from a bug the first time it surprises you, so a
    // promotion is always announced and always undoable. Undo tombstones the pair, which is
    // why the toast has to be reachable: it is the only place the user can reject a word at
    // the moment they still remember correcting it.
    @Published var learnedEntryToast: DictionaryEntry? = nil {
        didSet {
            NotificationCenter.default.post(name: NSNotification.Name("AppStateChanged"), object: nil)
        }
    }

    func showLearnedEntryToast(_ entry: DictionaryEntry) {
        learnedEntryToast = entry
        let entryID = entry.id
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard let self, self.learnedEntryToast?.id == entryID else { return }
            self.learnedEntryToast = nil
        }
    }

    func dismissLearnedEntryToast() {
        learnedEntryToast = nil
    }

    // Meeting detection notification — shown when a conference app is detected while idle.
    @Published var showMeetingDetectedToast: Bool = false {
        didSet {
            NotificationCenter.default.post(name: NSNotification.Name("AppStateChanged"), object: nil)
        }
    }
    @Published var detectedMeetingApp: MeetingDetector.DetectedMeetingApp? = nil

    func showMeetingNotification(app: MeetingDetector.DetectedMeetingApp) {
        // One owner decides: excluded app, join-only calendar meeting, a recording already on,
        // or auto-record's countdown. See `MeetingSessionCoordinator`.
        guard MeetingSessionCoordinator.shared.shouldPresentDetection(app) else { return }
        detectedMeetingApp = app
        showMeetingDetectedToast = true
        #if canImport(FluidAudio)
        // Kick off engine warm passes as soon as a meeting is detected — before the user
        // taps Start Recording — so the ANE compile costs are already paid.
        MeetingEngines.shared.prefetch()
        #endif
        // Long enough to notice and answer while a call is getting started. The token keeps an
        // earlier prompt's timer from closing a newer one.
        let token = UUID()
        meetingPromptToken = token
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.meetingPromptSeconds * 1_000_000_000))
            guard let self, self.showMeetingDetectedToast, self.meetingPromptToken == token else { return }
            // A countdown in progress keeps its card until it starts or is cancelled.
            if MeetingSessionCoordinator.shared.countdownSecondsLeft != nil { return }
            self.dismissMeetingNotification()
            MeetingSessionCoordinator.shared.detectionCardClosed()
        }
    }

    /// How long the meeting-detected prompt stays up unanswered.
    static let meetingPromptSeconds: Double = 45

    /// The one-time recording acknowledgment (Guideline 2.5.14). A new key, so the current
    /// wording (consent, automatic recording, calendar) is shown once even to users who accepted
    /// the earlier, microphone-only text.
    @Published var hasAcknowledgedMeetingRecording: Bool = UserDefaults.standard.bool(forKey: "meetingRecordingAcknowledged.v2") {
        didSet { UserDefaults.standard.set(hasAcknowledgedMeetingRecording, forKey: "meetingRecordingAcknowledged.v2") }
    }
    private var meetingPromptToken: UUID?

    func dismissMeetingNotification() {
        showMeetingDetectedToast = false
        detectedMeetingApp = nil
    }

    /// Which backend type is currently loaded (may differ from selectedBackendType while browsing tabs)
    @Published var loadedBackendType: BackendType? = nil

    // Whisper model load state
    @Published var isLoadingWhisper: Bool = false
    private var whisperLoadTask: Task<Void, Never>?

    // Parakeet model download/load state
    var isDownloadingParakeet: Bool { modelDownloads.keys.contains { if case .parakeet = $0 { return true } else { return false } } }
    @Published var isLoadingParakeet: Bool = false
    @Published var parakeetDownloadStatus: String = ""
    private var parakeetLoadTask: Task<Void, Never>?

    // Nemotron multilingual streaming model state
    var isDownloadingNemotron: Bool { modelDownloads[.nemotron] != nil }
    @Published var isLoadingNemotron: Bool = false
    @Published var nemotronDownloadStatus: String = ""
    var nemotronLoadTask: Task<Void, Never>?
    #if canImport(FluidAudio)
    var nemotronBridgeInstance: NemotronBridge?
    #endif

    /// The built-in engine: Apple's on-device dictation (`SystemLivePreviewBridge`), streaming
    /// live text into the HUD and the meeting transcript for whichever engine the user picked.
    /// Nothing to download or keep resident: the OS owns the model, so this is created once and
    /// never released.
    private(set) var systemLivePreviewInstance: SystemLivePreviewBridge? {
        didSet { builtinEngineLoaded = systemLivePreviewInstance != nil }
    }
    /// Whether the built-in engine exists. Published because the bridge itself is not.
    @Published private(set) var builtinEngineLoaded: Bool = false
    /// Apple dictation status per language the user dictates in — drives the Settings and
    /// onboarding install prompts and `builtinEngineDrivesLiveText`.
    @Published private(set) var systemLanguageStatuses: [TranscriptionLanguage: SystemLanguageStatus] = [:]
    private var systemLanguageInstallTasks: [TranscriptionLanguage: Task<Void, Never>] = [:]

    // Nemotron Hebrew streaming model state
    var isDownloadingNemotronHebrew: Bool { modelDownloads[.nemotronHebrew] != nil }
    @Published var isLoadingNemotronHebrew: Bool = false
    @Published var nemotronHebrewDownloadStatus: String = ""
    var nemotronHebrewLoadTask: Task<Void, Never>?
    #if canImport(FluidAudio)
    var nemotronHebrewBridgeInstance: NemotronHebrewBridge?
    #endif

    // Qwen3-ASR-1.7B (Open ASR Leaderboard leader) model state
    var isDownloadingQwen3ASR: Bool { modelDownloads[.qwen3] != nil }
    @Published var isLoadingQwen3ASR: Bool = false
    @Published var qwen3asrDownloadStatus: String = ""
    var qwen3asrLoadTask: Task<Void, Never>?
    #if canImport(FluidAudio)
    var qwen3asrBridgeInstance: Qwen3ASRBridge?
    #endif

    // WhisperKit CoreML backend state
    var isDownloadingWhisperKit: Bool { modelDownloads[.whisperKit] != nil }
    @Published var isLoadingWhisperKit: Bool = false
    @Published var whisperKitDownloadStatus: String = ""
    var whisperKitLoadTask: Task<Void, Never>?

    // Parakeet EOU (streaming live preview) download/load state
    @Published var isDownloadingEou: Bool = false
    @Published var eouDownloadProgress: Double = 0
    @Published var eouDownloadStatus: String = ""
    // The old LivePreviewEngine class was removed; the name is now the streaming-engine protocol (LivePreviewEngine.swift)

    // SpeechAnalyzer (macOS 26+) load state
    @Published var isLoadingSpeechAnalyzer: Bool = false
    @Published var speechAnalyzerStatus: String = ""
    private var speechAnalyzerLoadTask: Task<Void, Never>?

    /// True while a model is being *loaded* into memory — the one thing that must not overlap
    /// another load or a backend switch. Downloads are deliberately not part of it: they run in
    /// the background and must never freeze the Models tab or block picking another model.
    var isModelBusy: Bool {
        isLoadingWhisper ||
        isLoadingParakeet ||
        isLoadingNemotron ||
        isLoadingNemotronHebrew ||
        isLoadingQwen3ASR ||
        isDownloadingEou ||
        isLoadingSpeechAnalyzer ||
        isLoadingWhisperKit
    }

    /// True while a model file is being fetched (as opposed to loaded into memory).
    var isDownloadingAnyModel: Bool { !modelDownloads.isEmpty }

    /// What the header says instead of "Ready" while dictation cannot start; nil once it can.
    /// `.idle` alone only means "not recording" — it says nothing about whether a model is loaded.
    var modelPreparationText: String? {
        guard !isModelLoaded else { return nil }
        if let asset = selectedEngineAsset {
            if let progress = modelDownloads[asset] {
                return "Downloading \(asset.displayName)\u{2026} \(Int(progress.fraction * 100))%"
            }
            if modelDownloadFailures[asset] != nil { return "Download failed \u{2014} open Models to retry" }
        }
        if isModelBusy { return "Loading \(selectedEngineAsset?.displayName ?? "model")\u{2026}" }
        if isDownloadingAnyModel { return "Downloading model\u{2026} \(Int(downloadProgress * 100))%" }
        return "No model yet \u{2014} pick one in Models"
    }

    // LLM post-processing
    @Published var llmEnabled: Bool = false {
        didSet {
            // Never in the China edition, whatever was stored.
            if llmEnabled, !MarketPolicy.allows(.aiDictationModes) {
                llmEnabled = false
                return
            }
            // AI dictation modes are a Pro feature: refuse to turn them on without it.
            if llmEnabled, !ProAccess.allows(.ai) {
                llmEnabled = false
                errorMessage = ProAccess.lockedMessage(for: .ai)
                return
            }
            UserDefaults.standard.set(llmEnabled, forKey: "llmEnabled")
            if llmEnabled {
                preloadLLM()
            } else {
                // Cancel any in-flight load before unloading
                llmLoadTask?.cancel()
                llmLoadTask = nil
                llmModelSwitchTask?.cancel()
                llmModelSwitchTask = nil

                let memBefore = BenchmarkUtilities.currentMemoryMB()
                let processorToUnload = llmPostProcessor
                llmPostProcessor = nil
                rewriteModeService = nil
                Logger.info("LLM disabled, unloaded (process memory: \(String(format: "%.0f", memBefore))MB)", subsystem: .model)
                Task { await processorToUnload?.unloadModel() }
            }
        }
    }
    @Published var selectedLLMModel: LLMModelVariant = LLMModelVariant.marketDefault {
        didSet {
            UserDefaults.standard.set(selectedLLMModel.rawValue, forKey: "selectedLLMModel")
            if llmEnabled {
                // Cancel any in-flight LLM load and pending model switch to prevent duplicates
                llmLoadTask?.cancel()
                llmLoadTask = nil
                llmModelSwitchTask?.cancel()

                // Unload old model — delay before loading new one to let ARC release GPU buffers
                let memBefore = BenchmarkUtilities.currentMemoryMB()
                Logger.info("Switching LLM: unloading old model (\(String(format: "%.0f", memBefore))MB)", subsystem: .model)
                let processorToSwitch = llmPostProcessor
                llmPostProcessor = nil
                rewriteModeService = nil
                Task { await processorToSwitch?.unloadModel() }

                llmModelSwitchTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 500_000_000) // 500ms for ARC to release GPU buffers
                    guard let self, self.llmEnabled, !Task.isCancelled else { return }
                    let memAfter = BenchmarkUtilities.currentMemoryMB()
                    Logger.info("LLM unload freed \(String(format: "%.0f", memBefore - memAfter))MB, loading new model", subsystem: .model)
                    self.preloadLLM()
                }
            }
        }
    }
    @Published var llmPostProcessor: LLMPostProcessor?
    @Published var activeAIModeName: String?
    private var llmLoadTask: Task<Void, Never>?
    private var llmModelSwitchTask: Task<Void, Never>?

    // Filler word removal (strips "um", "uh", "er" from final output)
    @Published var fillerWordRemovalEnabled: Bool = false {
        didSet {
            UserDefaults.standard.set(fillerWordRemovalEnabled, forKey: "fillerWordRemovalEnabled")
        }
    }

    // List formatting (detects and formats spoken numbered/bulleted lists)
    @Published var listFormattingEnabled: Bool = false {
        didSet {
            UserDefaults.standard.set(listFormattingEnabled, forKey: "listFormattingEnabled")
        }
    }
    @Published var listFormattingAIEnabled: Bool = false {
        didSet {
            UserDefaults.standard.set(listFormattingAIEnabled, forKey: "listFormattingAIEnabled")
        }
    }

    // Add a trailing space after inserted transcription so the cursor is ready for the next word
    @Published var appendTrailingSpace: Bool = false {
        didSet {
            UserDefaults.standard.set(appendTrailingSpace, forKey: "appendTrailingSpace")
        }
    }

    private var dictionaryRebuildObserver: Any?
    private var appActivationObserver: Any?
    private var systemSleepObserver: Any?
    private var systemWakeObserver: Any?
    /// When sleep paused the running meeting, so wake knows to resume it (and not a pause the
    /// user made themselves).
    private var meetingPausedForSleepAt: Date?
    /// Asleep longer than this, the call is over: wake ends the meeting the normal way.
    static let meetingSleepResumeLimit: TimeInterval = 30 * 60
    /// Compute spent before the meeting began, so its stop can log what the meeting itself cost.
    private var meetingComputeBaseline: (snapshot: ComputeLedger.Snapshot, at: Date)?
    private var clipboardNotificationObserver: Any?

    // Pre-loaded Silero VAD for voice activity detection
    private var sileroVAD: SileroVAD?
    @Published var isVADLoaded: Bool = false

    // Silent-meeting detection
    private(set) var meetingSilenceWatcher: MeetingSilenceWatcher = MeetingSilenceWatcher()
    /// The other side of the call — see `MeetingCallAudioController`. Lives for one meeting.
    let meetingCallAudio = MeetingCallAudioController()
    @Published var showSilentMeetingToast: Bool = false {
        didSet { NotificationCenter.default.post(name: NSNotification.Name("AppStateChanged"), object: nil) }
    }
    private var silenceWatcherObserver: AnyCancellable?

    // Streaming transcription
    private var streamingTranscriber: StreamingTranscriber?

    /// Nemotron's per-chunk language guesses from the meeting that just stopped, kept for the
    /// refiner's language timeline to fold in as a prior. Copied out at stop rather than read on
    /// demand: `stopInAppRecording()` tears the transcriber down asynchronously, so by the time
    /// the refine pass runs there is nothing left to ask. Tagged with the meeting it came from so
    /// a re-run on some *other* meeting cannot pick up a stranger's evidence.
    private(set) var lastMeetingNemotronTally: (meetingID: UUID, tally: [String: Int])?

    /// Which ASR backend produced the live transcript of the meeting that just ended.
    ///
    /// Read by `MeetingTranscriptRefiner` to decide whether a second decode is an upgrade or a
    /// downgrade: after Qwen3 it is a downgrade for every language without a measured
    /// specialist. Captured at stop because the borrowed bridge is released moments later.
    private(set) var lastMeetingASREngine: (meetingID: UUID, engine: BackendType)?

    /// Where the running meeting's transcript text comes from, decided when its recording starts.
    /// With `.accumulatedPartials` the saved cards are Apple dictation's words, not the borrowed
    /// decoder's, which `lastMeetingASREngine` must reflect at stop.
    private var meetingTranscriptFeed: MeetingCoordinatorFeed?

    // Per-chunk LLM correction coordinator
    private let chunkLLMCoordinator = ChunkLLMCoordinator()

    // Batches greedy corrections that are in flight at the same moment. Rebuilt when the processor
    // or the mode's repetition penalty changes, because both are baked into its runners.
    private var llmBatchScheduler: BatchedLLMScheduler?
    private weak var llmBatchSchedulerProcessor: LLMPostProcessor?
    private var llmBatchSchedulerPenalty: Float = .nan

    // Long-record session state
    private var currentSessionID: UUID?
    private var idleSleepAssertion: IOPMAssertionID = 0
    /// The history row `forceIdleFromWatchdog` finalized with partial text, kept so the real
    /// transcription can repair it when it finishes. See `repairForceIdledSession`.
    private var forceIdledSession: (id: UUID, archivedFileName: String?, duration: Double)?

    // Meeting mode
    @Published private(set) var activeMeetingSession: MeetingSession? {
        // The bar's X lasts for one recording: when the meeting is gone the next one starts with it.
        didSet { if activeMeetingSession == nil, meetingIndicatorHidden { meetingIndicatorHidden = false } }
    }
    /// The user pressed the X on the recording bar. The bar stays away for this recording; the menu bar
    /// icon (with its recording dot) is what shows it is still going. See `MeetingIndicator.swift`.
    @Published var meetingIndicatorHidden: Bool = false
    private(set) var meetingAudioFileURL: String?
    var isMeetingMode: Bool { activeMeetingSession != nil }
    /// A meeting is being captured right now (not just finishing up): what the menu bar's recording dot shows.
    var isRecordingMeeting: Bool { isMeetingMode && state.isRecording }
    /// A meeting records silently on both edges. The feature exists to make starting one cost
    /// nothing socially — a Tink mid-call announces it, and the Pop at the end announces it to
    /// everyone still on the line. Deliberately independent of the Sound Effects picker, which
    /// governs dictation: "Default" there must not put a sound into a meeting.
    var suppressesFeedbackSound: Bool { isMeetingMode }
    private var isMeetingStopInFlight = false
    #if canImport(FluidAudio)
    /// Live speaker diarization for the current meeting. Nil on non-Nemotron backends
    /// or when the diarizer model isn't on disk — the meeting then records exactly as
    /// it did before, everything under "Speaker 1".
    private var meetingSpeakerCoordinator: MeetingSpeakerCoordinator?
    /// Serializes `coordinator.feed()` calls. Feeding an actor from the audio callback
    /// without chaining lets re-entrancy across the ANE `await` interleave buffers.
    private var diarizerFeedTask: Task<Void, Never>?
    /// Committed text for the coordinator, on its own chain. It used to share `diarizerFeedTask`
    /// with the diarizer's audio, so every text update waited behind every queued audio batch;
    /// once the diarizer fell behind real time the queue grew and live meeting text stopped
    /// moving ("worked, then stuck at 0:25", 2026-11-08). Now text waits at most for the one
    /// coordinator call in flight.
    private var coordinatorTextTask: Task<Void, Never>?
    /// Audio queued on `diarizerFeedTask` and not yet fed. Past `diarizerMaxBacklogSamples` new
    /// batches only advance the coordinator's clock until the queue drains.
    nonisolated private let diarizerPendingSamples = OSAllocatedUnfairLock(initialState: 0)
    private static let diarizerMaxBacklogSamples = 16_000 * 3

    /// Queue `work` on the coordinator's text chain, off the main actor, strictly in order.
    private func enqueueCoordinatorText(_ coordinator: MeetingSpeakerCoordinator,
                                        _ work: @escaping @Sendable (MeetingSpeakerCoordinator) async -> Void) {
        coordinatorTextTask = Task.detached(priority: .userInitiated) { [previous = coordinatorTextTask] in
            await previous?.value
            await work(coordinator)
        }
    }

    /// Queue a diarizer audio batch, off the main actor, strictly in order and bounded.
    private func enqueueDiarizerAudio(_ coordinator: MeetingSpeakerCoordinator, _ batch: [Float]) {
        let pending = diarizerPendingSamples
        let behind = pending.withLock { value -> Bool in
            let behind = value >= Self.diarizerMaxBacklogSamples
            value += batch.count
            return behind
        }
        diarizerFeedTask = Task.detached(priority: .userInitiated) { [previous = diarizerFeedTask] in
            await previous?.value
            await coordinator.feed(batch, diarize: !behind)
            pending.withLock { $0 -= batch.count }
        }
    }

    /// Everything queued for the coordinator has been handed over.
    private func drainCoordinatorChains() async {
        await diarizerFeedTask?.value
        await coordinatorTextTask?.value
        diarizerFeedTask = nil
        coordinatorTextTask = nil
        diarizerPendingSamples.withLock { $0 = 0 }
    }
    /// Enforces the monotonic accumulated-transcript contract on the `.transcriberAccumulated`
    /// feed (Qwen3). Reset at the start of every in-app recording — a snapshot carried over
    /// from the previous meeting would make the next meeting's first update look like a shrink.
    private var meetingTranscriptAccumulator = MeetingTranscriptAccumulator()
    /// The coordinator's not-yet-attributed text and Apple's still-volatile words after it; the
    /// meeting's live line is the two joined. See the `.accumulatedPartials` wiring.
    private var meetingPendingTail = ""
    private var meetingVolatileTail = ""
    /// Words the built-in engine has settled (timed path) — the live tail starts after them.
    private var meetingSettledWordCount = 0
    /// Finds the words after the settled ones without re-splitting the whole accumulated text on every update.
    private var meetingVolatileTracker = VolatileTailTracker()
    /// The ASR backend a meeting borrowed and must hand back, or nil when no meeting holds one.
    ///
    /// Meetings need a backend whose live output is the **growing accumulated transcript** that
    /// speaker attribution diffs against. Qwen3 and Nemotron both qualify — Nemotron natively,
    /// Qwen3 through `StreamingTranscriber.onTranscription` filtered by
    /// `MeetingTranscriptAccumulator`. Qwen3 is preferred because it is usually the backend the
    /// user already dictates with, so the meeting loads nothing at all.
    ///
    /// Meetings do not take a backend by switching `selectedBackendType`. That switch cost a
    /// teardown plus a reload on the way in and again on the way out — ~62s per meeting for
    /// anyone whose dictation backend didn't match, with the return leg landing on top of the
    /// post-meeting AI work. The bridge is loaded alongside the user's backend and released
    /// through `ModelWorkQueue` once the AI tail has drained.
    private var meetingBorrowedBackend: BackendType?

    /// True while a meeting holds its own Nemotron bridge. Nemotron's teardown protection is
    /// specific to it, so the checks scattered through `releaseCurrentBridge` keep asking this
    /// rather than the enum.
    private var meetingOwnsNemotron: Bool { meetingBorrowedBackend == .nemotron }

    /// True while a meeting holds the Qwen3 bridge and must release it when the meeting ends.
    /// False when the meeting merely *reuses* the user's own resident Qwen3 — in that case the
    /// bridge belongs to dictation and the meeting must not tear it down.
    private var meetingOwnsQwen3 = false

    /// Read-only view for `StuckStateDumper`. A meeting that borrowed a bridge and never gave it
    /// back is one of the states a stall dump has to be able to distinguish.
    var meetingBorrowedBackendForDebug: BackendType? { meetingBorrowedBackend }
    /// Set when free memory was too tight to hold the user's backend and Nemotron at once,
    /// so the user's bridge was evicted for the duration of the meeting and must be reloaded
    /// afterwards. `selectedBackendType` is still never written.
    private var meetingEvictedUserBackend = false
    #endif

    /// The backend the in-app recording path (meetings, workspace recorder) should drive.
    ///
    /// A meeting borrows Nemotron through its own bridge instead of switching
    /// `selectedBackendType`, so while one is running this reports `.nemotron` and the
    /// user's dictation backend stays exactly as they left it.
    var effectiveInAppBackend: BackendType {
        #if canImport(FluidAudio)
        if meetingBorrowedBackend == .nemotron, nemotronBridgeInstance != nil { return .nemotron }
        if meetingBorrowedBackend == .qwen3asr, qwen3asrBridgeInstance != nil { return .qwen3asr }
        #endif
        return selectedBackendType
    }

    /// The `TranscriptionBackend` the in-app recording path should decode through.
    ///
    /// Usually `whisperBridge`, which holds whatever the user dictates with. It differs when a
    /// meeting borrowed Qwen3 while the user dictates with something else: `whisperBridge` still
    /// points at the user's backend, and decoding the meeting through it would contradict
    /// `effectiveInAppBackend` — the coordinator would be wired for Qwen3's accumulated feed
    /// while a different engine produced the text.
    ///
    /// Nemotron is absent here on purpose: it is not a `TranscriptionBackend` and reaches
    /// `StreamingTranscriber` as a separate `nemotronBridge` argument.
    var inAppTranscriptionBridge: TranscriptionBackend? {
        #if canImport(FluidAudio)
        if meetingBorrowedBackend == .qwen3asr, let qwen3 = qwen3asrBridgeInstance { return qwen3 }
        #endif
        return whisperBridge
    }

    @Published var meetingWindowIsVisible: Bool = false {
        didSet { NotificationCenter.default.post(name: NSNotification.Name("AppStateChanged"), object: nil) }
    }

    // Language routing
    private var modelPool: ModelPool?
    @Published var routingConfig: LanguageRoutingConfig = .load() {
        didSet {
            // Re-initialize routing infrastructure when config changes
            if routingConfig.isRoutingEnabled != oldValue.isRoutingEnabled ||
               routingConfig.allowedLanguages != oldValue.allowedLanguages {
                if routingConfig.isRoutingEnabled {
                    Logger.info("Routing config changed, re-initializing language routing", subsystem: .model)
                    preloadLanguageRouting()
                } else {
                    Logger.info("Routing disabled, releasing model pool", subsystem: .model)
                    modelPool?.releaseAll()
                    modelPool = nil
                }
            }
            // The built-in engine streams in the user's languages; install any new one. Compared on
            // the derived list, so switching routing on or changing the start language counts too.
            if systemLivePreviewInstance != nil, builtinEngineLanguages != Self.builtinLanguages(
                config: oldValue, selected: selectedLanguage, extras: extraLivePreviewLanguages) {
                startBuiltinEngine()
            }
        }
    }
    @Published var activeRouteInfo: String?
    @Published var isLiveTranscriptionRTL: Bool = false

    // MCP server
    @Published var mcpEnabled: Bool = UserDefaults.standard.object(forKey: "mcpEnabled") as? Bool ?? false {
        didSet { UserDefaults.standard.set(mcpEnabled, forKey: "mcpEnabled") }
    }
    @Published var mcpPort: Int = 8080 {
        didSet { UserDefaults.standard.set(mcpPort, forKey: "mcpPort") }
    }
    @Published var mcpServerRunning: Bool = false
    @Published var mcpLANEnabled: Bool = false {
        didSet { UserDefaults.standard.set(mcpLANEnabled, forKey: "mcpLANEnabled") }
    }
    /// Optional user-supplied public URL (e.g. from Cloudflare Tunnel, Tailscale Funnel, ngrok).
    /// When non-empty and valid, this overrides the derived URL in the UI and client configs.
    @Published var mcpCustomURL: String = "" {
        didSet { UserDefaults.standard.set(mcpCustomURL, forKey: "mcpCustomURL") }
    }
    @Published var mcpBonjourReady: Bool = false
    @Published var mcpBonjourHostname: String? = nil  // machine's .local hostname, set at launch

    // MCP bearer token — generated once and persisted for authentication
    @Published var mcpBearerToken: String = {
        if let existing = UserDefaults.standard.string(forKey: "mcpBearerToken") {
            return existing
        }
        let token = UUID().uuidString
        UserDefaults.standard.set(token, forKey: "mcpBearerToken")
        return token
    }()

    /// Whether loopback clients must present the access token. Off by default: on loopback the
    /// Host/Origin check already blocks browsers, and local processes could read the token
    /// from client configs anyway (see MCPAuthPolicy). LAN access always requires it.
    @Published var mcpRequireToken: Bool = UserDefaults.standard.bool(forKey: "mcpRequireToken") {
        didSet { UserDefaults.standard.set(mcpRequireToken, forKey: "mcpRequireToken") }
    }

    /// The effective token requirement the server enforces.
    var mcpTokenRequired: Bool { mcpRequireToken || mcpLANEnabled }

    /// Replaces the access token. Clients configured with the old one must be updated.
    func regenerateMCPToken() {
        let token = MCPAuthPolicy.makeToken()
        UserDefaults.standard.set(token, forKey: "mcpBearerToken")
        mcpBearerToken = token
        Logger.info("MCP access token regenerated", subsystem: .app)
    }

    // Meeting detection camera opt-in
    @Published var cameraDetectionEnabled: Bool = UserDefaults.standard.bool(forKey: "cameraDetectionEnabled") {
        didSet { UserDefaults.standard.set(cameraDetectionEnabled, forKey: "cameraDetectionEnabled") }
    }

    /// Returns true when mcpCustomURL contains a parseable http/https URL.
    var mcpCustomURLIsValid: Bool {
        let trimmed = mcpCustomURL.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme,
              (scheme == "http" || scheme == "https"),
              url.host != nil else { return false }
        return true
    }

    /// URL shown in the UI and copied to the clipboard.
    /// Priority: custom URL (if valid) → .local mDNS (if LAN enabled) → localhost.
    var mcpServerURL: String {
        let custom = mcpCustomURL.trimmingCharacters(in: .whitespaces)
        if !custom.isEmpty && mcpCustomURLIsValid { return custom }
        if mcpLANEnabled, let hostname = mcpBonjourHostname {
            return "http://\(hostname):\(mcpPort)/mcp"
        }
        return "http://localhost:\(mcpPort)/mcp"
    }

    /// What client configs and snippets should point at: the URL plus the token, only when
    /// the server will actually demand it.
    var mcpConnectionInfo: MCPConnectionInfo {
        MCPConnectionInfo(url: mcpServerURL, token: mcpTokenRequired ? mcpBearerToken : nil)
    }

    private var currentAudioURL: URL?
    private var lastTargetAppName: String?
    private var lastTargetAppBundleID: String?
    @Published var targetAppIcon: NSImage?

    // Rewrite mode
    @Published var activeMode: ActiveMode = .dictation
    #if !APP_STORE
    var textSelectionService: TextSelectionService?
    #endif
    var rewriteModeService: RewriteModeService?

    // Model path for selected whisper.cpp model
    private var modelPath: URL {
        ModelDownloader.shared.modelPath(for: selectedModel)
    }

    // Recordings directory
    private var recordingsDir: URL {
        let fileManager = FileManager.default
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let recordingsDir = appSupport.appendingPathComponent("Whisperer/Recordings")
        try? fileManager.createDirectory(at: recordingsDir, withIntermediateDirectories: true)
        return recordingsDir
    }

    private init() {
        // Load saved model selection
        if let savedModel = UserDefaults.standard.string(forKey: "selectedModel"),
           let model = WhisperModel(filename: savedModel) {
            selectedModel = model
        }

        // Load mute preference (default true if not set)
        if UserDefaults.standard.object(forKey: "muteOtherAudioDuringRecording") != nil {
            muteOtherAudioDuringRecording = UserDefaults.standard.bool(forKey: "muteOtherAudioDuringRecording")
        }

        // Load live transcription preference (default true if not set)
        if UserDefaults.standard.object(forKey: "liveTranscriptionEnabled") != nil {
            liveTranscriptionEnabled = UserDefaults.standard.bool(forKey: "liveTranscriptionEnabled")
        }

        // Load language preference (default English)
        if let savedLang = UserDefaults.standard.string(forKey: "selectedLanguage"),
           let lang = TranscriptionLanguage(rawValue: savedLang) {
            selectedLanguage = lang
        }

        // Load system-wide dictation preference (default OFF)
        if UserDefaults.standard.object(forKey: "systemWideDictationEnabled") != nil {
            // Use _systemWideDictationEnabled to avoid triggering didSet during init
            _systemWideDictationEnabled = Published(wrappedValue: UserDefaults.standard.bool(forKey: "systemWideDictationEnabled"))
        }

        #if !APP_STORE
        // Load auto-paste preference. Default ON for direct distribution — clipboard-only is App Store compliance, not the preferred UX.
        if UserDefaults.standard.object(forKey: "autoPasteEnabled") != nil {
            _autoPasteEnabled = Published(wrappedValue: UserDefaults.standard.bool(forKey: "autoPasteEnabled"))
        } else {
            _autoPasteEnabled = Published(wrappedValue: true)
            UserDefaults.standard.set(true, forKey: "autoPasteEnabled")
        }

        // Enable accessibility tracking if auto-paste was previously enabled
        if autoPasteEnabled {
            PermissionManager.shared.enableAccessibilityTracking()
        }
        // A grant a differently-signed build left behind shows ON in System Settings but is not
        // trusted; reset it and ask again. Covers Accessibility (meeting detection needs it even
        // with auto-paste off) and Microphone. Replaces a one-shot reset that only ran with
        // auto-paste on and re-prompted only users who had not finished onboarding.
        if !AppEnvironment.isRunningTests {
            StalePermissionRepair.check()
        }
        #endif

        // Load onboarding state
        if UserDefaults.standard.object(forKey: "hasCompletedOnboarding") != nil {
            _hasCompletedOnboarding = Published(wrappedValue: UserDefaults.standard.bool(forKey: "hasCompletedOnboarding"))
        }

        // Load backend type and Parakeet model selection
        if let savedBackend = UserDefaults.standard.string(forKey: "selectedBackendType"),
           let backend = BackendType(rawValue: savedBackend) {
            if backend == .nemotron || backend == .speechAnalyzer {
                // Nemotron was the default from 2026-11-03 for its live text, which the built-in
                // engine (Apple dictation) now provides beside any engine. Apple Speech left the
                // picker for the same reason: Apple's recognizer already runs as the live preview.
                // Hand these users the current default instead of an engine they cannot pick.
                selectedBackendType = BackendType.defaultBackend
                UserDefaults.standard.set(selectedBackendType.rawValue, forKey: "selectedBackendType")
                Logger.info("Migrated engine \(backend.displayName) → \(selectedBackendType.displayName)", subsystem: .model)
            } else if MarketPolicy.isChinaEdition, !BackendType.selectable.contains(backend) {
                // The China edition offers Qwen3-ASR only.
                selectedBackendType = BackendType.defaultBackend
                UserDefaults.standard.set(selectedBackendType.rawValue, forKey: "selectedBackendType")
            } else {
                selectedBackendType = backend
            }
        } else if UserDefaults.standard.string(forKey: "selectedBackendType") == "MLX" {
            selectedBackendType = .parakeet
            UserDefaults.standard.set(BackendType.parakeet.rawValue, forKey: "selectedBackendType")
        } else if UserDefaults.standard.object(forKey: "selectedBackendType") == nil {
            // First launch — whisper.cpp with Whisperer V3. See `BackendType.defaultBackend`.
            selectedBackendType = BackendType.defaultBackend
        }
        if let savedParakeet = UserDefaults.standard.string(forKey: "selectedParakeetModel"),
           let parakeetModel = ParakeetModelVariant(rawValue: savedParakeet) {
            selectedParakeetModel = parakeetModel
        }

        // Load LLM settings
        if UserDefaults.standard.object(forKey: "llmEnabled") != nil {
            _llmEnabled = Published(wrappedValue: UserDefaults.standard.bool(forKey: "llmEnabled") && ProAccess.allows(.ai) && MarketPolicy.allows(.aiDictationModes))
        }
        // The key is written only in selectedLLMModel's didSet, so its absence means the user never
        // touched the picker — they fall through to the current default (Qwen3.5-4B MTP, the model
        // the Correct prompt is measured against). A stored
        // value is a deliberate choice and is preserved, including "Whisperer V3": silently pulling
        // 1.6GB onto someone who picked the 0.3GB model is a surprise, not a migration.
        if let savedLLMModel = UserDefaults.standard.string(forKey: "selectedLLMModel"),
           let llmModel = LLMModelVariant(rawValue: savedLLMModel) {
            // Migrate old default 4B to the faster MTP variant
            // (and a stored model this market cannot download falls back to the market default)
            var migrated: LLMModelVariant = llmModel == .qwen3_5_4B ? LLMModelVariant.marketDefault : llmModel
            if !migrated.isAvailableInThisMarket || !LLMModelVariant.available.contains(migrated) { migrated = LLMModelVariant.marketDefault }
            _selectedLLMModel = Published(wrappedValue: migrated)
        }
        // Initialize AIModeManager (triggers migration from legacy LLMTask/PromptProfile)
        _ = AIModeManager.shared

        // Load prompt words
        if let savedPromptWords = UserDefaults.standard.stringArray(forKey: "promptWords") {
            _promptWords = Published(wrappedValue: savedPromptWords)
        }
        if UserDefaults.standard.object(forKey: "promptWordsEnabled") != nil {
            _promptWordsEnabled = Published(wrappedValue: UserDefaults.standard.bool(forKey: "promptWordsEnabled"))
        }
        if UserDefaults.standard.object(forKey: "perAppStyleEnabled") != nil {
            _perAppStyleEnabled = Published(wrappedValue: UserDefaults.standard.bool(forKey: "perAppStyleEnabled"))
        }

        // Load filler word, list formatting, and trailing space settings
        if UserDefaults.standard.object(forKey: "fillerWordRemovalEnabled") != nil {
            _fillerWordRemovalEnabled = Published(wrappedValue: UserDefaults.standard.bool(forKey: "fillerWordRemovalEnabled"))
        }
        if UserDefaults.standard.object(forKey: "listFormattingEnabled") != nil {
            _listFormattingEnabled = Published(wrappedValue: UserDefaults.standard.bool(forKey: "listFormattingEnabled"))
        }
        if UserDefaults.standard.object(forKey: "listFormattingAIEnabled") != nil {
            _listFormattingAIEnabled = Published(wrappedValue: UserDefaults.standard.bool(forKey: "listFormattingAIEnabled"))
        }
        if UserDefaults.standard.object(forKey: "appendTrailingSpace") != nil {
            _appendTrailingSpace = Published(wrappedValue: UserDefaults.standard.bool(forKey: "appendTrailingSpace"))
        }

        // Observe dictionary rebuilds to reconfigure CTC vocabulary boosting
        dictionaryRebuildObserver = NotificationCenter.default.addObserver(
            forName: .dictionaryDidRebuild, object: nil, queue: .main
        ) { [weak self] _ in
            // `queue: .main` delivers on the main thread; the closure type is just nonisolated.
            MainActor.assumeIsolated { self?.reconfigureVocabularyBoosting() }
        }

        #if !APP_STORE
        // Recheck accessibility when app becomes active (user returns from System Settings)
        appActivationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard self != nil else { return }
            Task { @MainActor in
                PermissionManager.shared.recheckAccessibilityIfNeeded()
            }
        }
        #endif

        // The Mac is going to sleep (lid closed): the meeting pauses — nothing is written for the
        // time asleep and its clock stops — and resumes on wake, the microphone brought back by
        // the long-form recovery. Left running, the input vanished under it, wake found no audio
        // and the meeting was abandoned without its overview, its duration counting the sleep
        // (2026-11-09). A long sleep means the call is over: wake ends the meeting normally.
        systemSleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let session = self.activeMeetingSession, session.isRecording,
                      !self.isMeetingStopInFlight, !self.isPaused else { return }
                self.isPaused = true
                self.meetingPausedForSleepAt = Date()
                Logger.info("System sleep — meeting paused", subsystem: .app)
            }
        }
        systemWakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let pausedAt = self.meetingPausedForSleepAt else { return }
                self.meetingPausedForSleepAt = nil
                guard let session = self.activeMeetingSession, session.isRecording else { return }
                let slept = Date().timeIntervalSince(pausedAt)
                if slept > Self.meetingSleepResumeLimit {
                    Logger.info("Wake after \(Int(slept / 60)) min asleep — ending the meeting", subsystem: .app)
                    self.isPaused = false
                    Task { await session.stopRecording() }
                } else {
                    Logger.info("Wake after \(Int(slept)) s — meeting resumed", subsystem: .app)
                    self.isPaused = false
                }
            }
        }

        // Show clipboard toast when text is copied
        clipboardNotificationObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name("TextCopiedToClipboard"), object: nil, queue: .main
        ) { [weak self] _ in
            guard self != nil else { return }
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.showClipboardToast = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                    self?.showClipboardToast = false
                }
            }
        }

        // Load MCP server settings
        if UserDefaults.standard.object(forKey: "mcpEnabled") != nil {
            _mcpEnabled = Published(wrappedValue: UserDefaults.standard.bool(forKey: "mcpEnabled"))
        }
        if UserDefaults.standard.object(forKey: "mcpPort") != nil {
            _mcpPort = Published(wrappedValue: UserDefaults.standard.integer(forKey: "mcpPort"))
        }
        if UserDefaults.standard.object(forKey: "mcpLANEnabled") != nil {
            _mcpLANEnabled = Published(wrappedValue: UserDefaults.standard.bool(forKey: "mcpLANEnabled"))
        }
        if let custom = UserDefaults.standard.string(forKey: "mcpCustomURL") {
            _mcpCustomURL = Published(wrappedValue: custom)
        }

        // Start monitoring audio device changes (for UI device picker only)
        audioDeviceManager.startMonitoring()

        // Wire per-chunk LLM corrector. Uses applyLLMPostProcessing, which guards on llmEnabled and
        // model loaded before invoking the LLM; the enqueue sites guard on
        // mode.supportsChunkProcessing and on arm B owning the mode.
        chunkLLMCoordinator.corrector = { [weak self] text, fragment in
            guard let self else { return text }
            return await self.applyLLMPostProcessing(text, fragment: fragment)
        }
    }

    // MARK: - Prompt Words

    /// Add a prompt word if under the token limit. Returns false if rejected (duplicate, empty, or over limit).
    func addPromptWord(_ word: String) -> Bool {
        let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        // Check for duplicates (case-insensitive)
        guard !promptWords.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else {
            Logger.debug("Prompt word '\(trimmed)' already exists", subsystem: .transcription)
            return false
        }

        // Check token limit (~4 chars per token, account for ", " separator)
        let separatorChars = promptWords.isEmpty ? 0 : 2  // ", " before new word
        let newChars = trimmed.count + separatorChars
        let currentChars = promptWords.isEmpty ? 0 : promptWords.joined(separator: ", ").count
        let newTokenCount = max(1, (currentChars + newChars + 3) / 4)
        guard newTokenCount <= Self.maxPromptWordsTokens else {
            Logger.warning("Prompt word limit reached (\(promptWordsTokenCount)/\(Self.maxPromptWordsTokens) tokens)", subsystem: .transcription)
            return false
        }

        promptWords.append(trimmed)
        Logger.info("Added prompt word: '\(trimmed)' (\(promptWordsTokenCount)/\(Self.maxPromptWordsTokens) tokens)", subsystem: .transcription)
        return true
    }

    /// Remove a prompt word by value
    func removePromptWord(_ word: String) {
        promptWords.removeAll { $0 == word }
        Logger.debug("Removed prompt word: '\(word)'", subsystem: .transcription)
    }

    // MARK: - Model Selection

    /// Check if a model is downloaded
    func isModelDownloaded(_ model: WhisperModel) -> Bool {
        ModelDownloader.shared.isModelDownloaded(model)
    }

    /// Select a model (must be downloaded first)
    func selectModel(_ model: WhisperModel) {
        guard state == .idle else { return }

        guard isModelDownloaded(model) else {
            Logger.warning("Cannot select model \(model.displayName) - not downloaded", subsystem: .model)
            return
        }

        // Picking a Whisper model is picking the Whisper engine. This used to change only the
        // model: on Qwen3 or Parakeet, clicking a Whisper row did nothing at all (the stored
        // Whisper model already matched, so it returned "already selected"), and even a different
        // model left the old engine in charge (2026-11-08).
        if selectedBackendType != .whisperCpp {
            selectedModel = model
            UserDefaults.standard.set(model.rawValue, forKey: "selectedModel")
            if let requiredLanguage = model.supportedLanguage { selectedLanguage = requiredLanguage }
            selectBackend(.whisperCpp)
            return
        }

        guard model != selectedModel || loadedModel != model else {
            Logger.debug("Model \(model.displayName) already selected", subsystem: .model)
            return
        }

        selectedModel = model
        UserDefaults.standard.set(model.rawValue, forKey: "selectedModel")
        Logger.info("Switched to model: \(model.displayName)", subsystem: .model)

        // Auto-set language for language-restricted models
        if let requiredLanguage = model.supportedLanguage {
            selectedLanguage = requiredLanguage
        }

        // Release any existing bridge (may be from a different backend)
        releaseCurrentBridge()
        preloadModel()
    }

    /// Select a Parakeet model variant
    func selectParakeetModel(_ model: ParakeetModelVariant) {
        guard state == .idle else { return }

        // As for Whisper: picking a Parakeet model is picking the Parakeet engine.
        if selectedBackendType != .parakeet {
            selectedParakeetModel = model
            UserDefaults.standard.set(model.rawValue, forKey: "selectedParakeetModel")
            selectBackend(.parakeet)
            return
        }

        guard model != selectedParakeetModel || loadedParakeetModel != model else {
            Logger.info("Parakeet \(model.displayName) already selected", subsystem: .model)
            return
        }

        selectedParakeetModel = model
        UserDefaults.standard.set(model.rawValue, forKey: "selectedParakeetModel")
        Logger.info("Switched to Parakeet model: \(model.displayName)", subsystem: .model)

        // Cancel any in-flight Parakeet load
        parakeetLoadTask?.cancel()
        parakeetLoadTask = nil

        // Release any existing bridge (may be from a different backend)
        releaseCurrentBridge()
        preloadModel()
    }

    /// Make `backend` the active one after a download the user kicked off from the Models tab.
    ///
    /// The click that started the download *was* the pick, so the model has to end up loaded.
    /// `selectBackend` alone isn't enough: it bails when `selectedBackendType` already names
    /// this backend, which is exactly the case where a previous attempt left the selection set
    /// but no bridge resident.
    func activateBackendAfterDownload(_ backend: BackendType) {
        guard state == .idle else {
            // Finished mid-recording: switch the moment the recording ends, not never.
            pendingActivationAfterDownload = backend
            return
        }
        if selectedBackendType == backend {
            guard !(isModelLoaded && loadedBackendType == backend) else { return }
            preloadModel()
        } else {
            selectBackend(backend)
        }
    }

    /// Switch the active transcription backend
    func selectBackend(_ backend: BackendType) {
        guard state == .idle else { return }
        // Re-picking the current backend is a no-op only when it is actually resident; when the
        // selection is stale (a load failed, or a meeting evicted the bridge) the click has to
        // still produce a loaded model rather than silently doing nothing.
        if backend == selectedBackendType {
            if !(isModelLoaded && loadedBackendType == backend) { preloadModel() }
            return
        }

        // Release current bridge and all satellite resources BEFORE switching
        releaseCurrentBridge()

        selectedBackendType = backend
        UserDefaults.standard.set(backend.rawValue, forKey: "selectedBackendType")
        Logger.info("Switched backend to \(backend.displayName)", subsystem: .model)

        // Parakeet/Nemotron/Qwen3ASR don't use the WhisperCpp routing pipeline
        if (backend == .parakeet || backend == .nemotron || backend == .nemotronHebrew || backend == .qwen3asr) && modelPool != nil {
            modelPool?.releaseAll()
            modelPool = nil
        }

        preloadModel()
    }

    /// Release the active transcription bridge and all satellite resources (EOU, VAD, CTC)
    func releaseCurrentBridge() {
        // The built-in engine (Apple dictation, `systemLivePreviewInstance`) is permanent: a backend
        // switch never releases it, because it drives live text for every other engine.

        let memBefore = BenchmarkUtilities.currentMemoryMB()

        // Cancel in-flight load tasks to prevent them from setting the bridge after we nil it
        whisperLoadTask?.cancel()
        whisperLoadTask = nil
        parakeetLoadTask?.cancel()
        parakeetLoadTask = nil
        speechAnalyzerLoadTask?.cancel()
        speechAnalyzerLoadTask = nil
        #if canImport(FluidAudio)
        // A meeting's Nemotron load must survive a backend switch.
        if !meetingOwnsNemotron {
            nemotronLoadTask?.cancel()
            nemotronLoadTask = nil
        }
        #else
        nemotronLoadTask?.cancel()
        nemotronLoadTask = nil
        #endif
        nemotronHebrewLoadTask?.cancel()
        nemotronHebrewLoadTask = nil
        // Downloads are not cancelled here: a download is the user's, and switching engines
        // while one runs must not silently throw it away. Only loads belong to the bridge.
        whisperKitLoadTask?.cancel()
        whisperKitLoadTask = nil
        isLoadingWhisperKit = false

        // Release Nemotron bridge if loaded
        #if canImport(FluidAudio)
        // A meeting's Nemotron survives backend switches — it is decoding the meeting.
        if let nemotron = nemotronBridgeInstance, !meetingOwnsNemotron {
            Task { await nemotron.prepareForShutdown() }
            nemotronBridgeInstance = nil
            isLoadingNemotron = false
        }
        if let hebrew = nemotronHebrewBridgeInstance {
            Task { await hebrew.prepareForShutdown() }
            nemotronHebrewBridgeInstance = nil
            isLoadingNemotronHebrew = false
        }
        // A meeting-owned Qwen3 bridge survives a backend switch for the same reason the
        // Nemotron one does: an active recording is decoding through it right now.
        if !meetingOwnsQwen3 {
            qwen3asrLoadTask?.cancel()
            qwen3asrLoadTask = nil
            if let qwen3 = qwen3asrBridgeInstance {
                qwen3.prepareForShutdown()
                qwen3asrBridgeInstance = nil
                whisperBridge = nil  // same object — prevent double-shutdown via the generic path
                isLoadingQwen3ASR = false
            }
        }
        #endif

        // DON'T release LivePreviewEngine here — it's backend-agnostic and
        // reloading CoreML models on every backend switch leaks compiled model cache.
        // EOU is only released in releaseWhisperResources() (app shutdown).

        // Release SileroVAD (~2MB)
        if sileroVAD != nil {
            sileroVAD = nil
            isVADLoaded = false
            Logger.debug("Released SileroVAD during bridge release", subsystem: .model)
        }

        guard let bridge = whisperBridge else { return }

        let backendName = loadedBackendType?.displayName ?? selectedBackendType.displayName
        bridge.prepareForShutdown()

        // Release SpeechAnalyzer reserved locales
        if #available(macOS 26.0, *), let saBridge = bridge as? SpeechAnalyzerBridge {
            Task.detached { [weak saBridge] in
                await saBridge?.clearCache()
            }
        }

        whisperBridge = nil
        loadedModel = nil
        loadedParakeetModel = nil
        isModelLoaded = false
        loadedBackendType = nil

        // Deferred measurement — ARC needs time to deallocate the bridge and free MLModel/Metal resources
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 200_000_000) // 200ms for ARC
            let memAfter = BenchmarkUtilities.currentMemoryMB()
            Logger.info("Released \(backendName) bridge: \(String(format: "%.0f", memBefore))MB → \(String(format: "%.0f", memAfter))MB (freed \(String(format: "%.0f", memBefore - memAfter))MB)", subsystem: .model)
        }
    }

    /// Download a Whisper model. Several can download at once; a second tap on the same one is a
    /// no-op. Recording stays available throughout.
    func downloadModel(_ model: WhisperModel) async {
        let asset = ModelAsset.whisper(model)
        guard modelDownloads[asset] == nil else { return }

        guard !isModelDownloaded(model) else {
            Logger.debug("Model \(model.displayName) already downloaded", subsystem: .model)
            selectModel(model)
            return
        }

        beginModelDownload(asset)
        do {
            try await ModelDownloader.shared.downloadModel(model) { [weak self] event in
                self?.handleTransferEvent(event, for: asset)
            }
            // Cancelled while the last bytes landed.
            guard modelDownloads[asset] != nil else { return }
            Logger.info("Downloaded \(model.displayName)", subsystem: .model)
            finishModelDownload(asset, error: nil)

            // Don't hot-swap a working model — the row offers Activate. Activate at once when
            // nothing is loaded yet (first run) or this is the model already selected.
            guard selectedBackendType == .whisperCpp else {
                Logger.info("Backend switched during download, skipping activation of \(model.displayName)", subsystem: .model)
                return
            }
            if isModelLoaded && loadedModel != nil && selectedModel != model {
                readyToActivateModel = model
            } else if state == .idle {
                selectModel(model)
            } else {
                readyToActivateModel = model
            }
        } catch {
            finishModelDownload(asset, error: error)
        }
    }

    /// Cancel the selected Whisper model's download (or any Whisper download). Kept for callers
    /// that do not know which model; rows call `cancelDownload(_:)`.
    func cancelModelDownload() {
        guard let model = downloadingModel else { return }
        cancelDownload(.whisper(model))
    }

    // MARK: - Download bookkeeping

    /// The asset the selected engine needs, or nil for engines with nothing to download.
    var selectedEngineAsset: ModelAsset? {
        switch selectedBackendType {
        case .whisperCpp: return .whisper(selectedModel)
        case .parakeet: return .parakeet(selectedParakeetModel)
        case .nemotron: return .nemotron
        case .nemotronHebrew: return .nemotronHebrew
        case .qwen3asr: return .qwen3
        case .whisperKit: return .whisperKit
        case .speechAnalyzer: return nil
        }
    }

    /// Starts (or retries) the download for `asset`. Only called from something the user pressed
    /// (a download button that names the size, the onboarding button, a retry), so it records
    /// consent: later automatic starts of the same model are then allowed. Automatic callers must
    /// go through `startSelectedEngine()`, which checks consent first (Guideline 4.2.3(ii)).
    func startDownload(_ asset: ModelAsset) {
        ModelDownloadConsent.grant(asset)
        switch asset {
        case .whisper(let model): Task { await downloadModel(model) }
        case .parakeet(let variant): downloadParakeetModel(variant)
        case .nemotron: downloadNemotronModel()
        case .nemotronHebrew: downloadNemotronHebrewModel()
        case .qwen3: downloadQwen3ASRModel()
        case .whisperKit: downloadWhisperKitModel()
        }
    }

    /// Stops a download. The row returns to "Download" at once; partial files are left for the
    /// downloader's own resume where it has one.
    func cancelDownload(_ asset: ModelAsset) {
        guard modelDownloads[asset] != nil else { return }
        Logger.info("Download of \(asset.displayName) cancelled by user", subsystem: .model)
        if case .whisper(let model) = asset { ModelDownloader.shared.cancelDownload(model) }
        modelDownloadTasks[asset]?.cancel()
        modelDownloadTasks[asset] = nil
        modelDownloads[asset] = nil
    }

    func dismissDownloadFailure(_ asset: ModelAsset) {
        modelDownloadFailures[asset] = nil
    }

    /// Internal (not private) so tests can drive the record without a network.
    func beginModelDownload(_ asset: ModelAsset) {
        modelDownloadFailures[asset] = nil
        modelDownloads[asset] = ModelDownloadProgress()
        Logger.info("Download of \(asset.displayName) started", subsystem: .model)
    }

    func handleTransferEvent(_ event: ModelTransferEvent, for asset: ModelAsset) {
        guard var progress = modelDownloads[asset] else { return }
        switch event {
        case .progress(let written, let expected):
            let fraction = expected > 0 ? Double(written) / Double(expected) : 0
            progress.update(fraction: fraction, bytesWritten: written, bytesExpected: expected,
                            approximateTotal: asset.approximateBytes)
        case .waitingForNetwork:
            progress.phase = .waitingForNetwork
        case .retrying(let attempt, let max):
            progress.restart(phase: .retrying(attempt: attempt, of: max))
        }
        modelDownloads[asset] = progress
    }

    /// Fraction-only progress, for downloaders that report no bytes (Hugging Face snapshots).
    private func reportModelDownload(_ asset: ModelAsset, fraction: Double) {
        guard var progress = modelDownloads[asset] else { return }
        progress.update(fraction: fraction, bytesWritten: nil, bytesExpected: nil,
                        approximateTotal: asset.approximateBytes)
        modelDownloads[asset] = progress
    }

    func finishModelDownload(_ asset: ModelAsset, error: Error?) {
        let wasCancelled = modelDownloads[asset] == nil
        modelDownloads[asset] = nil
        modelDownloadTasks[asset] = nil
        guard let error else { return }
        if wasCancelled || ModelDownloadFailure.isCancellation(error) {
            Logger.info("Download of \(asset.displayName) ended by cancel", subsystem: .model)
            return
        }
        Logger.error("Failed to download \(asset.displayName): \(error)", subsystem: .model)
        modelDownloadFailures[asset] = ModelDownloadFailure.message(for: error)
    }

    /// Runs an engine download through the per-model record. `work` reports a fraction; the
    /// record, cancel, failure text and the never-blocking-recording rule are handled here once,
    /// instead of six times with six status strings.
    private func runModelDownload(
        _ asset: ModelAsset,
        work: @escaping @Sendable (_ report: @escaping @Sendable (Double) -> Void) async throws -> Void,
        onSuccess: @escaping @MainActor () -> Void
    ) {
        guard modelDownloads[asset] == nil else { return }
        beginModelDownload(asset)
        modelDownloadTasks[asset] = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try await work { [weak self] fraction in
                    Task { @MainActor [weak self] in self?.reportModelDownload(asset, fraction: fraction) }
                }
                try Task.checkCancellation()
                await MainActor.run { [weak self] in
                    guard let self, self.modelDownloads[asset] != nil else { return }
                    Logger.info("\(asset.displayName) downloaded", subsystem: .model)
                    self.finishModelDownload(asset, error: nil)
                    onSuccess()
                }
            } catch {
                await MainActor.run { [weak self] in self?.finishModelDownload(asset, error: error) }
            }
        }
    }

    /// Activate a model that finished downloading. No-op while recording is in progress.
    func activateReadyModel() {
        guard state == .idle, let model = readyToActivateModel else { return }
        Logger.info("Activating ready model: \(model.displayName)", subsystem: .model)
        readyToActivateModel = nil
        selectModel(model)
    }

    // MARK: - Model Loading

    /// Pre-load the Whisper model into memory for instant recording start
    /// Call this once after model download completes
    /// Whether the selected engine's files are on disk.
    ///
    /// `ModelDownloader` only knows the whisper.cpp file. Nemotron and Qwen3 are fetched by
    /// their own downloaders, so first-run code and the meeting prep sheet have to ask this
    /// instead of `ModelDownloader.shared.isModelDownloaded(selectedModel)` or they would report
    /// (and download) the wrong thing.
    var isSelectedEngineDownloaded: Bool {
        guard let asset = selectedEngineAsset else { return true }  // Apple Speech: OS-managed
        return isOnDisk(asset)
    }

    /// True while the selected engine's files are downloading.
    var isSelectedEngineDownloading: Bool {
        selectedEngineAsset.map { modelDownloads[$0] != nil } ?? false
    }

    /// Why the selected engine's last download failed, if it did.
    var selectedEngineDownloadFailure: String? {
        selectedEngineAsset.flatMap { modelDownloadFailures[$0] }
    }

    /// Whether a model's files are on disk. Touches the filesystem — call from actions and
    /// `onAppear`, not from hot paths.
    func isOnDisk(_ asset: ModelAsset) -> Bool {
        switch asset {
        case .whisper(let model): return ModelDownloader.shared.isModelDownloaded(model)
        case .parakeet(let variant): return isParakeetModelCached(variant)
        case .nemotron: return isNemotronModelCached()
        case .nemotronHebrew: return isNemotronHebrewModelCached()
        case .qwen3: return isQwen3ASRModelCached()
        case .whisperKit: return isWhisperKitModelCached()
        }
    }

    /// First-run and launch: load the selected engine, or download it first when it is missing.
    /// Never downloads inside the test host.
    func startSelectedEngine() {
        defer { startBuiltinEngine() }
        if isSelectedEngineDownloaded {
            preloadModel()
        } else if !AppEnvironment.isRunningTests, let asset = selectedEngineAsset {
            // Never download behind the user's back (Guideline 4.2.3(ii)): this runs at launch and
            // from onboarding's appearance. Without a recorded "Download" press the model waits;
            // the onboarding page, the menu bar's Models list and the shortcut prompt ask.
            guard ModelDownloadConsent.hasConsent(for: asset) else {
                Logger.info("\(asset.displayName) is not downloaded and the user has not agreed to the download yet — waiting", subsystem: .model)
                return
            }
            // Each engine's own downloader — an earlier version fetched the Whisper file for
            // Parakeet, WhisperKit and Nemotron Hebrew users, who then never got a model.
            startDownload(asset)
        }
    }

    func preloadModel() {
        // Skip heavy model loading during unit tests
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            Logger.info("Skipping Whisper preload in test environment", subsystem: .model)
            return
        }

        switch selectedBackendType {
        case .whisperCpp:
            preloadWhisperCppModel()
        case .parakeet:
            preloadParakeetModel()
        case .nemotron:
            preloadNemotronModel()
        case .nemotronHebrew:
            preloadNemotronHebrewModel()
        case .qwen3asr:
            preloadQwen3ASRModel()
        case .speechAnalyzer:
            preloadSpeechAnalyzer()
        case .whisperKit:
            preloadWhisperKitModel()
        }
    }

    private func preloadWhisperCppModel() {
        let model = selectedModel
        let path = modelPath

        guard FileManager.default.fileExists(atPath: path.path) else {
            Logger.warning("Model file not found, cannot preload: \(path.path)", subsystem: .model)
            return
        }

        // Memory safety check — warn if available memory is low for this model
        let availableGB = SystemMemory.availableGB()
        let requiredGB = model.requiredMemoryGB
        if availableGB < requiredGB {
            Logger.warning("Low memory for \(model.displayName): available \(String(format: "%.1f", availableGB)) GB, required \(String(format: "%.1f", requiredGB)) GB", subsystem: .model)
            errorMessage = "Low memory for \(model.displayName). Required: \(String(format: "%.1f", requiredGB)) GB, Available: \(String(format: "%.1f", availableGB)) GB. Consider a smaller model."
        }

        guard whisperBridge == nil || loadedModel != model else {
            Logger.info("Model \(model.displayName) already loaded", subsystem: .model)
            isModelLoaded = true
            loadedBackendType = .whisperCpp
            isLoadingWhisper = false
            preloadVAD()
            return
        }

        // Cancel any in-flight Whisper load
        whisperLoadTask?.cancel()

        let modelDisplayName = model.displayName
        Logger.info("Pre-loading \(modelDisplayName)...", subsystem: .model)
        isLoadingWhisper = true
        let startTime = Date()

        // No Core ML encoder download. whisper.cpp's ANE encoder costs a 19s main-thread block at
        // load and is up to 3.1× slower per streaming pass than Metal with a sized `audio_ctx` —
        // see `WhisperBridge.purgeCoreMLEncoder(besideModelAt:)`, which also deletes any encoder a
        // previous build already installed. This sweeps the download leftovers that never reach a
        // load path (the `.mlmodelc.zip`, `__MACOSX`), reclaiming a few hundred MB.
        // `ModelDownloader` is main-actor isolated, so each call hops back to main; they are a
        // handful of `removeItem`s, cheap enough not to warrant a nonisolated file path.
        Task.detached(priority: .background) {
            await ModelDownloader.shared.purgeCoreMLEncoderArtifacts(for: model)
            await ModelDownloader.shared.purgeCoreMLEncoderArtifacts(for: .tiny)
            // Tiny is no longer used for detection; reclaim the 77 MB if user is not on it.
            if model != .tiny, await ModelDownloader.shared.isModelDownloaded(.tiny) {
                try? await ModelDownloader.shared.deleteModel(.tiny)
                Logger.info("Purged ggml-tiny.bin (no longer used for detection)", subsystem: .model)
            }
        }

        whisperLoadTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let bridge = try WhisperBridge(modelPath: path)

                guard !Task.isCancelled else { return }

                // Warm up Metal GPU shaders
                let warmupSamples = [Float](repeating: 0, count: 16000)
                _ = bridge.transcribe(samples: warmupSamples)

                guard !Task.isCancelled else { return }

                let loadTime = Date().timeIntervalSince(startTime)
                Logger.info("\(modelDisplayName) pre-loaded in \(String(format: "%.2f", loadTime))s (includes GPU warm-up)", subsystem: .model)

                await MainActor.run { [weak self] in
                    guard let self = self else { return }
                    guard !Task.isCancelled else { return }
                    guard self.selectedModel == model else { return }

                    // Safety: release any existing bridge that might still be loaded
                    if let old = self.whisperBridge {
                        old.prepareForShutdown()
                        self.whisperBridge = nil
                        Logger.warning("Safety release of existing bridge during Whisper preload", subsystem: .model)
                    }

                    self.whisperBridge = bridge
                    HealthManager.shared.register(bridge)
                    self.loadedModel = model
                    self.loadedParakeetModel = nil
                    self.isModelLoaded = true
                    self.loadedBackendType = .whisperCpp
                    self.isLoadingWhisper = false
                    self.preloadVAD()
                    self.preloadLanguageRouting()
                    self.preloadLLM()
                    self.startBuiltinEngine()

                    Logger.info("Whisper model loaded. Process memory: \(String(format: "%.0f", BenchmarkUtilities.currentMemoryMB()))MB", subsystem: .model)
                }
            } catch WhisperError.modelCorrupted {
                guard !Task.isCancelled else { return }
                Logger.error("Model corrupted, deleting and re-queuing download: \(modelDisplayName)", subsystem: .model)
                // Delete corrupted file and clear cached hash so next load stores a fresh one
                try? FileManager.default.removeItem(at: path)
                let hashKey = "modelSHA256_\(path.lastPathComponent)"
                UserDefaults.standard.removeObject(forKey: hashKey)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.isLoadingWhisper = false
                    self.errorMessage = "\(modelDisplayName) was corrupted and has been removed. Please re-download it."
                }
            } catch {
                guard !Task.isCancelled else { return }
                Logger.error("Failed to pre-load \(modelDisplayName): \(error)", subsystem: .model)
                await MainActor.run { [weak self] in
                    self?.isLoadingWhisper = false
                    self?.errorMessage = "Failed to load \(modelDisplayName): \(error.localizedDescription)"
                }
            }
        }
    }

    /// Check if Parakeet model is already downloaded
    func isParakeetModelCached(_ variant: ParakeetModelVariant? = nil) -> Bool {
        FluidAudioBridge.isModelCached(variant: variant ?? selectedParakeetModel)
    }

    /// Download Parakeet model (separate from loading)
    func downloadParakeetModel(_ variant: ParakeetModelVariant? = nil) {
        let variant = variant ?? selectedParakeetModel
        runModelDownload(.parakeet(variant), work: { report in
            try await FluidAudioBridge.downloadModel(variant: variant, progress: report)
        }, onSuccess: { [weak self] in
            guard let self else { return }
            // The row click that started this download was the user picking this
            // variant — settle the selection first so the backend activation below
            // loads the model they asked for rather than the previously selected one.
            if self.selectedParakeetModel != variant {
                if self.selectedBackendType == .parakeet {
                    self.selectParakeetModel(variant)
                    return
                }
                // Record the pick without loading — `selectParakeetModel` would preload
                // through the *current* backend, so the switch below would immediately
                // tear that down again.
                self.selectedParakeetModel = variant
                UserDefaults.standard.set(variant.rawValue, forKey: "selectedParakeetModel")
            }
            self.activateBackendAfterDownload(.parakeet)
        })
    }

    // The old LivePreviewEngine class + Parakeet EOU removed — live preview comes from StreamingTranscriber.onTranscription

    private func preloadParakeetModel() {
        let variant = selectedParakeetModel

        guard whisperBridge == nil || loadedParakeetModel != variant else {
            Logger.info("Parakeet \(variant.displayName) already loaded", subsystem: .model)
            isModelLoaded = true
            loadedBackendType = .parakeet
            isLoadingParakeet = false
            preloadVAD()
            return
        }

        // Check if model is cached — if not, download first
        guard isParakeetModelCached(variant) else {
            Logger.info("Parakeet \(variant.displayName) not cached, starting download...", subsystem: .model)
            downloadParakeetModel(variant)
            return
        }

        // Cancel any previous load task
        parakeetLoadTask?.cancel()

        Logger.info("Pre-loading Parakeet \(variant.displayName)...", subsystem: .model)
        isLoadingParakeet = true
        parakeetDownloadStatus = "Loading \(variant.displayName)..."
        let startTime = Date()

        parakeetLoadTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let bridge = try await FluidAudioBridge.loadFromCache(variant: variant)

                guard !Task.isCancelled else { return }

                // Warm up both ANE/CoreML managers (streaming + final pass)
                let warmupSamples = [Float](repeating: 0, count: 16000)

                // Warm up streaming manager
                bridge.setMode(.streaming)
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    bridge.transcribeAsync(
                        samples: warmupSamples,
                        initialPrompt: nil,
                        language: .auto,
                        singleSegment: false,
                        maxTokens: 0
                    ) { _ in
                        continuation.resume()
                    }
                }

                guard !Task.isCancelled else { return }

                // Warm up final-pass manager
                bridge.setMode(.finalPass)
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    bridge.transcribeAsync(
                        samples: warmupSamples,
                        initialPrompt: nil,
                        language: .auto,
                        singleSegment: false,
                        maxTokens: 0
                    ) { _ in
                        continuation.resume()
                    }
                }
                bridge.setMode(.streaming)

                guard !Task.isCancelled else { return }

                let loadTime = Date().timeIntervalSince(startTime)
                Logger.info("Parakeet \(variant.displayName) pre-loaded in \(String(format: "%.2f", loadTime))s (dual manager, ANE warm-up)", subsystem: .model)

                await MainActor.run { [weak self] in
                    guard let self = self else { return }
                    // Verify this is still the selected model (user may have switched)
                    guard self.selectedParakeetModel == variant else { return }

                    // Safety: release any existing bridge that might still be loaded
                    if let old = self.whisperBridge {
                        old.prepareForShutdown()
                        self.whisperBridge = nil
                        Logger.warning("Safety release of existing bridge during Parakeet preload", subsystem: .model)
                    }

                    self.whisperBridge = bridge
                    self.loadedModel = nil
                    self.loadedParakeetModel = variant
                    self.isModelLoaded = true
                    self.loadedBackendType = .parakeet
                    self.isLoadingParakeet = false
                    self.parakeetDownloadStatus = ""
                    self.preloadVAD()
                    self.preloadLLM()

                    Logger.info("Parakeet model loaded. Process memory: \(String(format: "%.0f", BenchmarkUtilities.currentMemoryMB()))MB", subsystem: .model)

                    // Configure CTC vocabulary boosting on the final-pass manager
                    self.configureVocabularyBoostingOnBridge(bridge, variant: variant)
                }
            } catch {
                guard !Task.isCancelled else { return }
                Logger.error("Failed to pre-load Parakeet \(variant.displayName): \(error)", subsystem: .model)
                await MainActor.run { [weak self] in
                    guard let self = self else { return }
                    self.isLoadingParakeet = false
                    self.parakeetDownloadStatus = ""
                    self.errorMessage = "Failed to load Parakeet: \(error.localizedDescription)"
                }
            }
        }
    }

    // MARK: - Built-in engine (Apple dictation)

    /// Languages the built-in engine streams in, primary first: the routing shortlist, else the
    /// selected language, else (auto with no shortlist) the Mac's preferred languages.
    var builtinEngineLanguages: [TranscriptionLanguage] {
        Self.builtinLanguages(config: routingConfig, selected: selectedLanguage, extras: extraLivePreviewLanguages)
    }

    /// `extras` are languages the user turned on from the live-language offer: spoken, but not in
    /// their language settings.
    static func builtinLanguages(config: LanguageRoutingConfig, selected: TranscriptionLanguage,
                                 extras: [TranscriptionLanguage]) -> [TranscriptionLanguage] {
        var languages: [TranscriptionLanguage] = config.isRoutingEnabled
            ? [config.primaryLanguage].compactMap { $0 } + config.allowedLanguages
            : [config.singleLanguageStartLanguage ?? selected]
        if languages.allSatisfy({ $0 == .auto }) {
            languages = Locale.preferredLanguages.compactMap { TranscriptionLanguage.from(languageTag: $0) }
        }
        var seen = Set<TranscriptionLanguage>()
        return (languages + extras).filter { $0 != .auto && seen.insert($0).inserted }
    }

    // MARK: - Live-language offer

    /// Languages added from the live-language offer. Persisted; they join live preview's list.
    @Published private(set) var extraLivePreviewLanguages: [TranscriptionLanguage] =
        (UserDefaults.standard.stringArray(forKey: "extraLivePreviewLanguages") ?? [])
            .compactMap(TranscriptionLanguage.init(rawValue:)) {
        didSet { UserDefaults.standard.set(extraLivePreviewLanguages.map(\.rawValue), forKey: "extraLivePreviewLanguages") }
    }

    /// The language the offer card is showing, nil when hidden.
    @Published private(set) var liveLanguageOffer: TranscriptionLanguage? {
        didSet { NotificationCenter.default.post(name: NSNotification.Name("AppStateChanged"), object: nil) }
    }
    private var liveLanguageOfferPolicy = LiveLanguageOfferPolicy()
    private var liveLanguageOfferHideTask: Task<Void, Never>?

    private var silencedLiveLanguages: Set<TranscriptionLanguage> {
        let counts = UserDefaults.standard.dictionary(forKey: "liveLanguageOfferDismissals") as? [String: Int] ?? [:]
        return Set(counts.filter { $0.value >= LiveLanguageOfferPolicy.dismissalsBeforeSilence }.keys
            .compactMap(TranscriptionLanguage.init(rawValue:)))
    }

    /// Called once per finished dictation with its text and the language the engine reported.
    func considerLiveLanguageOffer(text: String, detected: TranscriptionLanguage?) {
        guard systemLivePreviewInstance != nil, liveLanguageOffer == nil, !isMeetingMode else { return }
        guard let language = liveLanguageOfferPolicy.observe(
            text: text, detected: detected, configured: builtinEngineLanguages, silenced: silencedLiveLanguages) else { return }
        Task { [weak self] in
            // Only languages Apple dictation can stream in.
            guard await SystemLivePreviewBridge.locale(for: language) != nil else { return }
            // The dictation is still finishing when this runs; appear once the HUD is idle.
            for _ in 0..<25 {
                guard let self, self.state != .idle else { break }
                try? await Task.sleep(for: .milliseconds(200))
            }
            guard let self, self.state == .idle, self.liveLanguageOffer == nil else { return }
            Logger.info("Live-language offer: \(language.rawValue)", subsystem: .ui)
            self.liveLanguageOffer = language
            self.scheduleLiveLanguageOfferHide(after: 14)
        }
    }

    /// Adds the language to live preview and installs it; the card stays up to show the download.
    func acceptLiveLanguageOffer(_ language: TranscriptionLanguage) {
        liveLanguageOfferHideTask?.cancel()
        if !extraLivePreviewLanguages.contains(language) { extraLivePreviewLanguages.append(language) }
        startBuiltinEngine()
        Logger.info("Live-language offer accepted: \(language.rawValue)", subsystem: .ui)
        liveLanguageOfferHideTask = Task { [weak self] in
            // Hide once installed (or after 3 minutes, whatever happened — the Settings row has it).
            for _ in 0..<900 {
                try? await Task.sleep(for: .milliseconds(200))
                guard let self, !Task.isCancelled else { return }
                if self.systemLanguageStatuses[language] == .ready {
                    try? await Task.sleep(for: .seconds(2.5))
                    break
                }
            }
            guard let self, !Task.isCancelled, self.liveLanguageOffer == language else { return }
            self.liveLanguageOffer = nil
        }
    }

    /// "Not now". The second dismissal of the same language stops the offer for it.
    func dismissLiveLanguageOffer(_ language: TranscriptionLanguage) {
        liveLanguageOfferHideTask?.cancel()
        var counts = UserDefaults.standard.dictionary(forKey: "liveLanguageOfferDismissals") as? [String: Int] ?? [:]
        counts[language.rawValue, default: 0] += 1
        UserDefaults.standard.set(counts, forKey: "liveLanguageOfferDismissals")
        liveLanguageOffer = nil
    }

    private func scheduleLiveLanguageOfferHide(after seconds: Double) {
        liveLanguageOfferHideTask?.cancel()
        liveLanguageOfferHideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, !Task.isCancelled else { return }
            self.liveLanguageOffer = nil
        }
    }

    /// Whether the built-in engine should supply live text for `backend`.
    ///
    /// whisper.cpp and Qwen3 only: they decode committed chunks, so the transcriber can hand the
    /// display to the built-in engine and keep their output for the final text. Other engines
    /// keep their own live text until that routing is verified for them.
    ///
    /// Requires an installed language. Handing over the display also switches off the main
    /// engine's own preview, so a language Apple has no assets for must keep that preview rather
    /// than show a blank HUD.
    /// `false` (no eager word stream) for a whisper.cpp dictation whose live text another engine
    /// draws; nil keeps the transcriber's default.
    ///
    /// The eager stream's only output that reaches the user, while Apple dictation draws the live
    /// text, is the final transcript — and as a final transcript it is poor: against one whole
    /// decode by the same model it dropped 9-14 % of the words and matched on 0 of 79 recordings
    /// (FLEURS en WER 24.9 vs 3.2). The pause-cut path decodes each pause-to-pause chunk whole
    /// and, with the stop-path fixes, returns the whole-decode text (`DictationProgressiveTests`).
    /// Meetings keep their own path: the live engine writes them and a refine pass re-decodes.
    func pauseCutDictation(previewOnly: Bool) -> Bool? {
        guard previewOnly, selectedBackendType == .whisperCpp, !isMeetingMode else { return nil }
        return false
    }

    func builtinEngineDrivesLiveText(for backend: BackendType) -> Bool {
        guard backend == .whisperCpp || backend == .qwen3asr else { return false }
        return builtinEngineCanStreamSession
    }

    /// Whether Apple dictation can stream the session about to start — decided per session, not
    /// "any of the user's languages is installed". A single-language session needs that language;
    /// a routed one opens Apple in auto and needs at least one (its probe picks among installed
    /// ones). The transcriber still falls back to its own preview if Apple then fails to start.
    var builtinEngineCanStreamSession: Bool {
        guard systemLivePreviewInstance != nil else { return false }
        if !routingConfig.isRoutingEnabled {
            let language = routingConfig.singleLanguageStartLanguage ?? selectedLanguage
            if language != .auto { return systemLanguageStatuses[language] == .ready }
        }
        return builtinEngineLanguages.contains { systemLanguageStatuses[$0] == .ready }
    }

    // MARK: - Live-preview notice

    /// Known to need Apple assets: not installed, or installing. Nil (not yet checked) and
    /// `.unsupported` are not "missing".
    static func isMissing(_ status: SystemLanguageStatus?) -> Bool {
        switch status {
        case .notInstalled, .downloading: return true
        default: return false
        }
    }

    /// Shown in the HUD and the meeting live window while live text for a language the user is
    /// speaking is unavailable — so a missing language is never a silent, unexplained gap.
    @Published private(set) var livePreviewNoticeLanguage: TranscriptionLanguage? {
        didSet { NotificationCenter.default.post(name: NSNotification.Name("AppStateChanged"), object: nil) }
    }
    private var livePreviewNoticeTask: Task<Void, Never>?

    /// The transcriber found Apple dictation could not stream `language`. Install it (adding it to
    /// live preview's languages if the user never configured it) and tell the user.
    func handleLivePreviewUnavailable(_ language: TranscriptionLanguage?) {
        guard let language else { return }
        Task { [weak self] in
            guard await SystemLivePreviewBridge.locale(for: language) != nil, let self else {
                Logger.info("Live preview: \(language.rawValue) has no Apple dictation — engine preview only", subsystem: .model)
                return
            }
            if !self.builtinEngineLanguages.contains(language), !self.extraLivePreviewLanguages.contains(language) {
                self.extraLivePreviewLanguages.append(language)
                self.startBuiltinEngine()
            }
            if self.systemLanguageStatuses[language] != .ready { self.installSystemLanguage(language) }
            self.livePreviewNoticeLanguage = language
            self.livePreviewNoticeTask?.cancel()
            self.livePreviewNoticeTask = Task { [weak self] in
                // Up while it installs, then a moment of "ready", bounded at 3 minutes.
                for _ in 0..<900 {
                    try? await Task.sleep(for: .milliseconds(200))
                    guard let self, !Task.isCancelled else { return }
                    if self.systemLanguageStatuses[language] == .ready {
                        try? await Task.sleep(for: .seconds(3))
                        break
                    }
                }
                guard let self, !Task.isCancelled else { return }
                self.livePreviewNoticeLanguage = nil
            }
        }
    }

    /// Start the built-in engine: Apple's on-device dictation.
    ///
    /// It is not something the user picks. It drives live text (dictation HUD and meeting live
    /// transcript) for the user's engine. There is no model of ours to download or load — the
    /// OS owns it — so this only creates the bridge, tells it the user's languages, and installs
    /// Apple's assets for any of them that are missing. Safe to call repeatedly; call it again
    /// whenever the language selection changes.
    func startBuiltinEngine() {
        guard !AppEnvironment.isRunningTests else { return }
        let languages = builtinEngineLanguages
        if let bridge = systemLivePreviewInstance {
            Task {
                await bridge.setPreferredLanguages(languages)
                await bridge.prepare()
            }
        } else {
            let bridge = SystemLivePreviewBridge(preferredLanguages: languages)
            systemLivePreviewInstance = bridge
            // Language ID on the user's main engine (Qwen3 or Whisper V3), resolved per session.
            let probe = LanguageProbe { AppState.shared.languageProbeSource }
            Task {
                await bridge.setLanguageProbe(probe)
                await bridge.prepare()
            }
            Logger.info("Built-in engine: Apple dictation (\(languages.map(\.rawValue).joined(separator: ", ")))", subsystem: .model)
        }
        refreshSystemLanguages(installMissing: true)
    }

    /// The main engine the language probe runs on: the selected engine when it is loaded, else
    /// whichever multilingual one is resident. Nil right after launch, before any engine loads —
    /// sessions then start in the last language and follow the engine's own pin.
    var languageProbeSource: LanguageProbe.Source? {
        // Apple's own dictation models first: more accurate than V3 on the same 3 s windows
        // (33/33 against 28/33) and no GPU — see `AppleLanguageID`. Needs at least two of the
        // user's languages installed to have anything to compare.
        if #available(macOS 26.0, *),
           builtinEngineLanguages.filter({ systemLanguageStatuses[$0] == .ready }).count >= 2 {
            return .apple
        }
        let qwen3 = qwen3asrBridgeInstance.flatMap { $0.isContextHealthy() ? $0 : nil }
        var whisper: WhisperBridge?
        if let profile = modelPool?.fallbackProfile, profile.model.isMultilingual {
            whisper = modelPool?.warmBackend(for: profile) as? WhisperBridge
        }
        if whisper == nil, selectedModel.isMultilingual, let bridge = whisperBridge as? WhisperBridge,
           bridge.isContextHealthy() {
            whisper = bridge
        }
        if selectedBackendType == .qwen3asr, let qwen3 { return .qwen3(qwen3) }
        if let whisper { return .whisper(whisper) }
        return qwen3.map { .qwen3($0) }
    }

    /// Re-read Apple's install state for the user's languages and, optionally, install the
    /// missing ones in the background.
    func refreshSystemLanguages(installMissing: Bool = false) {
        let languages = builtinEngineLanguages
        Task { [weak self] in
            var statuses: [TranscriptionLanguage: SystemLanguageStatus] = [:]
            for language in languages {
                statuses[language] = await SystemLivePreviewBridge.status(for: language)
            }
            guard let self else { return }
            // An install in flight owns its row: it is reporting live progress.
            for (language, status) in statuses where self.systemLanguageInstallTasks[language] == nil {
                self.systemLanguageStatuses[language] = status
            }
            for (language, status) in statuses {
                switch status {
                case .notInstalled where installMissing:
                    self.installSystemLanguage(language)
                case .downloading:
                    // Apple's install outlasted the 1.5 s status check, so it is running inside
                    // `DictationAssets` with nothing here following it. Track it to the end
                    // (`install` joins the running download, never starts a second): without this
                    // the menu sat at 0% for good while the logs said "installed en-US in 7.9s"
                    // (2026-11-08).
                    self.installSystemLanguage(language)
                default:
                    break
                }
            }
        }
    }

    /// Download Apple's dictation assets for `language`. The OS fetches and owns them.
    func installSystemLanguage(_ language: TranscriptionLanguage) {
        guard systemLanguageInstallTasks[language] == nil else { return }
        systemLanguageStatuses[language] = .downloading(0)
        systemLanguageInstallTasks[language] = Task { [weak self] in
            do {
                try await SystemLivePreviewBridge.install(language) { [weak self] fraction in
                    Task { @MainActor [weak self] in
                        guard let self, self.systemLanguageInstallTasks[language] != nil else { return }
                        self.systemLanguageStatuses[language] = .downloading(fraction)
                    }
                }
                guard let self else { return }
                // Cleared first so a progress update still in flight cannot overwrite the result.
                self.systemLanguageInstallTasks[language] = nil
                self.systemLanguageStatuses[language] = .ready
            } catch {
                Logger.error("Built-in engine: installing \(language.rawValue) failed: \(error.localizedDescription)", subsystem: .model)
                guard let self else { return }
                self.systemLanguageInstallTasks[language] = nil
                self.systemLanguageStatuses[language] = await SystemLivePreviewBridge.status(for: language)
                self.errorMessage = "Couldn't install \(language.displayName) for live preview: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Nemotron

    #if canImport(FluidAudio)
    func isNemotronModelCached() -> Bool { NemotronBridge.isModelCached() }

    func downloadNemotronModel() {
        runModelDownload(.nemotron, work: { report in
            try await NemotronBridge.download { progress in report(progress.fractionCompleted) }
        }, onSuccess: { [weak self] in
            guard let self else { return }
            // Never switch the user's engine: the download is of the built-in engine, which
            // loads alongside whichever one they chose. It *is* their engine only when selected.
            if self.selectedBackendType == .nemotron {
                self.activateBackendAfterDownload(.nemotron)
            } else {
                self.startBuiltinEngine()
            }
        })
    }

    func preloadNemotronModel() {
        guard isNemotronModelCached() else {
            Logger.info("Nemotron not cached — download first", subsystem: .model)
            return
        }

        if nemotronBridgeInstance != nil {
            // Already resident as the built-in engine: selecting it as the engine must not load a
            // second copy, only adopt the one that is there.
            if selectedBackendType == .nemotron {
                isModelLoaded = true
                loadedBackendType = .nemotron
                preloadLLM()
            }
            return
        }
        guard !isLoadingNemotron else { return }
        isLoadingNemotron = true
        nemotronDownloadStatus = "Loading Nemotron..."

        nemotronLoadTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let bridge = try await ModelWorkQueue.shared.run("nemotron-load") {
                    try await NemotronBridge.loadFromCache()
                }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    // Meetings load this bridge for themselves without touching the user's
                    // backend selection, so always keep the instance. Only the user-visible
                    // "this is the loaded backend" state is gated on their actual choice.
                    self.nemotronBridgeInstance = bridge
                    self.isLoadingNemotron = false
                    self.nemotronDownloadStatus = ""
                    guard self.selectedBackendType == .nemotron else {
                        Logger.info("Nemotron multilingual ready (meeting-owned)", subsystem: .model)
                        return
                    }
                    self.isModelLoaded = true
                    self.loadedBackendType = .nemotron
                    self.preloadLLM()
                    Logger.info("Nemotron multilingual ready", subsystem: .model)
                }
            } catch {
                Logger.error("Failed to load Nemotron: \(error)", subsystem: .model)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.isLoadingNemotron = false
                    self.nemotronDownloadStatus = ""
                    self.errorMessage = "Failed to load Nemotron: \(error.localizedDescription)"
                }
            }
        }
    }
    // MARK: - Nemotron Hebrew

    func isNemotronHebrewModelCached() -> Bool { NemotronHebrewBridge.isModelCached() }

    func downloadNemotronHebrewModel() {
        runModelDownload(.nemotronHebrew, work: { report in
            try await NemotronHebrewBridge.download { progress in report(progress.fractionCompleted) }
        }, onSuccess: { [weak self] in
            self?.activateBackendAfterDownload(.nemotronHebrew)
        })
    }

    func preloadNemotronHebrewModel() {
        guard isNemotronHebrewModelCached() else {
            Logger.info("Nemotron Hebrew not cached — download first", subsystem: .model)
            return
        }

        isLoadingNemotronHebrew = true
        nemotronHebrewDownloadStatus = "Loading Nemotron Hebrew..."

        nemotronHebrewLoadTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let bridge = try await ModelWorkQueue.shared.run("nemotron-hebrew-load") {
                    try await NemotronHebrewBridge.loadFromCache()
                }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    guard self.selectedBackendType == .nemotronHebrew else { return }
                    self.nemotronHebrewBridgeInstance = bridge
                    self.isModelLoaded = true
                    self.loadedBackendType = .nemotronHebrew
                    self.isLoadingNemotronHebrew = false
                    self.nemotronHebrewDownloadStatus = ""
                    self.preloadLLM()
                    Logger.info("Nemotron Hebrew ready", subsystem: .model)
                }
            } catch {
                Logger.error("Failed to load Nemotron Hebrew: \(error)", subsystem: .model)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.isLoadingNemotronHebrew = false
                    self.nemotronHebrewDownloadStatus = ""
                    self.errorMessage = "Failed to load Nemotron Hebrew: \(error.localizedDescription)"
                }
            }
        }
    }
    // MARK: - Qwen3-ASR

    func isQwen3ASRModelCached() -> Bool { Qwen3ASRBridge.isModelCached() }

    func downloadQwen3ASRModel() {
        // ~2.5 GB in the background; recording stays available and progress is per row.
        runModelDownload(.qwen3, work: { report in
            try await Qwen3ASRBridge.download(progress: report)
        }, onSuccess: { [weak self] in
            self?.activateBackendAfterDownload(.qwen3asr)
        })
    }

    func preloadQwen3ASRModel() {
        guard isQwen3ASRModelCached() else {
            Logger.info("Qwen3 ASR not cached — download first", subsystem: .model)
            return
        }

        isLoadingQwen3ASR = true
        qwen3asrDownloadStatus = "Loading Qwen3 ASR..."

        qwen3asrLoadTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                // Blocking: safetensors load + MLX kernel warm-up.
                // Interactive lane: jumps ahead of any queued meeting-refine jobs so the user
                // can dictate as soon as the meeting session ends.
                let bridge = try await ModelWorkQueue.shared.runInteractiveBlocking("qwen3asr-load") {
                    try Qwen3ASRBridge.loadFromCache()
                }
                await MainActor.run { [weak self] in
                    guard let self, self.selectedBackendType == .qwen3asr else { return }
                    // Safety: release any existing bridge
                    if let old = self.whisperBridge {
                        old.prepareForShutdown()
                        self.whisperBridge = nil
                    }
                    self.whisperBridge = bridge       // main backend — passes readiness checks
                    self.qwen3asrBridgeInstance = bridge  // typed ref for async shutdown
                    self.loadedModel = nil
                    self.isModelLoaded = true
                    self.loadedBackendType = .qwen3asr
                    self.isLoadingQwen3ASR = false
                    self.qwen3asrDownloadStatus = ""
                    self.preloadVAD()
                    self.preloadLLM()
                    Logger.info("Qwen3 ASR ready", subsystem: .model)
                }
            } catch {
                Logger.error("Failed to load Qwen3 ASR: \(error)", subsystem: .model)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.isLoadingQwen3ASR = false
                    self.qwen3asrDownloadStatus = ""
                    self.errorMessage = "Failed to load Qwen3 ASR: \(error.localizedDescription)"
                }
            }
        }
    }

    #else
    func isNemotronModelCached() -> Bool { false }
    func downloadNemotronModel() { }
    func preloadNemotronModel() { }
    func isNemotronHebrewModelCached() -> Bool { false }
    func downloadNemotronHebrewModel() { }
    func preloadNemotronHebrewModel() { }
    func isQwen3ASRModelCached() -> Bool { false }
    func downloadQwen3ASRModel() { }
    func preloadQwen3ASRModel() { }
    #endif

    // MARK: - WhisperKit

    func isWhisperKitModelCached() -> Bool {
        #if canImport(WhisperKit)
        return WhisperKitBridge.isModelCached()
        #else
        return false
        #endif
    }

    func downloadWhisperKitModel() {
        #if canImport(WhisperKit)
        runModelDownload(.whisperKit, work: { report in
            try await WhisperKitBridge.download(progressCallback: report)
        }, onSuccess: { [weak self] in
            guard let self else { return }
            if self.selectedBackendType == .whisperKit {
                self.activateBackendAfterDownload(.whisperKit)
            }
        })
        #endif
    }

    func preloadWhisperKitModel() {
        #if canImport(WhisperKit)
        guard isWhisperKitModelCached(), !isLoadingWhisperKit else { return }
        isLoadingWhisperKit = true
        whisperKitDownloadStatus = "Loading WhisperKit…"

        whisperKitLoadTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let bridge = try await WhisperKitBridge.loadFromCache()
                Logger.info("[AppState] WhisperKit model loaded, checking warmup state", subsystem: .model)
                // Warm-up pass: force CoreML decoder JIT before the first user recording.
                // IMPORTANT: silence triggers noSpeechThreshold (0.6) early-exit BEFORE the
                // decoder runs — so silence warmup never JITs the decoder. Use a 440Hz sine wave
                // (speech-like energy) to force the full encoder+decoder pipeline.
                // Uses async path (not transcribe()) to avoid blocking a thread pool thread
                // and triggering HealthManager's "main thread unresponsive" false positive.
                // Skipped on subsequent launches if CoreML is already compiled for this OS version.
                let warmupKey = "whisperKitWarmupVersion"
                let warmupTag = "\(WhisperKitBridge.modelVariant)_\(ProcessInfo.processInfo.operatingSystemVersionString)"
                let alreadyWarmed = UserDefaults.standard.string(forKey: warmupKey) == warmupTag
                if !alreadyWarmed {
                    let sampleRate: Float = 16000
                    let warmupSamples: [Float] = (0..<32000).map { i in
                        0.3 * sin(2 * Float.pi * 440 * Float(i) / sampleRate)
                    }
                    let wt = CFAbsoluteTimeGetCurrent()
                    await withCheckedContinuation { cont in
                        bridge.transcribeAsync(samples: warmupSamples, initialPrompt: nil, language: .auto, singleSegment: false, maxTokens: 0) { _ in cont.resume() }
                    }
                    Logger.info("[AppState] WhisperKit warmup complete in \(String(format: "%.1f", (CFAbsoluteTimeGetCurrent() - wt) * 1000))ms", subsystem: .model)
                    UserDefaults.standard.set(warmupTag, forKey: warmupKey)
                } else {
                    Logger.info("[AppState] WhisperKit decoder already warmed for this OS version, skipping", subsystem: .model)
                }

                await MainActor.run { [weak self] in
                    guard let self else { return }
                    // Transactional swap: shut down old backend AFTER new one is live
                    let old = self.whisperBridge
                    self.whisperBridge = bridge
                    self.isModelLoaded = true
                    self.loadedBackendType = .whisperKit
                    self.isLoadingWhisperKit = false
                    self.whisperKitDownloadStatus = ""
                    Logger.info("[AppState] WhisperKit active (transactional swap)", subsystem: .model)
                    old?.prepareForShutdown()
                    self.preloadLLM()
                }
                await self?.preloadVAD()
            } catch {
                Logger.error("Failed to load WhisperKit: \(error)", subsystem: .model)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.isLoadingWhisperKit = false
                    self.whisperKitDownloadStatus = ""
                    // Prior backend remains active as fallback — do NOT clear whisperBridge
                    self.errorMessage = "WhisperKit load failed — previous backend still active. \(error.localizedDescription)"
                }
            }
        }
        #endif
    }

    private func preloadSpeechAnalyzer() {
        guard #available(macOS 26.0, *) else {
            Logger.warning("SpeechAnalyzer requires macOS 26+", subsystem: .model)
            return
        }

        guard whisperBridge == nil else {
            Logger.info("SpeechAnalyzer already loaded", subsystem: .model)
            isModelLoaded = true
            loadedBackendType = .speechAnalyzer
            preloadVAD()
            return
        }

        // Cancel any previous load task
        speechAnalyzerLoadTask?.cancel()

        Logger.info("Pre-loading Apple SpeechAnalyzer...", subsystem: .model)
        isLoadingSpeechAnalyzer = true
        speechAnalyzerStatus = "Preparing Apple Speech..."
        let startTime = Date()
        let language = selectedLanguage

        speechAnalyzerLoadTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let locale = language.locale ?? Locale.current
                let bridge = try await SpeechAnalyzerBridge.prepare(locale: locale) { progress in
                    Task { @MainActor [weak self] in
                        self?.speechAnalyzerStatus = "Downloading model... \(Int(progress * 100))%"
                    }
                }

                guard !Task.isCancelled else { return }

                let loadTime = Date().timeIntervalSince(startTime)
                Logger.info("SpeechAnalyzer pre-loaded in \(String(format: "%.2f", loadTime))s", subsystem: .model)

                await MainActor.run { [weak self] in
                    guard let self = self else { return }
                    guard self.selectedBackendType == .speechAnalyzer else { return }

                    // Safety: release any existing bridge that might still be loaded
                    if let old = self.whisperBridge {
                        old.prepareForShutdown()
                        self.whisperBridge = nil
                        Logger.warning("Safety release of existing bridge during SpeechAnalyzer preload", subsystem: .model)
                    }

                    self.whisperBridge = bridge
                    self.speechAnalyzerSupportedLanguageCodes = bridge.supportedLanguageCodes
                    self.loadedModel = nil
                    self.loadedParakeetModel = nil
                    self.isModelLoaded = true
                    self.loadedBackendType = .speechAnalyzer
                    self.isLoadingSpeechAnalyzer = false
                    self.speechAnalyzerStatus = ""
                    self.preloadVAD()
                    self.preloadLLM()

                    Logger.info("SpeechAnalyzer loaded. Process memory: \(String(format: "%.0f", BenchmarkUtilities.currentMemoryMB()))MB", subsystem: .model)
                }
            } catch {
                guard !Task.isCancelled else { return }
                Logger.error("Failed to pre-load SpeechAnalyzer: \(error)", subsystem: .model)
                await MainActor.run { [weak self] in
                    guard let self = self else { return }
                    self.isLoadingSpeechAnalyzer = false
                    self.speechAnalyzerStatus = ""
                    self.errorMessage = "Failed to load Apple Speech: \(error.localizedDescription)"
                }
            }
        }
    }

    /// Pre-load the LLM model if enabled
    /// Load the local language model ahead of use. Skipped while dictation's mode is one the fast
    /// polisher handles on its own (Correct, Grammar): the model would sit in memory, ~2.5 GB, and
    /// never be asked anything — and a model that fails to load then logs an error for a feature
    /// the user is not using (2026-11-08). It loads on first real use instead (`ensureLLMLoaded`).
    func preloadLLM(evenIfFastPolishCovers: Bool = false) {
        // Skip in test environment - tests load LLM directly
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return
        }
        guard llmEnabled else { return }
        if !evenIfFastPolishCovers, deterministicPolishHandlesPostProcessing {
            Logger.info("LLM preload skipped — the fast polisher handles \(AIModeManager.shared.postProcessMode.name); "
                        + "the model loads the first time a rewrite needs it", subsystem: .model)
            return
        }

        // Cancel any in-flight load to prevent duplicate model instances
        llmLoadTask?.cancel()

        let processor = llmPostProcessor ?? LLMPostProcessor()
        llmPostProcessor = processor

        // Skip if already loading or already loaded
        if processor.isLoading || processor.isModelLoaded { return }

        let variant = selectedLLMModel

        let memBefore = BenchmarkUtilities.currentMemoryMB()
        // Detached so this task does not inherit @MainActor — the heavy MLX weight loading and
        // ChatSession inference must not run on the main thread. @MainActor async methods
        // (loadModel, warmupPrompt) auto-hop to the main actor when awaited; non-async @MainActor
        // access (AIModeManager, splitPrompt) is wrapped in MainActor.run { }.
        llmLoadTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                // Weights + warmup are one queue slot: a warmup that lands on top of another
                // family's ANE load is exactly the contention this queue exists to remove.
                try await ModelWorkQueue.shared.run("llm-load") { [weak self] in
                    try await processor.loadModel(variant)
                    let memAfter = BenchmarkUtilities.currentMemoryMB()
                    Logger.info("LLM \(variant.displayName) pre-loaded. Process memory: \(String(format: "%.0f", memBefore))MB → \(String(format: "%.0f", memAfter))MB (+\(String(format: "%.0f", memAfter - memBefore))MB)", subsystem: .model)
                    // Warm up the system prompt KV cache now — absorbs the cold-start prefill penalty
                    // (897ms–24s) into the model load phase rather than the first user transcription.
                    if let self = self {
                        // Gather prompt on main actor (AIModeManager + splitPrompt are @MainActor
                        // non-async, so they need an explicit MainActor.run hop).
                        let sysPrompt: String = await MainActor.run {
                            let mode = AIModeManager.shared.postProcessMode
                            var (prompt, _) = self.splitPrompt(mode.prompt, text: ".")
                            if let lang = mode.targetLanguage, !lang.isEmpty {
                                prompt += " Translate to \(lang)."
                            }
                            return prompt
                        }
                        await processor.warmupPrompt(sysPrompt)
                    }
                }
            } catch {
                Logger.error("Failed to pre-load LLM \(variant.displayName): \(error)", subsystem: .model)
                let msg = "Failed to load model"
                // Write error state to the current processor, not a potentially stale capture
                await MainActor.run { [weak self] in
                    self?.llmPostProcessor?.errorMessage = msg
                    self?.llmPostProcessor?.loadPhase = .error(msg)
                    self?.llmPostProcessor?.isLoading = false
                }
            }
        }
    }

    /// Remove structural prompt tags that the LLM occasionally echoes in its output.
    private static func stripStructuralTags(_ text: String) -> String {
        var out = text
        // Remove complete [CONTEXT=previous]...[/CONTEXT] blocks (including multiline)
        if let regex = try? NSRegularExpression(pattern: #"\[CONTEXT=previous\][\s\S]*?\[/CONTEXT\]"#) {
            let range = NSRange(out.startIndex..., in: out)
            out = regex.stringByReplacingMatches(in: out, range: range, withTemplate: "")
        }
        // Remove any remaining bare structural tags (including truncated [/INPUT without ])
        for tag in ["[CONTEXT=previous]", "[/CONTEXT]", "[INPUT]", "[/INPUT]", "[/INPUT"] {
            out = out.replacingOccurrences(of: tag, with: "")
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Split an AIMode prompt on {transcript} into system prompt + user message wrapper
    private func splitPrompt(_ prompt: String, text: String) -> (systemPrompt: String, userMessage: String) {
        let parts = prompt.components(separatedBy: "{transcript}")
        var systemPart = parts[0]
        // Strip trailing [INPUT]\n from system prompt (it belongs in user message)
        if let inputRange = systemPart.range(of: "[INPUT]", options: .backwards) {
            systemPart = String(systemPart[..<inputRange.lowerBound])
        }
        systemPart = systemPart.trimmingCharacters(in: .whitespacesAndNewlines)
        let userMessage = "[INPUT]\n\(text)\n[/INPUT]"
        return (systemPart, userMessage)
    }

    /// Whole-text post-processing, split into segments and corrected in parallel when that is worth
    /// doing.
    ///
    /// The non-streaming path sends a finished transcript as one prompt, so a 5,000-character
    /// recording is one long serial decode — and it is the case where the user is definitely
    /// waiting, because there was no streaming correction happening while they spoke. Splitting on
    /// sentence boundaries turns it into rows the scheduler can batch, and the same seam repair the
    /// streaming path uses cleans up the joins.
    ///
    /// Falls back to a single call whenever splitting is not clearly right: short text, a
    /// transformative or sampled mode, or a text with no usable boundary. Those are the cases where
    /// a seam would cost more than the parallelism is worth.
    ///
    /// **And whenever there is no decode to parallelise.** This pass and the deterministic polisher
    /// landed on separate branches and meet here. In a strict mode with Fast Polish on,
    /// `applyLLMPostProcessing` returns the token-graph output and never reaches the model, so
    /// splitting would buy nothing and cost two things: each segment would be polished with
    /// `fragment: true`, which suppresses the utterance-final period at every cut, and
    /// `committedChunks(matching:)` would refuse the pause map because a segment is not the text
    /// the chunks describe. Both losses are silent. Splitting exists for the scheduler; with no
    /// scheduler in the path it is subtraction.
    private func applyLLMPostProcessingSegmented(_ text: String) async -> String {
        let mode = AIModeManager.shared.postProcessMode
        let isStrict = (mode.id == AIMode.correctModeId || mode.id == AIMode.grammarModeId)
        guard !(PolishFeatureFlags.isFastPolishEnabled && isStrict) else {
            return await applyLLMPostProcessing(text)
        }
        guard llmEnabled, let processor = llmPostProcessor, processor.isModelLoaded,
              mode.supportsChunkProcessing, mode.temperature == 0,
              text.count >= WholeTextSplitter.minimumSplitLength else {
            return await applyLLMPostProcessing(text)
        }
        let segments = WholeTextSplitter.split(text)
        guard segments.count > 1 else { return await applyLLMPostProcessing(text) }

        Logger.debug("LLM whole-text: \(text.count) chars → \(segments.count) segments",
                     subsystem: .transcription)
        var corrected = [String](repeating: "", count: segments.count)
        await withTaskGroup(of: (Int, String).self) { group in
            for (index, segment) in segments.enumerated() {
                group.addTask { @MainActor in
                    // Fragment mode: a segment begins and ends mid-thought exactly as a streaming
                    // chunk does, so it needs the same instruction not to re-capitalise or add
                    // terminal punctuation at the cut.
                    (index, await self.applyLLMPostProcessing(segment, fragment: true))
                }
            }
            for await (index, result) in group { corrected[index] = result }
        }
        let repaired = ChunkLLMCoordinator.repairSeams(corrected: corrected, raw: segments)
        return repaired.filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// The batching scheduler for this processor and penalty, created on first use.
    ///
    /// Rebuilt rather than reconfigured when either changes: the runners close over both, and a
    /// scheduler holding a stale processor would generate against a model the app has since
    /// unloaded. Any request still queued on the old scheduler is resumed with its own text.
    private func batchScheduler(
        for processor: LLMPostProcessor, repetitionPenalty: Float
    ) -> BatchedLLMScheduler? {
        if let existing = llmBatchScheduler,
           llmBatchSchedulerProcessor === processor,
           llmBatchSchedulerPenalty == repetitionPenalty {
            return existing
        }
        llmBatchScheduler?.cancelAll()
        let scheduler = BatchedLLMScheduler.forProcessor(
            processor, repetitionPenalty: repetitionPenalty)
        llmBatchScheduler = scheduler
        llmBatchSchedulerProcessor = processor
        llmBatchSchedulerPenalty = repetitionPenalty
        return scheduler
    }

    /// Keep a committed chunk for the endpoint polish.
    ///
    /// `start` and `end` come from `TranscriptChunk`, which derives them from sample counts, not
    /// from ASR word timings — so this signal exists identically behind every backend, including
    /// the ones that emit no per-word evidence at all.
    /// Retain a chunk for the deterministic pass, on its **acoustic** span.
    ///
    /// `acousticStart`/`acousticEnd` rather than `start`/`end`: on the eager path the decode span
    /// is contiguous with its neighbours by construction, so the inter-chunk gap is identically
    /// zero and `SentenceTerminator`'s interior rule could never fire. The voiced span recovers
    /// the pause that is sitting inside the span. History and meetings keep reading `start`/`end`
    /// — their timestamps address the recording, not the speech, and moving them would shift
    /// diarizer alignment for a benefit that belongs only here.
    private func retainForPolish(_ chunk: TranscriptChunk) {
        committedChunks.append(DeterministicPolisher.Chunk(
            text: chunk.text,
            start: chunk.acousticStart,
            end: chunk.acousticEnd,
            wordTimings: chunk.wordTimings,
            startsAtSkippedSeam: chunk.startsAtSkippedSeam))
    }

    /// The retained chunks, but only when they still describe `text`.
    ///
    /// `stopAsync` joins the committed chunks and *then* applies dictionary correction and filler
    /// removal, and `applyListFormatting` may reflow the result — so what reaches the polisher is
    /// not always the join. When the two diverge the pause map would be keyed to whitespace tokens
    /// that no longer sit where the joins were, and a mis-keyed pause is worse than no pause: it
    /// ends a sentence in the middle of one. So this returns nil and the caller polishes the plain
    /// string, losing the acoustic signal rather than misusing it.
    ///
    /// Sorted by start because the chunks are appended from a callback whose main-actor hops are
    /// not ordered against each other. If the sort disagrees with how the text was assembled, the
    /// equality check below rejects the set anyway.
    private func committedChunks(matching text: String) -> [DeterministicPolisher.Chunk]? {
        let ordered = committedChunks.sorted { $0.start < $1.start }
        let pieces = ordered.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }
        guard pieces.count > 1 else { return nil }
        guard Self.whitespaceCollapsed(pieces.joined(separator: " "))
                == Self.whitespaceCollapsed(text) else { return nil }
        return ordered
    }

    private static func whitespaceCollapsed(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The short-dictation HUD gets raw growing hypotheses, not the endpoint editor output.
    /// Apply only the shared casing repair here: running filler deletion or punctuation repair on
    /// an unstable hypothesis would fight `SmoothTextUpdater`'s append-only projection.
    private func normalizeLivePreviewCase(_ text: String) -> String {
        if livePreviewProtectedCasingWords == nil {
            let terms = Set(DictionaryManager.shared.entries.map(\.correctForm))
            livePreviewProtectedCasingWords = MidSentenceCaseNormalizer.protectedWords(in: terms)
        }
        // Bounded to the recent window like the meeting preview: this runs on the main actor for every
        // hypothesis, and a long dictation must not make each update slower than the last.
        let protected = livePreviewProtectedCasingWords ?? []
        return LivePreviewWindow.apply(to: text) {
            MidSentenceCaseNormalizer.normalize(text: $0, protectedWords: protected)
        }
    }

    /// Apply LLM post-processing to transcribed text if enabled.
    /// `fragment`: true for a mid-stream chunk. It adds a fragment-mode instruction to the system
    /// prompt telling the model to preserve boundary capitalization and not to add terminal
    /// punctuation. It used to be the previous chunk's corrected tail, but that string was never
    /// injected anywhere — only its nil-ness was read — and keeping it forced the chunk
    /// corrections to run one after another. See `ChunkLLMCoordinator`.
    /// Whether the current post-process mode is handled by the deterministic path rather than the
    /// model.
    ///
    /// Read by the two stop paths before they choose between the per-chunk coordinator and the
    /// whole-text path. The coordinator corrects each chunk in isolation with `fragment: true`,
    /// which for arm B is the wrong shape twice over: it suppresses the utterance-final period at
    /// every cut, and passing chunks one at a time discards the silence between them, which is the
    /// only sentence-boundary evidence the deterministic pass has. It is the same reasoning that
    /// put the short-circuit at the top of `applyLLMPostProcessingSegmented`.
    /// Make sure the local language model is loaded, loading it now if a preload was skipped.
    /// False when the model is switched off or failed to load.
    func ensureLLMLoaded() async -> Bool {
        guard llmEnabled else { return false }
        if llmPostProcessor?.isModelLoaded == true { return true }
        // A load already running is awaited, not restarted: `preloadLLM` cancels the task in flight.
        if llmPostProcessor?.isLoading != true { preloadLLM(evenIfFastPolishCovers: true) }
        await llmLoadTask?.value
        return llmPostProcessor?.isModelLoaded == true
    }

    private var deterministicPolishHandlesPostProcessing: Bool {
        guard PolishFeatureFlags.isFastPolishEnabled else { return false }
        let id = AIModeManager.shared.postProcessMode.id
        return id == AIMode.correctModeId || id == AIMode.grammarModeId
    }

    private func applyLLMPostProcessing(_ text: String, fragment: Bool = false) async -> String {
        // Skip AI post-processing if text has no real word content (silence/hallucination leak)
        guard text.contains(where: { $0.isLetter }) else {
            return text
        }

        let mode = AIModeManager.shared.postProcessMode

        // Deterministic polish *instead of* the model, in strict correction modes only.
        //
        // Everything the Correct prompt does — fillers, duplicates, whitespace, aliases, casing,
        // and now sentence punctuation from the pauses in the speech itself — happens on the token
        // graph. So the strict path is non-generative end to end: no wording is invented, every
        // change is one gated edit, and the utterance is finished in single-digit milliseconds
        // rather than seconds. This also replaces the old `text.count <= 15` fast path; length was
        // never the question.
        //
        // Transformative modes (translate, summarize, rewrite) keep the previous path untouched —
        // their output is genuinely new wording, which is the one job that needs a generative
        // model. The 4B does not unload; it leaves the dictation latency path.
        //
        // List formatting is off here because both call sites already ran `applyListFormatting`.
        //
        // Off is not an approximation of the shipped path — it *is* the shipped path,
        // `text.count <= 15` fast path included, because an A/B whose control drifted from what
        // ships cannot attribute a bad result to an arm.
        //
        // **This runs before the `llmEnabled` / `isModelLoaded` guard, and that placement is the
        // whole feature.** It used to sit after it, which meant the deterministic path — the one
        // whose Settings card reads "Polish without the language model" — only ran for users who
        // had the language model switched on and resident. `llmEnabled` defaults to false, so on
        // a fresh install the flag was on, the switch said on, and nothing polished: raw ASR went
        // to the clipboard and not one `polish:` line was written. A flag that is on by default
        // and gated behind a flag that is off by default is off.
        let isStrict = (mode.id == AIMode.correctModeId || mode.id == AIMode.grammarModeId)
        if PolishFeatureFlags.isFastPolishEnabled, isStrict {
            let polisher = DeterministicPolisher.forTranscript(
                dictionaryEntries: DictionaryManager.shared.entries,
                formatsLists: false,
                // Chat boxes: do not close the final sentence. This is only half of messaging
                // suppression — it stops `SentenceTerminator` *inserting* a period, but whisper
                // usually produces one itself. `TrailingPeriodSuppressor` in `insertText` is the
                // other half. `.unknown` (every unrecognised app, and the feature switched off)
                // resolves to `true`, which is the prior behaviour.
                terminatesUtteranceEnd: currentStyleProfile.terminatesUtteranceEnd,
                // No model on a fragment. See the `context` note below: a mid-stream chunk cannot
                // be judged for the edits the certified cells make, and running the encoder on it
                // would spend the latency without earning an edit.
                editor: fragment ? nil : PolishEditor.current())
            // Chunks when they are still an honest description of this text, the string
            // otherwise. The chunk form is what carries the silence between them, and silence
            // is the only evidence of a sentence boundary that survives every backend.
            let chunks = fragment ? nil : committedChunks(matching: text)

            // The authoritative pass, so the model is allowed to see it. A fragment is not: its
            // ends are artefacts of the VAD cut, and terminal punctuation and sentence-initial
            // casing — most of what the certified cells do — are not decidable there.
            //
            // The language is the transcriber's resolved one, never `selectedLanguage`, which is
            // `.auto` for most users. Handing `.auto` down would key every calibration lookup to a
            // language that has no cells, and every proposal would be capped as unmeasured —
            // the editor would run, cost its encoder pass, and apply nothing.
            //
            // `effectiveLanguage` alone is not enough, and the first build that shipped this
            // logged `editor=on/unknown` on every English dictation because of it. It resolves
            // through the route decision, then the configured language, then the arbiter, then
            // the session floor — and on a short push-to-talk utterance under auto-detect none of
            // those four ever fires. The floor in particular cannot bootstrap itself: it is only
            // written from a *non*-`.auto` resolution, so a session that starts at `.auto` stays
            // there. Meanwhile whisper detected `en` at p = 0.99 on the very pass that produced
            // this text. `lastDetectedLanguage` is that answer, and falling back to it is the
            // same thing the history record two thousand lines below already does.
            let resolved = streamingTranscriber?.effectiveLanguage
            let detected = resolved == nil || resolved == .auto
                ? whisperBridge?.lastDetectedLanguage.flatMap(TranscriptionLanguage.init(rawValue:))
                : resolved
            let context = EditContext(language: detected == .auto ? nil : detected,
                                      pass: fragment ? .live : .authoritative)
            let polished: DeterministicPolisher.Result
            if let chunks {
                polished = await polisher.polish(chunks: chunks, context: context)
            } else {
                polished = await polisher.polish(text: text, context: context)
            }

            // Arm B is terminal in strict correction modes: the 4B is not consulted at all, which
            // is the point — a decode the user waits ~1.8s for, to adjust punctuation the pipeline
            // has already restored from the pauses in their own speech, is a cost with no matching
            // benefit.
            //
            // One line, at `info`, naming the arm. `stateDescription` existed for exactly this and
            // had no caller that survived; a user reporting "the output looks wrong" produced a log
            // with nothing in it to attribute the result to an arm, which is the one thing shipping
            // this behind a switch was supposed to buy. `needsGenerativePass` rides along rather
            // than being deleted: it was the control flow, and now it is the diagnostic that says
            // how often the deterministic output still looks unfinished — the number that would
            // justify bringing the fallback back. A predicate that stops being observable the
            // moment it stops being load-bearing is how a regression hides.
            // The gaps are in the line because their absence was the bug and could not be seen
            // from the outside: "1 edits, 3 chunks" reads like a working pass, and the reason it
            // was not one is that every gap between those three chunks was 0.00s.
            let spans = chunks ?? []
            let gaps = zip(spans, spans.dropFirst())
                .map { String(format: "%.2f", max(0, $1.start - $0.end)) }
                .joined(separator: "/")
            Logger.info("polish: \(PolishFeatureFlags.stateDescription), "
                        + "\(polished.appliedEdits.count) edits, "
                        + "\(chunks?.count ?? 0) chunks"
                        + (gaps.isEmpty ? "" : " gaps=\(gaps)s") + ", "
                        + "residual=\(polished.needsGenerativePass), "
                        + "editor=\(polisher.editor == nil ? "off" : "on")"
                        + "/\(context.language?.rawValue ?? "unknown"), "
                        + "llm=\(llmEnabled ? "on" : "off")", subsystem: .transcription)
            return polished.text
        }

        // Everything past here is the model, so everything past here needs the model.
        guard llmEnabled, await ensureLLMLoaded(), let processor = llmPostProcessor else {
            return text
        }
        guard !mode.prompt.isEmpty else { return text }

        let input = text

        // Fast-path: skip LLM for very short, already-clean text in strict correction modes.
        // Pre-cleaner handles filler removal and dedup; LLM adds no value for "OK." or "Yes."
        // Unreachable when Fast Polish is on — the branch above already returned for strict modes —
        // and kept exactly as it was so that "off" restores the shipped path rather than a
        // simplification of it.
        if !PolishFeatureFlags.isFastPolishEnabled, text.count <= 15 {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let firstUpper = trimmed.first?.isUppercase ?? false
            let endsPunct = ".!?".contains(trimmed.last ?? Character(" "))
            if firstUpper && endsPunct && isStrict {
                Logger.debug("LLM skip: short clean text (\(trimmed.count) chars)", subsystem: .transcription)
                return text
            }
        }

        activeAIModeName = mode.name
        defer { activeAIModeName = nil }

        do {
            // Pre-clean: normalize, dedup, protect tokens
            let precleanResult = TranscriptPreCleaner.preclean(input)

            // Split prompt into system prompt + user message with [INPUT] envelope.
            // When correcting a chunk, prepend the previous chunk's tail so the LLM
            // has sentence-boundary context and won't over-punctuate at the cut point.
            var (systemPrompt, baseUserMessage) = splitPrompt(mode.prompt, text: precleanResult.text)
            // Explicitly forbid echoing the user-message delimiters. Short streaming chunks are
            // out-of-distribution for the fine-tuned model and occasionally trigger [/INPUT echoing.
            systemPrompt += "\nDo not include [INPUT] or [/INPUT] in your response."
            let userMessage: String
            // Fragment mode: a mid-stream chunk, not a full text.
            // Inject only into the system prompt — never into the user message.
            // Injecting context into the user message causes the model to echo its content.
            if fragment {
                systemPrompt += "\n\nThis is a speech fragment from a continuous dictation stream — it may begin or end mid-sentence. Do NOT capitalize the first word unless the source already capitalizes it or it is a proper noun/acronym. Do NOT add terminal punctuation (.!?) at the end unless the source already contains it."
            }
            userMessage = baseUserMessage

            Logger.step(.asrStart, .transcription, ["mode": .string(mode.name), "in": .string(Logger.redact(precleanResult.text))])

            // Greedy modes go through the batching scheduler; sampled ones do not.
            //
            // The batched decoder is greedy by construction, so routing a mode with
            // `temperature > 0` through it would silently replace sampling with argmax — a change
            // in output, not just in speed. Correct (temperature 0) is the mode that runs
            // per-chunk and the one this exists for; Rewrite (0.25) keeps the sampled path.
            //
            // Scheduling a lone request costs one main-actor hop and then goes to the same
            // single-stream `process` call, so nothing is lost when there is nothing to batch.
            var processed: String
            if mode.temperature == 0,
               let scheduler = batchScheduler(for: processor,
                                              repetitionPenalty: mode.repetitionPenalty) {
                var instructions = systemPrompt
                if let lang = mode.targetLanguage, !lang.isEmpty {
                    // `process` appends this itself; the batch path takes finished instructions,
                    // so the caller has to. Mismatching it would split the warm-prefix cache.
                    instructions += " Translate to \(lang)."
                }
                processed = await scheduler.submit(
                    LLMBatchRequest.make(
                        text: precleanResult.text,
                        userMessage: userMessage,
                        targetLanguage: mode.targetLanguage,
                        maxTokensCap: mode.maxTokensCap),
                    instructions: instructions)
            } else {
                processed = try await processor.process(
                    text: precleanResult.text,
                    systemPrompt: systemPrompt,
                    userMessage: userMessage,
                    targetLanguage: mode.targetLanguage,
                    temperature: mode.temperature,
                    topP: mode.topP,
                    topK: mode.topK,
                    repetitionPenalty: mode.repetitionPenalty,
                    maxTokensCap: mode.maxTokensCap
                )
            }

            // Strip any leaked structural tags — the LLM must never reproduce them
            // but occasionally does when context blocks are present.
            processed = Self.stripStructuralTags(processed)

            // Restore protected tokens
            processed = TranscriptPreCleaner.restorePlaceholders(processed, precleanResult.placeholders)

            // Post-validate output
            let profile = TranscriptPostValidator.profileFor(modeId: mode.id)
            let (valid, reason) = TranscriptPostValidator.validate(
                original: precleanResult.text,
                processed: processed,
                profile: profile
            )
            if !valid {
                Logger.warning("LLM output failed validation (\(reason ?? "unknown")), using pre-cleaned original", subsystem: .transcription)
                return TranscriptPreCleaner.restorePlaceholders(precleanResult.text, precleanResult.placeholders)
            }

            Logger.step(.asrDone, .transcription, ["mode": .string(mode.name), "in": .int(input.count), "out": .int(processed.count)])
            return processed
        } catch {
            // The deterministic result, not the raw one: every edit in it was gated, so it is
            // strictly closer to the intended output than what the ASR emitted.
            Logger.error("LLM post-processing failed: \(error)", subsystem: .transcription)
            return input
        }
    }

    /// Process transcription through rewrite mode LLM
    private func processRewriteMode(transcription: String) async -> String {
        // The model is not preloaded while the fast polisher covers dictation; load it now.
        _ = await ensureLLMLoaded()
        // Initialize rewrite service lazily
        if rewriteModeService == nil, let processor = llmPostProcessor {
            rewriteModeService = RewriteModeService(llmProcessor: processor)
        }

        guard let service = rewriteModeService else {
            Logger.warning("Rewrite mode: no LLM available, returning raw transcription", subsystem: .transcription)
            return transcription
        }

        let mode = AIModeManager.shared.rewriteMode
        let rewritePrompt = mode.prompt.isEmpty ? nil : mode.prompt.replacingOccurrences(of: "{transcript}", with: "")
        // Capture selected text at transcription-complete time via Cmd+C simulation.
        // This replaces the old nil-forever capturedSelectedText field.
        #if !APP_STORE
        let selectedTextForRewrite = await textSelectionService?.getSelectedText()
        #else
        let selectedTextForRewrite: String? = nil
        #endif
        do {
            let result = try await service.process(
                instruction: transcription,
                selectedText: selectedTextForRewrite,
                rewritePrompt: rewritePrompt
            )
            Logger.step(.asrDone, .transcription, ["mode": .string(mode.name), "in": .int(transcription.count), "out": .int(result.count)])
            return result
        } catch {
            Logger.error("Rewrite mode failed: \(error)", subsystem: .transcription)
            return transcription
        }
    }

    /// Apply list formatting to transcribed text (deterministic engine + optional LLM fallback)
    private func applyListFormatting(_ text: String) async -> String {
        guard listFormattingEnabled else { return text }

        // Skip list formatting if text has no real word content
        guard text.contains(where: { $0.isLetter }) else { return text }

        let result = ListFormatter.format(text)

        // LLM fallback: if deterministic found nothing and AI mode enabled
        if listFormattingAIEnabled, result == text,
           let processor = llmPostProcessor, processor.isModelLoaded {
            do {
                let listMode = AIMode.builtInDefault(for: AIMode.listFormatModeId) ?? AIMode.defaultMode()
                let (listSystemPrompt, listUserMessage) = splitPrompt(listMode.prompt, text: text)
                let llmResult = try await processor.process(
                    text: text,
                    systemPrompt: listSystemPrompt,
                    userMessage: listUserMessage,
                    temperature: listMode.temperature,
                    topP: listMode.topP,
                    topK: listMode.topK,
                    repetitionPenalty: listMode.repetitionPenalty,
                    maxTokensCap: listMode.maxTokensCap
                )
                Logger.step(.asrDone, .transcription, ["mode": .string("list-llm"), "in": .int(text.count), "out": .int(llmResult.count)])
                return llmResult
            } catch {
                Logger.error("LLM list formatting failed: \(error)", subsystem: .transcription)
                return text
            }
        }

        if result != text {
            Logger.step(.asrDone, .transcription, ["mode": .string("list"), "in": .int(text.count), "out": .int(result.count)])
        }

        return result
    }

    /// Pre-load the Silero VAD model for voice activity detection
    /// VAD is completely optional - the app works fine without it
    func preloadVAD() {
        // Skip in test environment
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return
        }
        guard sileroVAD == nil else {
            Logger.debug("Silero VAD already loaded", subsystem: .model)
            isVADLoaded = true
            return
        }

        let vadPath = ModelDownloader.shared.vadModelPath()

        // First ensure the VAD model is downloaded
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                Logger.debug("Checking for Silero VAD model...", subsystem: .model)

                // Download VAD model if needed (small ~2MB download)
                try await ModelDownloader.shared.ensureVADModelDownloaded()

                // Double-check file exists and has reasonable size
                guard FileManager.default.fileExists(atPath: vadPath.path) else {
                    Logger.warning("VAD model file not found — app will continue without speech detection", subsystem: .model)
                    return
                }

                // Verify file size
                if let attrs = try? FileManager.default.attributesOfItem(atPath: vadPath.path),
                   let size = attrs[.size] as? Int64 {
                    Logger.debug("VAD model found: \(String(format: "%.2f", Double(size) / 1024.0 / 1024.0)) MB", subsystem: .model)
                }

                Logger.info("Pre-loading Silero VAD...", subsystem: .model)
                let startTime = Date()

                // Load VAD model (now calls ggml_backend_load_all first)
                let vad = try SileroVAD(modelPath: vadPath)
                let loadTime = Date().timeIntervalSince(startTime)
                Logger.info("Silero VAD pre-loaded in \(String(format: "%.2f", loadTime))s", subsystem: .model)

                await MainActor.run { [weak self] in
                    guard let self = self else { return }
                    self.sileroVAD = vad
                    self.isVADLoaded = true
                }
            } catch {
                Logger.warning("Failed to load Silero VAD: \(error.localizedDescription) — app will work without speech detection", subsystem: .model)
                // VAD is completely optional, continue without it
                await MainActor.run { [weak self] in
                    self?.isVADLoaded = false
                }
            }
        }
    }

    // MARK: - Language Routing

    /// Pre-load the language routing infrastructure (detector + model pool)
    func preloadLanguageRouting() {
        // Skip in test environment
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return
        }
        guard routingConfig.isRoutingEnabled else {
            Logger.debug("Language routing disabled (single language)", subsystem: .model)
            return
        }

        // Parakeet/Nemotron/Qwen3 detect language natively — skip WhisperBridge detection +
        // ModelPool. Qwen3 prints a `language <Name>` header before the transcript and the bridge
        // ratchets on it, so a second detection pass would cost a model load for nothing.
        guard !selectedBackendType.detectsLanguageNatively else {
            Logger.info("Language routing skipped — \(selectedBackendType.displayName) detects language natively", subsystem: .model)
            // Release any stale pool left over from a previous WhisperCpp routing session
            modelPool?.releaseAll()
            modelPool = nil
            return
        }

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }

            // Validate multilingual fallback availability
            let fallbackModel = await MainActor.run { self.buildFallbackModel() }
            if !(await ModelDownloader.shared.isModelDownloaded(fallbackModel)) {
                Logger.warning("Multilingual fallback model \(fallbackModel.displayName) not downloaded, attempting download", subsystem: .model)
                do {
                    try await ModelDownloader.shared.downloadModel(fallbackModel, progressCallback: { _ in })
                } catch {
                    Logger.warning("Failed to download fallback model, disabling routing: \(error)", subsystem: .model)
                    return
                }
            }

            // Register the current whisperBridge as fallback
            await MainActor.run { [weak self] in
                guard let self else { return }
                // Create ModelPool — detection now uses the resident V3 bridge directly.
                // `ModelPool` is main-actor state, so it is built here rather than off-main.
                let pool = ModelPool()
                let fallbackProfile = self.buildFallbackProfile()

                if let bridge = self.whisperBridge {
                    try? pool.loadFallback(profile: fallbackProfile, backend: bridge)
                }

                self.modelPool = pool
                Logger.info("Language routing initialized (\(self.routingConfig.allowedLanguages.count) languages)", subsystem: .model)

                // Optionally preload standby for primary language
                if let primary = self.routingConfig.primaryLanguage {
                    let downloaded = ModelDownloader.shared.downloadedModelSet()
                    if let specializedModel = WhisperModel.recommendedModel(for: primary, downloaded: downloaded),
                       specializedModel != self.selectedModel {
                        let standbyProfile = ModelProfile(
                            model: specializedModel,
                            backend: .whisperCpp,
                            language: primary,
                            isSpecialized: true
                        )
                        pool.preloadStandby(profile: standbyProfile)
                    }
                }
            }
        }
    }

    /// Build the fallback model — must be multilingual
    private func buildFallbackModel() -> WhisperModel {
        if selectedModel.isMultilingual {
            return selectedModel
        }
        // English-only model selected — upgrade to largeTurboQ5
        Logger.info("Fallback upgraded from \(selectedModel.displayName) to \(WhisperModel.largeTurboQ5.displayName) (multilingual required)", subsystem: .model)
        return .largeTurboQ5
    }

    /// Build fallback ModelProfile from current state
    private func buildFallbackProfile() -> ModelProfile {
        let model = buildFallbackModel()
        return ModelProfile(
            model: model,
            backend: .whisperCpp,
            language: .auto,
            isSpecialized: false
        )
    }

    /// Build language → model mapping from downloaded models and config
    private func buildLanguageModelMap() -> [TranscriptionLanguage: ModelProfile] {
        let downloaded = ModelDownloader.shared.downloadedModelSet()
        var map: [TranscriptionLanguage: ModelProfile] = [:]

        for lang in routingConfig.allowedLanguages {
            // Check user overrides first
            if let overrideRaw = routingConfig.languageModelOverrides[lang.rawValue],
               let overrideModel = WhisperModel(filename: overrideRaw),
               downloaded.contains(overrideModel) {
                map[lang] = ModelProfile(
                    model: overrideModel,
                    backend: .whisperCpp,
                    language: lang,
                    isSpecialized: true
                )
                continue
            }

            // Use recommended model if available
            if let recommended = WhisperModel.recommendedModel(for: lang, downloaded: downloaded) {
                map[lang] = ModelProfile(
                    model: recommended,
                    backend: .whisperCpp,
                    language: lang,
                    isSpecialized: true
                )
            } else {
                // Use the selected model (multilingual)
                map[lang] = ModelProfile(
                    model: selectedModel.isMultilingual ? selectedModel : .largeTurboQ5,
                    backend: .whisperCpp,
                    language: lang,
                    isSpecialized: false
                )
            }
        }

        return map
    }

    // MARK: - Vocabulary Boosting

    /// Configure CTC vocabulary boosting on a FluidAudioBridge's final-pass manager
    private func configureVocabularyBoostingOnBridge(_ bridge: FluidAudioBridge, variant: ParakeetModelVariant) {
        Task.detached(priority: .utility) { [weak self] in
            guard let self = self else { return }
            do {
                let entries = await DictionaryManager.shared.entries
                let words = await MainActor.run { self.promptWordsEnabled ? self.promptWords : [] }
                guard let vocabBundle = try await VocabularyStore.buildVocabulary(entries: entries, promptWords: words) else {
                    Logger.debug("No vocabulary terms for CTC boosting", subsystem: .transcription)
                    return
                }
                try await bridge.configureVocabularyBoosting(
                    vocabulary: vocabBundle.vocabulary,
                    ctcModels: vocabBundle.ctcModels
                )
            } catch {
                Logger.warning("Failed to configure vocabulary boosting: \(error.localizedDescription)", subsystem: .transcription)
                // Non-fatal — transcription still works without boosting
            }
        }
    }

    /// Reconfigure vocabulary boosting after dictionary or prompt word changes
    private func reconfigureVocabularyBoosting() {
        guard selectedBackendType == .parakeet,
              let bridge = whisperBridge as? FluidAudioBridge else { return }

        let variant = selectedParakeetModel
        configureVocabularyBoostingOnBridge(bridge, variant: variant)
    }

    private func livePreviewBridge(for bridge: TranscriptionBackend) -> TranscriptionBackend? {
        #if canImport(WhisperKit)
        // WhisperKit can provide low-latency rolling previews with the already-loaded
        // Core ML model. StreamingTranscriber serializes these with committed chunks.
        if bridge is WhisperKitBridge { return bridge }
        #endif
        if bridge is FluidAudioBridge { return bridge }
        #if canImport(FluidAudio)
        if bridge is Qwen3ASRBridge { return bridge }
        #endif
        // WhisperBridge uses eager streaming — the main model's rolling decode IS the preview.
        // Tiny model is no longer used for live preview or detection.
        // Detection uses the resident V3 bridge; live preview on whisper.cpp is eager streaming.
        if bridge is WhisperBridge { return nil }
        return nil
    }

    // MARK: - Global Dictation Lifecycle

    /// Start global dictation — creates and starts the key listener
    func startGlobalDictation() {
        guard keyListener == nil else {
            keyListener?.start()
            return
        }
        let listener = GlobalKeyListener()
        keyListener = listener
        configureKeyListenerCallbacks(listener)
        listener.start()
        Logger.info("System-wide dictation enabled", subsystem: .app)
    }

    /// Stop global dictation — stops and removes the key listener
    func stopGlobalDictation() {
        keyListener?.stop()
        keyListener = nil
        Logger.info("System-wide dictation disabled", subsystem: .app)
    }

    /// Configure key listener callbacks (reusable for both init and toggle)
    func configureKeyListenerCallbacks(_ listener: GlobalKeyListener) {
        listener.onFnPressed = { [weak self] in
            Task { @MainActor in
                self?.startRecording()
            }
        }
        listener.onFnReleased = { [weak self] in
            Task { @MainActor in
                self?.stopRecording()
            }
        }
        listener.onShortcutCancelled = { [weak self] in
            Task { @MainActor in
                self?.cancelRecording()
            }
        }
        listener.onHandsFreeActivated = { [weak self] in
            Task { @MainActor in
                guard let self = self else { return }
                // Fn+L during a meeting starts no dictation (startRecording() refuses), so the
                // toast and the flag would advertise a hands-free session that does not exist.
                guard !self.isMeetingMode else {
                    Logger.info("Hands-free activation ignored — a meeting recording is active", subsystem: .app)
                    return
                }
                self.isHandsFreeRecording = true
                self.showHandsFreeToast = true
                Logger.info("Hands-free recording activated", subsystem: .app)
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                    self?.showHandsFreeToast = false
                }
            }
        }

        #if !APP_STORE
        // Rewrite mode callback — single keypress rewrites selected text directly (no recording)
        listener.onRewriteShortcutPressed = { [weak self] in
            Task { @MainActor in
                guard let self = self else { return }
                guard self.llmEnabled else {
                    Logger.warning("Rewrite shortcut: AI post-processing not enabled", subsystem: .app)
                    return
                }
                guard self.llmPostProcessor?.isModelLoaded == true else {
                    Logger.warning("Rewrite shortcut: LLM model not loaded", subsystem: .app)
                    return
                }
                await self.rewriteSelectedText()
            }
        }
        #endif

        // Transcription picker callbacks (Option+V)
        listener.onPickerActivated = { [weak self] in
            Task { @MainActor in
                guard self?.state == .idle else {
                    Logger.info("Picker show blocked — state not idle: \(self?.state.displayText ?? "nil")", subsystem: .app)
                    return
                }
                TranscriptionPickerState.shared.show()
            }
        }
        listener.onPickerCycled = {
            Task { @MainActor in
                TranscriptionPickerState.shared.cycleNext()
            }
        }
        listener.onPickerConfirmed = {
            Task { @MainActor in
                TranscriptionPickerState.shared.confirmSelection()
            }
        }

        listener.onPickerCancelled = {
            Task { @MainActor in
                TranscriptionPickerState.shared.dismiss()
            }
        }

        // Escape is claimed only for as long as the picker is on screen, whichever way it
        // was opened — Option+V or the Island launcher.
        TranscriptionPickerState.shared.onShow = { [weak listener] in
            listener?.beginEscapeCapture()
        }

        // Reset pickerVisible when the picker is dismissed without Option release
        // (e.g., user clicks away or presses Escape)
        TranscriptionPickerState.shared.onDismiss = { [weak listener] in
            listener?.endEscapeCapture()
            listener?.resetPickerVisible()
        }
    }

    // MARK: - In-App Transcription

    /// Start recording in in-app mode (no text entry into other apps, no Accessibility required)
    func startInAppRecording() {
        guard allowCaptureDuringAudioSetup() else { return }
        // Show loading indicator if model isn't ready (works even during download)
        #if canImport(FluidAudio)
        let inAppBackend = effectiveInAppBackend
        let nemotronReadyInApp = (inAppBackend == .nemotron && nemotronBridgeInstance != nil)
            || (inAppBackend == .nemotronHebrew && nemotronHebrewBridgeInstance != nil)
        #else
        let nemotronReadyInApp = false
        #endif
        guard inAppTranscriptionBridge != nil || nemotronReadyInApp else {
            showModelLoadingToast = true
            // Safety timeout — dismiss if model never loads (e.g., no model downloaded)
            DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) { [weak self] in
                self?.showModelLoadingToast = false
            }
            Logger.warning("Cannot start recording - model not pre-loaded", subsystem: .app)
            return
        }

        // Block mic recording while file transcription is using the shared model
        guard !fileTranscriptionManager.isTranscribing else {
            showFileTranscribingToast = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                self?.showFileTranscribingToast = false
            }
            Logger.info("Recording blocked — file transcription in progress", subsystem: .app)
            return
        }

        guard state == .idle else { return }

        let bridge: TranscriptionBackend = inAppTranscriptionBridge ?? NullTranscriptionBackend()

        isInAppMode = true
        lastInAppTranscription = ""

        // Set state immediately so UI updates
        state = .recording(startTime: Date())
        liveTranscription = ""
        livePreviewProtectedCasingWords = nil
        recordingSessionID = UUID()  // Force SwiftUI state reset
        committedChunks = []
        isLiveTranscriptionRTL = selectedLanguage.isRTL
        isOutputAudioMuted = muteOtherAudioDuringRecording  // Initialize runtime toggle from setting
        lastAmplitudeUpdateTime = nil  // Reset audio-progress watchdog
        lastNonSilentAmplitudeTime = nil
        hasTriggeredSilentAudioDump = false
        chunkLLMCoordinator.reset()  // Clear any leftover state from previous recording
        startStartupWatchdog()  // cancelled when audio starts; waits on the recorder, not the clock

        // Play feedback sound first (user hears it) — except in a meeting, which starts silently.
        // startMeetingRecording() assigns activeMeetingSession before calling this, on the same
        // MainActor hop with no await between, so isMeetingMode is already true here.
        if !suppressesFeedbackSound {
            soundPlayer?.playStartSound()
        }

        Task { [weak self] in
            // Weak at the top so the nested `[weak self]` callbacks below are not undercut by an
            // implicit strong capture; the body itself runs with a strong `self`.
            guard let self else { return }
            do {
                #if canImport(WhisperKit)
                // Reset gate before StreamingTranscriber is created — synchronous, no race
                if let wkBridge = bridge as? WhisperKitBridge {
                    wkBridge.beginSession()
                }
                #endif

                #if canImport(FluidAudio)
                let nemotronInApp: NemotronBridge? = inAppBackend == .nemotron ? nemotronBridgeInstance : nil
                // Preview-only: the built-in engine (Apple dictation) drives live text and the
                // selected engine produces the final transcript. See `builtinEngineDrivesLiveText`.
                let builtinInApp: AnyObject? = builtinEngineDrivesLiveText(for: inAppBackend) ? systemLivePreviewInstance : nil
                let nemotronPreviewOnlyInApp = builtinInApp != nil
                let nemotronHebrewInApp: NemotronHebrewBridge? = inAppBackend == .nemotronHebrew ? nemotronHebrewBridgeInstance : nil
                let anyNemotronInApp: (any AnyObject)? = (nemotronInApp as AnyObject?) ?? builtinInApp ?? (nemotronHebrewInApp as AnyObject?)
                #else
                let anyNemotronInApp: AnyObject? = nil
                #endif
                // When routing is disabled (single allowed language) and the user chose auto-detect,
                // pass the sole allowed language explicitly. Without this the transcriber starts as
                // .auto, whisper re-detects on every eager pass, and languageIsLocked is false for the
                // full 30 s unroutedCommitGrace — blocking all LocalAgreement-2 confirmation.
                let startLanguage = routingConfig.singleLanguageStartLanguage ?? selectedLanguage
                streamingTranscriber = StreamingTranscriber(backend: bridge, vad: sileroVAD, language: startLanguage, initialPrompt: promptWordsString, fillerWordRemovalEnabled: fillerWordRemovalEnabled, modelPool: modelPool, languageRouter: routingConfig.isRoutingEnabled ? LanguageRouter(allowed: routingConfig.allowedLanguages, primary: routingConfig.primaryLanguage) : nil, modelRouter: routingConfig.isRoutingEnabled ? ModelRouter(languageModelMap: buildLanguageModelMap(), fallbackProfile: buildFallbackProfile()) : nil, previewBridge: livePreviewBridge(for: bridge), nemotronBridge: anyNemotronInApp, nemotronPreviewOnly: nemotronPreviewOnlyInApp, eagerStreamOverride: pauseCutDictation(previewOnly: nemotronPreviewOnlyInApp))

                // Wire language detection → UI update
                streamingTranscriber?.onLanguageDetected = { [weak self] lang in
                    self?.activeRouteInfo = "Detected: \(lang.displayName)"
                    self?.isLiveTranscriptionRTL = lang.isRTL
                }
                streamingTranscriber?.onLanguageForcingUnavailable = { [weak self] lang in
                    self?.reportLanguageForcingUnavailable(lang)
                }
                streamingTranscriber?.onLivePreviewUnavailable = { [weak self] lang in
                    self?.handleLivePreviewUnavailable(lang)
                }
                // Re-verify Apple's install state every session: a language removed in System
                // Settings since launch is then reinstalled rather than silently missing.
                refreshSystemLanguages(installMissing: true)
                // A language of the user's that Apple has no assets for yet: say so and install it.
                if let missing = builtinEngineLanguages.first(where: { Self.isMissing(self.systemLanguageStatuses[$0]) }) {
                    handleLivePreviewUnavailable(missing)
                }

                // Wire incremental CoreData persistence for crash recovery
                // and per-chunk LLM correction (runs during audio collection windows).
                // Capture session/startDate at wiring time — activeMeetingSession is nilled
                // inside stopInAppRecording()'s Task AFTER stopAsync() completes, so the tail
                // chunk fires while activeMeetingSession is still set. The captured refs are a
                // safety net in case of any ordering race between the async stop and the nil.
                let capturedMeetingSession = activeMeetingSession
                let capturedGeneration = activeMeetingSession?.chunkGeneration ?? 0

                #if canImport(FluidAudio)
                // Which callback carries the **full accumulated transcript** this recording.
                // `MeetingSpeakerCoordinator` diffs accumulated text and rejects anything
                // shorter than it has already emitted, so picking the wrong source does not
                // degrade attribution — it stops it dead. Naming the three shapes beats
                // re-deriving them from `inAppBackend` at each callback.
                let coordinatorFeed = MeetingCoordinatorFeed(inAppBackend: inAppBackend,
                                                             builtinDrivesPreview: nemotronPreviewOnlyInApp)
                let hasAccumulatedSource = coordinatorFeed != nil
                    && (anyNemotronInApp != nil || inAppBackend == .qwen3asr)
                meetingTranscriptFeed = hasAccumulatedSource ? coordinatorFeed : nil
                // Apple dictation writes this meeting's cards: whisper stays idle while it streams
                // (see `StreamingTranscriber.liveEngineWritesMeeting`).
                if capturedMeetingSession != nil, hasAccumulatedSource, coordinatorFeed == .accumulatedPartials {
                    streamingTranscriber?.liveEngineWritesMeeting = true
                }
                if let meetingSession = capturedMeetingSession, hasAccumulatedSource {
                    let coordinator = MeetingSpeakerCoordinator()
                    meetingSpeakerCoordinator = coordinator
                    // Fresh session, empty transcript. Carrying the previous meeting's last
                    // snapshot would make this meeting's first update read as a shrink and be
                    // dropped for the whole recording.
                    meetingTranscriptAccumulator.reset()
                    meetingPendingTail = ""
                    meetingVolatileTail = ""
                    meetingSettledWordCount = 0
                    meetingVolatileTracker.reset()
                    // Signal to MeetingSession that livePreviewText is now owned by the
                    // coordinator's onPendingTail callback — accumulate() must not clear it.
                    meetingSession.coordinatorOwnsTail = true
                    // Apple dictation revises its newest words, so its live text cannot feed the
                    // coordinator (which rejects any rewrite). Its committed words can: they
                    // never change. The still-volatile words are shown after the pending tail.
                    if coordinatorFeed == .accumulatedPartials, let builtin = builtinInApp as? SystemLivePreviewBridge {
                        Task { [weak self] in
                            // Settled words with their audio times — the live paragraph engine breaks
                            // on the real pauses between them (docs/exec-plans/live-transcript-paragraphs.md).
                            await builtin.setTimedWordsCallback { [weak self] words in
                                Task { @MainActor [weak self] in
                                    guard let self, let coordinator = self.meetingSpeakerCoordinator else { return }
                                    self.meetingSettledWordCount += words.count
                                    self.enqueueCoordinatorText(coordinator) { await $0.onTimedWords(words) }
                                }
                            }
                        }
                    }
                    Task {
                        await coordinator.setWordsCallback { words, speakerIndex in
                            Task { @MainActor in
                                guard meetingSession.chunkGeneration == capturedGeneration else { return }
                                meetingSession.onAttributedWords(words, speakerIndex: speakerIndex)
                            }
                        }
                    }
                    Task { [weak self] in
                        await coordinator.setCallbacks(
                            onAttributed: { text, speakerIndex, start, end in
                                Task { @MainActor in
                                    guard meetingSession.chunkGeneration == capturedGeneration else { return }
                                    meetingSession.onAttributedText(
                                        text: text,
                                        speakerIndex: speakerIndex,
                                        startTimestamp: start,
                                        endTimestamp: end
                                    )
                                }
                            },
                            onPendingTail: { [weak self] tail in
                                Task { @MainActor [weak self] in
                                    guard meetingSession.chunkGeneration == capturedGeneration else { return }
                                    self?.meetingPendingTail = tail
                                    meetingSession.livePreviewText = SystemLivePreviewBridge.join(tail, self?.meetingVolatileTail ?? "")
                                }
                            },
                            onLiveSpeaker: { index in
                                Task { @MainActor in
                                    guard meetingSession.chunkGeneration == capturedGeneration else { return }
                                    meetingSession.noteLiveSpeaker(index)
                                }
                            }
                        )
                        await coordinator.start()
                    }
                }
                #endif

                // `WhisperBridge.transcribeAsync` invokes this completion on its private decode
                // queue, so the ENTIRE body has to hop before it touches anything on `self` —
                // `diarizerFeedTask` and `retainForPolish`'s `committedChunks.append` are both
                // main-actor state, and an unsynchronized append racing the `sorted()` in
                // `committedChunks(matching:)` corrupts the array's storage rather than merely
                // losing a write. Hopping once here also makes the `diarizerFeedTask` chain below
                // a genuine read-modify-write instead of a racy one.
                streamingTranscriber?.onChunkCompleted = { [weak self] chunk in
                    Task { @MainActor in
                        guard let self else { return }
                        // Meeting mode — route chunk to session instead of history.
                        // Prefer the live property; fall back to the capture for the tail chunk
                        // that arrives while stopInAppRecording()'s Task is still running.
                        let meetingSession = self.activeMeetingSession ?? capturedMeetingSession
                        if let meetingSession = meetingSession {
                            #if canImport(FluidAudio)
                            if let coordinator = self.meetingSpeakerCoordinator {
                                // Only `.accumulatedFinal` puts the full transcript in
                                // `chunk.text` — that is the Nemotron-final-decoder path, where
                                // one chunk arrives at `finish()` carrying the whole session.
                                //
                                // On every other feed `chunk.text` is a per-commit DELTA
                                // (~1.8 s). Feeding a delta into the coordinator's
                                // accumulated-transcript diff triggers its "the decoder rewrote
                                // its tail" branch and destroys the pending queue — which blanked
                                // the live meeting tail ~148× in a 4.5-min Hebrew session
                                // (2026-09-07). Those feeds are driven from `onPreviewTail` or
                                // `onTranscription` instead; the delta has no role here.
                                if coordinatorFeed == .accumulatedPartials,
                                   self.streamingTranscriber?.livePreviewFellBack == true {
                                    // Apple dictation never started, so its stable text — this
                                    // feed's only source — is empty. Without this the meeting
                                    // recorded `segments=0` (2026-11-05). Unattributed, but kept.
                                    guard meetingSession.chunkGeneration == capturedGeneration else { return }
                                    meetingSession.onNewChunk(text: chunk.text, start: chunk.start, end: chunk.end)
                                    return
                                }
                                if coordinatorFeed == .accumulatedFinal {
                                    let finalText = chunk.text
                                    self.enqueueCoordinatorText(coordinator) { await $0.onFinalText(finalText) }
                                }
                                // Either way, do not also send to onNewChunk — that would append
                                // the meeting text a second time.
                                return
                            }
                            #endif
                            // Reject stale chunks from a previous recording that completed
                            // before this session's startRecording() incremented chunkGeneration.
                            guard meetingSession.chunkGeneration == capturedGeneration else { return }
                            meetingSession.onNewChunk(text: chunk.text, start: chunk.start, end: chunk.end)
                            return
                        }
                        guard let id = self.currentSessionID else { return }
                        let chunkText = chunk.text
                        Task { await HistoryManager.shared.appendChunk(sessionID: id, chunkText: chunkText, totalDuration: chunk.recordedDuration) }
                        self.retainForPolish(chunk)

                        // `deterministicPolishHandlesPostProcessing` short-circuits the whole
                        // per-chunk arm: the stop path no longer drains the coordinator when arm B
                        // owns the mode, so enqueuing here would polish every chunk in isolation
                        // and throw the result away — wasted work and a `polish:` line per chunk
                        // that describes output nobody sees.
                        guard self.llmEnabled,
                              !self.deterministicPolishHandlesPostProcessing else { return }
                        let mode = AIModeManager.shared.postProcessMode
                        // Nemotron fires onChunkCompleted once with the full session text at stop time.
                        // Per-chunk LLM is redundant — full-text path runs in stopRecording() instead.
                        let chunkBackend = self.effectiveInAppBackend
                        guard mode.supportsChunkProcessing, chunkBackend != .nemotron, chunkBackend != .nemotronHebrew else { return }
                        self.chunkLLMCoordinator.enqueue(chunkText: chunkText)
                    }
                }

                // StreamingTranscriber provides live preview via onNewSegment + onTranscription
                streamingTranscriber?.start { [weak self] text in
                    Task { @MainActor in
                        guard let self else { return }
                        if self.liveTranscriptionEnabled {
                            self.liveTranscription = self.normalizeLivePreviewCase(text)
                        }
                        #if canImport(FluidAudio)
                        // `.transcriberAccumulated` (Qwen3): this string is committed chunks plus
                        // the live preview tail, which is the accumulated transcript the
                        // coordinator needs. It is not guaranteed monotonic — the tail shrinks
                        // when a chunk commits before the next preview pass lands — so every
                        // snapshot goes through the accumulator, which drops the shrinks.
                        guard coordinatorFeed == .transcriberAccumulated,
                              let coordinator = self.meetingSpeakerCoordinator,
                              let accumulated = self.meetingTranscriptAccumulator.accept(text)
                        else { return }
                        self.enqueueCoordinatorText(coordinator) { await $0.onPartial(accumulated) }
                        #endif
                    }
                }

                // Meeting mode: only deliver the live preview tail (not full accumulated text)
                // to avoid echoing already-committed chunk text in the transcript bubble.
                streamingTranscriber?.onPreviewTail = { [weak self] tail in
                    Task { @MainActor in
                        guard let self else { return }
                        #if canImport(FluidAudio)
                        // Only on `.accumulatedPartials` is this "tail" the FULL accumulated
                        // transcript — that is Nemotron, whose partial callback grows rather
                        // than slides. The coordinator diffs it, attributes the new words to a
                        // speaker, and feeds back the not-yet-attributed remainder as
                        // livePreviewText.
                        //
                        // Qwen3's tail is window-local, so it is NOT accumulated and must not
                        // come here. That feed is `.transcriberAccumulated`, wired below.
                        //
                        // `.accumulatedFinal` (Nemotron as the meeting's own decoder) needs the
                        // same feed: its partials are the only live text there is until
                        // `finish()`. Dropping them left the live transcript empty for the whole
                        // meeting. The final text is diffed against what the partials already
                        // emitted, so it still refines the tail rather than duplicating it.
                        // `.accumulatedPartials` is the built-in engine (Apple dictation): its
                        // committed words reach the coordinator through the stable-text callback
                        // wired at session start. Here only the words after them — the ones Apple
                        // may still revise — are shown, after the coordinator's pending tail.
                        if coordinatorFeed == .accumulatedPartials, self.streamingTranscriber?.livePreviewFellBack == true {
                            self.activeMeetingSession?.livePreviewText = tail
                            return
                        }
                        if coordinatorFeed == .accumulatedPartials, self.meetingSpeakerCoordinator != nil {
                            let committedCount = self.meetingSettledWordCount
                            self.meetingVolatileTail = self.meetingVolatileTracker.tail(of: tail, settled: committedCount)
                            self.activeMeetingSession?.livePreviewText = SystemLivePreviewBridge.join(self.meetingPendingTail, self.meetingVolatileTail)
                            return
                        }
                        if coordinatorFeed == .accumulatedFinal,
                           let coordinator = self.meetingSpeakerCoordinator {
                            self.enqueueCoordinatorText(coordinator) { await $0.onPartial(tail) }
                            return
                        }
                        if self.meetingSpeakerCoordinator != nil { return }
                        #endif
                        self.activeMeetingSession?.livePreviewText = tail
                    }
                }

                #if canImport(FluidAudio)
                // The diarizer buffers internally per chunk (~1.04s for the .fast preset),
                // so handing it every ~85ms capture buffer spawns ~12 Tasks/s that mostly no-op.
                // Batching to 0.25s cuts that churn ~3x, and the added clock skew is an order of
                // magnitude inside the diarizer's own ~1s finalization lag.
                var diarizerBatch: [Float] = []
                let diarizerBatchSize = 4000
                #endif

                audioRecorder?.onStreamingSamples = { [weak self] samples in
                    guard let self = self else { return }
                    // A dictation on top of the meeting owns the mic: the meeting is paused (its
                    // file skips this span too — `syncArchivePause`) and resumes after.
                    if let interlude = self.interludeTranscriber {
                        interlude.addSamples(samples)
                        return
                    }
                    // The dictation's final decode is running: hold the meeting's audio until it
                    // returns rather than decode both on one bridge at once.
                    if self.bufferMeetingSamplesIfInterludeFinishing(samples) { return }
                    // Muted, the mic arrives as silence with the call mixed in — keep it.
                    guard !self.isPaused else { return }
                    self.streamingTranscriber?.addSamples(samples)
                    // Feed the silence watcher (no-op once speech latches).
                    self.meetingSilenceWatcher.feed(samples)
                    self.feedMeetingDiarizer(samples)
                }
                meetingDiarizerFeed = { [weak self] samples in
                    guard let self else { return }
                    #if canImport(FluidAudio)
                    // Same buffers the ASR sees, so the coordinator's sample counter is an exact
                    // audio clock. Chained rather than fire-and-forget: Nemotron3Diarizer is not
                    // thread-safe and actor re-entrancy across its ANE await would interleave.
                    if let coordinator = self.meetingSpeakerCoordinator {
                        diarizerBatch.append(contentsOf: samples)
                        if diarizerBatch.count >= diarizerBatchSize {
                            let batch = diarizerBatch
                            diarizerBatch.removeAll(keepingCapacity: true)
                            self.enqueueDiarizerAudio(coordinator, batch)
                        }
                    }
                    #endif
                }

                // Resolve input route fresh at recording time. A meeting follows the call's
                // microphone rather than switching a headset into its call profile on its own.
                let route = MeetingMicrophonePolicy.route(for: audioDeviceManager.resolveInputRouteForRecording(),
                                                          processMonitor: AudioProcessMonitor())
                Logger.info("In-app recording with route: \(route)", subsystem: .audio)

                HealthManager.shared.suppressForStartup(seconds: 3)
                // `.longForm`: nobody is holding a key here. If the mic stops delivering audio
                // the recorder must keep fighting for it with backoff and device fallback
                // instead of surrendering after three attempts in nine seconds, which is what
                // cost the 2026-09-14 meeting.
                audioRecorder?.recordingDirectory = AudioLibraryPaths.meetingRecordings
                let audioURL = try await audioRecorder?.startRecording(route: route, recovery: .longForm)
                currentAudioURL = audioURL
                // The meeting names its recording from the first second, not at stop: a crash,
                // a force quit or an abandoned meeting then still has its audio.
                if let meetingID = activeMeetingSession?.meetingID,
                   let name = audioRecorder?.sessionAudioURL?.lastPathComponent {
                    Task { _ = await MeetingManager.shared.updateAudioFileName(meetingID: meetingID, fileName: name) }
                }
                captureFailure = nil
                cancelStateWatchdog()  // Startup succeeded, audio is flowing
                HealthManager.shared.recordingStarted()
                if let transcriber = streamingTranscriber { HealthManager.shared.register(transcriber) }

                // Begin crash-recoverable CoreData session and prevent Mac sleep
                acquireIdleSleepAssertion()
                streamingTranscriber?.sessionAudioURL = audioRecorder?.sessionAudioURL
                beginRecordingSession(language: selectedLanguage.rawValue, modelUsed: selectedModel.rawValue)

                // Mute AFTER engine is running and aggregate device is stable.
                // Muting during engine startup can break the AUHAL bus connection (kAudioUnitErr_NoConnection
                // / -10877), causing the engine to produce zero-filled buffers silently.
                // Skip muting in meeting mode — meeting audio must keep playing for participants to be heard.
                if muteOtherAudioDuringRecording && !isMeetingMode {
                    audioMuter?.muteSystemAudio()
                }

            } catch {
                cancelStateWatchdog()
                errorMessage = "Failed to start recording: \(error.localizedDescription)"
                streamingTranscriber = nil
                liveTranscription = ""
                state = .idle
                isInAppMode = false
                if muteOtherAudioDuringRecording {
                    audioMuter?.unmuteSystemAudio()
                }
                // The audio start failed, so a meeting started by startMeetingRecording() never
                // recorded anything. Without this it kept its session, its raised ModelWorkQueue
                // gate, its diarizer coordinator and a floating window showing LIVE — and the
                // user's eventual Stop produced "segments=0, transcript=0 chars".
                abandonMeetingMode(reason: "audio start failed: \(error.localizedDescription)")
            }
        }
    }

    /// Stop in-app recording — stores result in lastInAppTranscription, no text entry into other apps
    func stopInAppRecording() {
        // The meeting is ending while a dictation runs on top of it: deliver the dictation, and
        // hand the meeting every sample it is owed before its transcriber is stopped.
        if meetingInterlude == .listening { finishMeetingInterlude() }
        flushInterludeMeetingBacklog()
        guard case .recording = state else {
            // Capture already collapsed underneath us — `handleAudioFlowTimeout()` reset the
            // state to `.idle` while the meeting scaffolding stayed standing. Returning here is
            // what made the user's Stop a no-op 68 minutes after the 2026-09-14 failure:
            // `activeMeetingSession` was never nilled (so `awaitTailDelivery()` burned its full
            // 12 s and gave up), `isMeetingStopInFlight` stayed true (permanently blocking
            // `abandonMeetingMode`) and both queue gates stayed raised. A stop must always
            // finish the teardown; only the transcriber drain below depends on live capture.
            if isMeetingMode || isInAppMode || activeMeetingSession != nil {
                Logger.warning(
                    "stopInAppRecording() with state=\(state) — capture already ended; forcing teardown",
                    subsystem: .app
                )
                forceCaptureTeardown(
                    wasMeeting: isMeetingMode,
                    wasInApp: isInAppMode,
                    reason: "stop after capture ended"
                )
            }
            return
        }
        // A live meeting must end through MeetingSession.stopRecording() — that is what flushes the
        // tail segment, moves the audio into Meetings/, finalizes the record and starts the AI pass.
        // The menu bar's in-app Stop button renders during a meeting and used to land here directly,
        // ending the meeting as if it were a dictation. isMeetingStopInFlight distinguishes the
        // legitimate re-entry from stopMeetingRecording().
        if isMeetingMode && !isMeetingStopInFlight {
            if let session = activeMeetingSession {
                Task { await session.stopRecording() }
            }
            return
        }
        guard isInAppMode else {
            stopRecording()
            return
        }

        state = .stopping
        startStopWatchdog()

        let pendingInterlude = interludeFinishTask
        Task {
            // A dictation typed on top of this meeting finishes first. Its final decode shares
            // the model with the meeting's tail, and the meeting's stop aborts in-flight decodes
            // on that bridge — it would cut the user's dictation short.
            if let pendingInterlude { await pendingInterlude.value }
            flushInterludeMeetingBacklog()

            // Capture meeting-stop flag synchronously before any await.
            // activeMeetingSession is still set at this point — it is nilled below after
            // stopAsync() completes so the tail chunk can route to the meeting session.
            let wasMeetingStop = isMeetingStopInFlight
            isMeetingStopInFlight = false

            // Captured here, before any await: activeMeetingSession is nilled further down this
            // same Task, so the sound decision must not depend on winning that race. Widened
            // beyond wasMeetingStop because isMeetingStopInFlight is set only by
            // stopMeetingRecording(); a meeting reaching this Task by any other route is still a
            // meeting and still ends silently. Kept separate from wasMeetingStop, which also gates
            // unmuting, the history save, and the ModelWorkQueue meeting gate.
            let wasSilentRecording = wasMeetingStop || suppressesFeedbackSound

            // Deferred, not placed at the end of the Task: the watchdog bail-out below
            // (`guard case .stopping`) returns early, and a stranded gate would suspend
            // every background model load for the rest of the app session.
            //
            // One ordered Task, not two: the gate must be DOWN before the release job is
            // submitted. As two independent Tasks the submission could win the race, land on a
            // still-raised gate, and — before the queue was reordered to wait on the gate ahead
            // of the slot — park there holding the only execution slot, wedging every job behind
            // it (transcript polish, overview, RAG index) for the rest of the session.
            defer {
                if wasMeetingStop {
                    Task { @MainActor in
                        await ModelWorkQueue.shared.setMeetingActive(false)
                        MeetingJobQueue.shared.resumeAfterRecording()
                        #if canImport(FluidAudio)
                        self.releaseMeetingASRBridge()
                        #endif
                    }
                }
            }

            await audioRecorder?.stopRecording()

            // Meeting mode never muted audio, so nothing to unmute.
            if muteOtherAudioDuringRecording && !wasMeetingStop {
                audioMuter?.unmuteSystemAudio()
            }

            if !wasSilentRecording {
                soundPlayer?.playStopSound()
            }

            var finalText = ""
            var savedRecordId: UUID?
            if let transcriber = streamingTranscriber {
                // WhisperKit's final decoder already receives Prompt Words. Running
                // fuzzy dictionary correction afterward can corrupt ordinary phrases
                // (for example "And it" → "audit" and "so far" → "SOAR").
                let skipCorrections = llmEnabled ||
                    (loadedBackendType ?? selectedBackendType) == .whisperKit
                let stopTask = Task.detached(priority: .userInitiated) { [weak transcriber] in
                    await transcriber?.stopAsync(skipCorrections: skipCorrections) ?? ""
                }
                finalText = await withTimeoutResult(
                    seconds: Self.stopCeilingSeconds(forRecordedDuration: transcriber.recordedDuration)
                ) {
                    await stopTask.value
                } ?? ""

                if !finalText.isEmpty && !wasMeetingStop {
                    savedRecordId = saveRecordingFromTranscriber(transcriber, transcription: finalText)
                }
            }
            // Discard the in-progress CoreData session — saveRecordingFromTranscriber wrote the clean final record
            discardCurrentSession()
            streamingTranscriber = nil

            #if canImport(FluidAudio)
            // Drain the diarizer and commit any still-unattributed text BEFORE the session
            // reference goes away — finish() emits through the callbacks captured above.
            if let coordinator = meetingSpeakerCoordinator {
                await drainCoordinatorChains()
                await coordinator.finish()
                meetingSpeakerCoordinator = nil
                activeMeetingSession?.coordinatorOwnsTail = false
                // Let the callbacks' MainActor hops land before activeMeetingSession is nilled.
                await Task.yield()
            }
            #endif

            // Tail transcription has now been delivered via onChunkCompleted — safe to nil meeting session.
            if wasMeetingStop {
                meetingCallAudio.stop()   // already stopped by stopMeetingRecording; idempotent
                activeMeetingSession = nil
            }

            // Bail out if watchdog already forced idle
            guard case .stopping = state else { return }

            if !finalText.isEmpty && !wasMeetingStop {
                // Per-chunk path: drain coordinator (tail already queued via onChunkCompleted).
                // Transformative modes or no chunks collected → existing full-text path.
                let mode = AIModeManager.shared.postProcessMode
                let processedText: String
                if llmEnabled && mode.supportsChunkProcessing && chunkLLMCoordinator.hasChunks
                    && !deterministicPolishHandlesPostProcessing {
                    processedText = await chunkLLMCoordinator.drain()
                } else {
                    let listFormatted = await applyListFormatting(finalText)
                    processedText = await applyLLMPostProcessingSegmented(listFormatted)
                }
                lastInAppTranscription = processedText

                // Save AI enhancement if text was modified by post-processing
                if processedText != finalText, let recordId = savedRecordId {
                    // Name the arm that actually produced the change. "List Format" was the only
                    // non-LLM producer when this was written; arm B is now a second one, and
                    // attributing its output to list formatting makes the history lie about which
                    // path a result came from.
                    let modeName: String
                    if deterministicPolishHandlesPostProcessing {
                        modeName = "Fast Polish"
                    } else {
                        modeName = llmEnabled ? AIModeManager.shared.postProcessMode.name : "List Format"
                    }
                    Task { [historySave = historySaveTask] in
                        // Wait for the insert before updating the row it updates.
                        //
                        // `saveRecordingFromTranscriber` persists inside a detached Task and
                        // returns the id immediately, so this update used to race it.
                        // `updateAIEnhancementById` throws `recordNotFound` when it loses, and the
                        // `try?` here swallowed it: the polished text was dropped, the row kept the
                        // raw transcript, and the wand icon that means "this was post-processed"
                        // never appeared. Silently — a lost enhancement and an unenhanced
                        // recording are the same UI.
                        await historySave?.value
                        do {
                            try await HistoryManager.shared.updateAIEnhancementById(recordId, aiText: processedText, modeName: modeName)
                        } catch {
                            Logger.error("Failed to attach \(modeName) output to history: \(error)",
                                         subsystem: .app)
                        }
                    }
                } else {
                    Logger.debug("post-process no-op: text unchanged after \(deterministicPolishHandlesPostProcessing ? "Fast Polish" : llmEnabled ? "LLM" : "list format")",
                                 subsystem: .transcription)
                }
            }

            cancelStateWatchdog()
            state = .idle
            HealthManager.shared.recordingStopped()
            isInAppMode = false
            liveTranscription = ""
            // Clear meeting suppression only after state is idle so the HUD never appears
            // during the .stopping/.transcribing transient states.
            if wasMeetingStop {
                meetingWindowIsVisible = false
            }
        }
    }

    // MARK: - State Transitions

    func startRecording() {
        guard allowCaptureDuringAudioSetup() else { return }
        // No dictation on top of a meeting. `state == .idle` below already swallows this while a
        // meeting is capturing, but not while one is stopping or between its internal state hops,
        // and a dictation started there would seize the recorder out from under the meeting.
        if isMeetingMode {
            // A dictation on top of a live meeting pauses the meeting and resumes it after —
            // the shortcut is never just swallowed. See `beginMeetingInterlude()`.
            if case .recording = state, !isMeetingStopInFlight {
                beginMeetingInterlude()
            } else {
                // The meeting is saving its last seconds and still holds the recorder. Start the
                // moment it lets go instead of dropping the press.
                dictationPendingAfterMeetingStop = true
                meetingInterlude = .waitingForMeetingStop
                Logger.info("Dictation requested while a meeting stops — starting when it finishes", subsystem: .app)
            }
            return
        }

        // Show loading indicator if model isn't ready (works even during download)
        #if canImport(FluidAudio)
        let nemotronReady = (selectedBackendType == .nemotron && nemotronBridgeInstance != nil)
            || (selectedBackendType == .nemotronHebrew && nemotronHebrewBridgeInstance != nil)
        #else
        let nemotronReady = false
        #endif
        // The built-in engine covers dictation while the user's engine is still downloading or
        // loading: Apple's text becomes the final text, so the app works from the first launch.
        let builtinCovers = whisperBridge == nil && !nemotronReady && builtinEngineCanStreamSession
        guard whisperBridge != nil || nemotronReady || builtinCovers else {
            showModelLoadingToast = true
            // Safety timeout — dismiss if model never loads (e.g., no model downloaded)
            DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) { [weak self] in
                self?.showModelLoadingToast = false
            }
            Logger.warning("Cannot start recording - model not pre-loaded", subsystem: .app)
            // Kick a reload when the model is cached but the bridge was torn down (e.g., by
            // `releaseMeetingASRBridge`). Without this the user gets the toast on every Fn press
            // until the meeting finalization completes and a reload happens to be triggered.
            // `preloadModel()` is idempotent — it no-ops when a load task is already in flight.
            if isModelLoaded == false && !isModelBusy {
                if isSelectedEngineDownloaded {
                    preloadModel()
                } else if !isSelectedEngineDownloading && selectedEngineDownloadFailure == nil,
                          let asset = selectedEngineAsset {
                    // Nothing on disk and nothing fetching (e.g. onboarding was skipped). Pressing
                    // the shortcut is not consent to a multi-hundred-MB download: ask, naming the
                    // size, unless the user already agreed to this model. A failed download is not
                    // retried behind their back — the HUD says it failed.
                    if ModelDownloadConsent.hasConsent(for: asset) || ModelDownloadPrompt.confirm(asset) {
                        startDownload(asset)
                    }
                }
            }
            return
        }

        // Block mic recording while file transcription is using the shared model
        guard !fileTranscriptionManager.isTranscribing else {
            showFileTranscribingToast = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                self?.showFileTranscribingToast = false
            }
            Logger.info("Recording blocked — file transcription in progress", subsystem: .app)
            return
        }

        guard state == .idle else { return }

        #if !APP_STORE
        // Recheck accessibility status before recording (event-based check)
        PermissionManager.shared.recheckAccessibilityIfNeeded()
        #endif

        // Dismiss transcription picker if visible
        if TranscriptionPickerState.shared.isVisible {
            TranscriptionPickerState.shared.dismiss()
        }

        let bridge: TranscriptionBackend = inAppTranscriptionBridge ?? NullTranscriptionBackend()

        // Capture the frontmost app BEFORE our overlay steals focus
        textInjector?.captureTargetApp()
        // Resolve the writing style here, for the same reason: by the time the text is polished
        // and injected, the frontmost app is us.
        currentStyleProfile = perAppStyleEnabled
            ? AppStyleProfile.profile(forBundleID: textInjector?.targetBundleID)
            : .unknown
        if let frontApp = NSWorkspace.shared.frontmostApplication,
           frontApp.bundleIdentifier != Bundle.main.bundleIdentifier {
            lastTargetAppName = frontApp.localizedName
            lastTargetAppBundleID = frontApp.bundleIdentifier
            targetAppIcon = frontApp.icon
            // Snapshot the icon off the critical path so the recording-start latency is unaffected.
            if let bundleID = frontApp.bundleIdentifier, let icon = frontApp.icon {
                let iconCopy = icon
                Task.detached(priority: .utility) {
                    AppIconSnapshotStore.store(iconCopy, bundleID: bundleID)
                }
            }
        } else {
            lastTargetAppName = nil
            lastTargetAppBundleID = nil
            targetAppIcon = nil
        }

        // INSTANT: Set state immediately so overlay appears right away
        let recordingStart = Date()
        state = .recording(startTime: recordingStart)
        PermissionManager.shared.pausePolling()  // Permissions don't change mid-recording
        liveTranscription = ""
        livePreviewProtectedCasingWords = nil
        chunkLLMCoordinator.reset()  // Clear any leftover state from previous recording
        recordingSessionID = UUID()
        committedChunks = []
        isOutputAudioMuted = muteOtherAudioDuringRecording  // Initialize runtime toggle from setting
        lastAmplitudeUpdateTime = nil  // Reset audio-progress watchdog
        lastNonSilentAmplitudeTime = nil
        hasTriggeredSilentAudioDump = false
        startStartupWatchdog()  // cancelled when audio starts; waits on the recorder, not the clock
        // Hold back background model work for the whole dictation, decode and paste included.
        raiseDictationModelGate()

        // Play feedback sound first (user hears it)
        soundPlayer?.playStartSound()

        // Start recording immediately
        Task { [weak self] in
            // Weak at the top so the nested `[weak self]` callbacks below are not undercut by an
            // implicit strong capture; the body itself runs with a strong `self`.
            guard let self else { return }
            do {
                // Create streaming transcriber with pre-loaded bridge, optional VAD, and language.
                // Nemotron path: pass NullTranscriptionBackend + nemotronBridge (VAD chunking bypassed).
                #if canImport(WhisperKit)
                // Reset gate before StreamingTranscriber is created — synchronous, no race
                if let wkBridge = bridge as? WhisperKitBridge {
                    wkBridge.beginSession()
                }
                #endif

                #if canImport(FluidAudio)
                let nemotron: (any AnyObject)? = {
                    if builtinCovers { return self.systemLivePreviewInstance }
                    if self.selectedBackendType == .nemotron { return self.nemotronBridgeInstance as AnyObject? }
                    if self.selectedBackendType == .nemotronHebrew { return self.nemotronHebrewBridgeInstance as AnyObject? }
                    // Preview-only: the built-in engine (Apple dictation) drives live text and the
                    // selected engine produces the final transcript.
                    if self.builtinEngineDrivesLiveText(for: self.selectedBackendType) { return self.systemLivePreviewInstance }
                    return nil
                }()
                // When covering, the built-in engine is the final decoder (bridge is the null backend).
                let nemotronPreviewOnlyDictation = !builtinCovers && selectedBackendType != .nemotron && selectedBackendType != .nemotronHebrew && nemotron != nil
                #else
                let nemotron: AnyObject? = nil
                #endif
                if builtinCovers {
                    Logger.info("Dictation: \(selectedBackendType.displayName) not loaded yet — Apple dictation produces the text", subsystem: .transcription)
                }
                // See the matching comment at the in-app transcriber creation above.
                let startLanguage = routingConfig.singleLanguageStartLanguage ?? selectedLanguage
                streamingTranscriber = StreamingTranscriber(backend: bridge, vad: sileroVAD, language: startLanguage, initialPrompt: promptWordsString, fillerWordRemovalEnabled: fillerWordRemovalEnabled, modelPool: modelPool, languageRouter: routingConfig.isRoutingEnabled ? LanguageRouter(allowed: routingConfig.allowedLanguages, primary: routingConfig.primaryLanguage) : nil, modelRouter: routingConfig.isRoutingEnabled ? ModelRouter(languageModelMap: buildLanguageModelMap(), fallbackProfile: buildFallbackProfile()) : nil, previewBridge: livePreviewBridge(for: bridge), nemotronBridge: nemotron, nemotronPreviewOnly: nemotronPreviewOnlyDictation, eagerStreamOverride: pauseCutDictation(previewOnly: nemotronPreviewOnlyDictation))

                // Wire language detection → UI update
                streamingTranscriber?.onLanguageDetected = { [weak self] lang in
                    self?.activeRouteInfo = "Detected: \(lang.displayName)"
                    self?.isLiveTranscriptionRTL = lang.isRTL
                }
                streamingTranscriber?.onLanguageForcingUnavailable = { [weak self] lang in
                    self?.reportLanguageForcingUnavailable(lang)
                }
                streamingTranscriber?.onLivePreviewUnavailable = { [weak self] lang in
                    self?.handleLivePreviewUnavailable(lang)
                }
                // Re-verify Apple's install state every session: a language removed in System
                // Settings since launch is then reinstalled rather than silently missing.
                refreshSystemLanguages(installMissing: true)
                // A language of the user's that Apple has no assets for yet: say so and install it.
                if let missing = builtinEngineLanguages.first(where: { Self.isMissing(self.systemLanguageStatuses[$0]) }) {
                    handleLivePreviewUnavailable(missing)
                }

                // Wire incremental CoreData persistence for crash recovery
                // and per-chunk LLM correction (runs during audio collection windows).
                streamingTranscriber?.onChunkCompleted = { [weak self] chunk in
                    // Fires on `WhisperBridge`'s decode queue — hop before touching `self`.
                    // See the matching comment on the other `onChunkCompleted` assignment.
                    Task { @MainActor in
                        guard let self else { return }
                        // Meeting mode — route chunk to session instead of history
                        if let meetingSession = self.activeMeetingSession {
                            meetingSession.onNewChunk(text: chunk.text, start: chunk.start, end: chunk.end)
                            return
                        }
                        guard let id = self.currentSessionID else { return }
                        let chunkText = chunk.text
                        Task { await HistoryManager.shared.appendChunk(sessionID: id, chunkText: chunkText, totalDuration: chunk.recordedDuration) }
                        self.retainForPolish(chunk)

                        // `deterministicPolishHandlesPostProcessing` short-circuits the whole
                        // per-chunk arm: the stop path no longer drains the coordinator when arm B
                        // owns the mode, so enqueuing here would polish every chunk in isolation
                        // and throw the result away — wasted work and a `polish:` line per chunk
                        // that describes output nobody sees.
                        guard self.llmEnabled,
                              !self.deterministicPolishHandlesPostProcessing else { return }
                        let mode = AIModeManager.shared.postProcessMode
                        // Nemotron (and the built-in engine when it covers) fires onChunkCompleted once
                        // with the full session text at stop time. Per-chunk LLM is redundant —
                        // full-text path runs in stopRecording() instead.
                        guard mode.supportsChunkProcessing, !builtinCovers, self.selectedBackendType != .nemotron, self.selectedBackendType != .nemotronHebrew else { return }
                        self.chunkLLMCoordinator.enqueue(chunkText: chunkText)
                    }
                }

                streamingTranscriber?.start { [weak self] text in
                    Task { @MainActor in
                        if self?.liveTranscriptionEnabled == true {
                            self?.liveTranscription = self?.normalizeLivePreviewCase(text) ?? text
                        }
                    }
                }

                // Meeting mode: only deliver the live preview tail (not full accumulated text)
                streamingTranscriber?.onPreviewTail = { [weak self] tail in
                    Task { @MainActor in
                        self?.activeMeetingSession?.livePreviewText = tail
                    }
                }

                Logger.info("Streaming transcriber initialized (VAD: \(sileroVAD != nil ? "enabled" : "disabled"))", subsystem: .transcription)

                audioRecorder?.onStreamingSamples = { [weak self] samples in
                    guard let self = self, !self.isMicMuted, !self.isPaused else { return }
                    self.streamingTranscriber?.addSamples(samples)
                    // Feed the silence watcher (no-op once speech latches).
                    self.meetingSilenceWatcher.feed(samples)
                }

                // Guard: if stopRecording() was called before we got here, bail out
                guard case .recording = state else {
                    Logger.debug("startRecording Task: state changed before audio start, aborting", subsystem: .app)
                    streamingTranscriber = nil
                    liveTranscription = ""
                    return
                }

                // Resolve input route fresh at recording time — no cached device IDs
                let route = audioDeviceManager.resolveInputRouteForRecording()
                Logger.info("Recording with route: \(route)", subsystem: .audio)

                HealthManager.shared.suppressForStartup(seconds: 3)
                // Dictation: `.dictation` keeps the short leash — the user is holding a key and
                // can simply release and retry, so a long silent retry loop would be worse than
                // a fast failure.
                audioRecorder?.recordingDirectory = nil
                let audioURL = try await audioRecorder?.startRecording(route: route, recovery: .dictation)
                if let failure = captureFailure, errorMessage == failure.message { errorMessage = nil }
                captureFailure = nil
                currentAudioURL = audioURL
                cancelStateWatchdog()  // Startup succeeded, audio is flowing
                HealthManager.shared.recordingStarted()
                if let transcriber = streamingTranscriber { HealthManager.shared.register(transcriber) }

                // Begin crash-recoverable CoreData session and prevent Mac sleep
                acquireIdleSleepAssertion()
                streamingTranscriber?.sessionAudioURL = audioRecorder?.sessionAudioURL
                beginRecordingSession(language: selectedLanguage.rawValue, modelUsed: selectedModel.rawValue)

                // Mute AFTER engine is running and aggregate device is stable.
                // Muting during engine startup can break the AUHAL bus connection (kAudioUnitErr_NoConnection
                // / -10877), causing the engine to produce zero-filled buffers silently.
                muteOtherAudioWhenInputLive()

                // Guard: if stopRecording() was called while audio was starting, stop the recorder
                guard case .recording = state else {
                    Logger.debug("startRecording Task: state changed during audio start, cleaning up", subsystem: .app)
                    await audioRecorder?.stopRecording()
                    streamingTranscriber = nil
                    liveTranscription = ""
                    if muteOtherAudioDuringRecording {
                        audioMuter?.unmuteSystemAudio()
                    }
                    return
                }

            } catch {
                // Only handle the error if THIS recording is still the active one.
                // A stale Task (from a timed-out queryInputNodeFormat) can arrive after
                // a new recording has already started — setting state = .idle would kill it.
                guard case .recording(let startTime) = state, startTime == recordingStart else {
                    Logger.debug("Stale startRecording error ignored (state already changed): \(error.localizedDescription)", subsystem: .app)
                    return
                }
                cancelStateWatchdog()
                Logger.error("Failed to start recording: \(error.localizedDescription)", subsystem: .app)
                streamingTranscriber = nil
                liveTranscription = ""
                state = .idle
                // This dictation never produced audio, so no stop path will run and nothing else
                // will release the gate raised above.
                lowerDictationModelGate(reason: "audio start failed")
                // Silent reset — no error message. Next Fn press starts fresh.
                if muteOtherAudioDuringRecording {
                    audioMuter?.unmuteSystemAudio()
                }
            }
        }
    }

    /// Called when the audio engine exhausts all recovery attempts.
    ///
    /// This used to reset `state` to `.idle` and stop there. On 2026-09-14 that left a live
    /// meeting fully intact behind an idle AppState: `activeMeetingSession` still set,
    /// `isInAppMode` still true, the silence watcher still running, the Island still rendering
    /// a running timer — and, worst of all, `ModelWorkQueue.meetingActive` and
    /// `MeetingJobQueue.isSuspended` still raised. Nothing lowered them for the remaining
    /// 68 minutes of the process, so every background model job and every meeting AI job was
    /// blocked until quit. The user's Stop, when it finally came, hit
    /// `stopInAppRecording()`'s state guard and did nothing at all.
    ///
    /// A capture failure must therefore unwind the *whole* recording, not just the HUD.
    func handleAudioFlowTimeout(diagnosis: InputHealthVerdict = .healthy) {
        #if DEBUG
        StuckStateDumper.dump(reason: "Audio recovery exhausted (\(diagnosis.logCode)) — engine rebuilt \(audioRecorder?.debugRecoveryAttemptCount ?? 0) times, all produced silent/no audio")
        #endif
        Logger.error("Audio flow timeout — \(diagnosis.logCode); tearing down capture", subsystem: .audio)

        // A meeting that already captured something ends the normal way. Abandoning it kept the
        // cards but skipped everything after: no refine, no polish, no overview, and the audio
        // never moved to the meeting (2026-11-09: a 65-minute interview, lid closed at the end,
        // the microphone did not come back and the meeting was "abandoned"). The recorder has
        // already closed the file; the stop flushes the tail and queues the meeting's processing.
        if isMeetingMode, !isMeetingStopInFlight, case .recording = state,
           let session = activeMeetingSession, session.isRecording, session.hasCapturedContent {
            Logger.warning("Audio flow timeout in a meeting with \(session.segments.count) card(s) — ending it normally so it is saved and processed",
                           subsystem: .app)
            reportCaptureFailure(diagnosis)
            Task { await session.stopRecording() }
            return
        }

        let wasMeeting = isMeetingMode
        let wasInApp = isInAppMode

        cancelStateWatchdog()
        streamingTranscriber = nil
        liveTranscription = ""
        state = .idle
        reportCaptureFailure(diagnosis)
        if muteOtherAudioDuringRecording {
            audioMuter?.unmuteSystemAudio()
        }
        isOutputAudioMuted = false

        forceCaptureTeardown(
            wasMeeting: wasMeeting,
            wasInApp: wasInApp,
            reason: "capture failed: \(diagnosis.logCode)"
        )
    }

    /// Unwinds meeting / in-app recording scaffolding that has outlived its capture.
    ///
    /// Shared by `handleAudioFlowTimeout()` and by `stopInAppRecording()`'s
    /// capture-already-collapsed branch, because both have to undo exactly the same things and
    /// the bug was one of them undoing none of them.
    private func forceCaptureTeardown(wasMeeting: Bool, wasInApp: Bool, reason: String) {
        if wasMeeting {
            // Clear the in-flight flag FIRST. `abandonMeetingMode` opens with
            // `guard !isMeetingStopInFlight` — a stop that raced this failure would otherwise
            // leave the flag stranded true and permanently block every future teardown,
            // which is precisely how the gates got stuck.
            isMeetingStopInFlight = false
            // Single source of truth for meeting teardown: closes the live window, abandons the
            // session, lowers ModelWorkQueue's gate, resumes MeetingJobQueue, releases the
            // diarizer and nils activeMeetingSession.
            abandonMeetingMode(reason: reason)
        }

        if wasInApp || wasMeeting {
            isInAppMode = false
            meetingSilenceWatcher.stop()
            showSilentMeetingToast = false
        }

        // Belt and braces: whatever route we took above, no session is active now, so no gate
        // may remain raised. This is the check that would have saved the app on 2026-09-14.
        lowerStrandedRecordingGates(reason: reason)
    }

    /// Lowers the two global recording gates if they are still up while no meeting is active.
    ///
    /// Both gates are process-wide and were, until this, raised and lowered by exactly one code
    /// path each. Any path that skipped the lowering bricked all background model work and all
    /// meeting AI jobs for the rest of the process with no way back short of quitting.
    /// They are now treated as recoverable state, not as an invariant we hope holds.
    func lowerStrandedRecordingGates(reason: String) {
        guard activeMeetingSession == nil else { return }
        Task { await ModelWorkQueue.shared.clearStrandedMeetingGate(reason: reason) }
        MeetingJobQueue.shared.clearStrandedSuspension(reason: reason)
        // The dictation gate is the third process-wide gate and fails the same way. Only clear it
        // when no dictation is genuinely in flight: `.recording` and `.stopping` are the two
        // states that legitimately hold it, and a meeting teardown can land while an unrelated
        // dictation is mid-decode.
        switch state {
        case .recording, .stopping:
            break
        default:
            ForegroundGate.shared.end("dictation")
            Task { await ModelWorkQueue.shared.clearStrandedDictationGate(reason: reason) }
            MeetingJobQueue.shared.clearStrandedDictationSuspension(reason: reason)
        }
    }

    // MARK: - Dictation model-work gate

    /// Raises `ModelWorkQueue`'s dictation gate for the duration of one dictation.
    ///
    /// Background model work — meeting transcript polish, overview generation, RAG indexing —
    /// shares the Metal allocator with the dictation decode and nothing used to keep them apart.
    /// On 2026-10-01 a 33 s meeting overview map-reduce overlapped a tail decode and stretched it
    /// from ~800 ms to 10,933 ms, past the stop ceiling, so the user was pasted the live preview
    /// instead of the final text. See the `ModelWorkQueue` header for the full measurement.
    private func raiseDictationModelGate() {
        // Synchronous, in the same turn as the key press: background generations and decodes
        // poll this between tokens/windows and pause in place. The queue gate below is an actor
        // hop away and only holds back jobs that have not started.
        ForegroundGate.shared.begin("dictation")
        Task { await ModelWorkQueue.shared.setDictationActive(true) }
        // Pause the meeting post-processing pipeline too. The running pipeline parks itself at
        // `waitWhileDictationActive` calls; no task cancel is needed.
        MeetingJobQueue.shared.suspendForDictation()
    }

    /// Lowers the dictation gate. Must run on every exit from a dictation — the normal stop, the
    /// cancel, the stop watchdog's force-idle and a failed audio start — because a gate left up
    /// suspends all background model work for the rest of the process.
    private func lowerDictationModelGate(reason: String) {
        Logger.debug("Lowering the dictation model-work gate (\(reason))", subsystem: .app)
        ForegroundGate.shared.end("dictation")
        Task { await ModelWorkQueue.shared.setDictationActive(false) }
        MeetingJobQueue.shared.resumeAfterDictation()
    }

    /// Releases a meeting session that `stopInAppRecording()` left attached.
    ///
    /// Called by `MeetingSession.awaitTailDelivery()` when its 12 s ceiling expires, which can
    /// only happen if the stop path bailed out before nilling `activeMeetingSession`. Clearing
    /// `isMeetingStopInFlight` first is essential — it is the guard that makes
    /// `abandonMeetingMode` a no-op, so leaving it set here would reproduce exactly the deadlock
    /// this method exists to break. Identity-checked so a session that has already been
    /// replaced by a newer recording cannot tear the new one down.
    func forceReleaseStrandedMeetingSession(_ session: MeetingSession, reason: String) {
        guard activeMeetingSession === session else { return }
        Logger.warning("Force-releasing stranded meeting session (\(reason))", subsystem: .app)
        isMeetingStopInFlight = false
        abandonMeetingMode(reason: reason)
        isInAppMode = false
        meetingSilenceWatcher.stop()
        showSilentMeetingToast = false
        lowerStrandedRecordingGates(reason: reason)
    }

    func stopRecording() {
        // This is the dictation stop path: it writes a TranscriptionEntity and injects the text
        // into the focused app. A meeting or in-app recording must never end through it.
        //
        // GlobalKeyListener tracks its own `recordingInProgress` independently of AppState.state,
        // so a stray Fn press during a meeting is swallowed by startRecording()'s `state == .idle`
        // guard while the matching release still lands here with state == .recording. That saved
        // the whole meeting into transcription history and typed the transcript into whatever app
        // happened to be focused.
        if meetingInterlude == .listening {
            finishMeetingInterlude()
            return
        }
        if meetingInterlude == .waitingForMeetingStop || dictationPendingAfterMeetingStop {
            // Released before the meeting finished saving: nothing was recorded, nothing to type.
            dictationPendingAfterMeetingStop = false
            if meetingInterlude == .waitingForMeetingStop { meetingInterlude = nil }
            if !isMeetingMode { return }
        }
        if isMeetingMode {
            Logger.info("stopRecording() ignored — a meeting recording is active", subsystem: .app)
            return
        }
        if isInAppMode {
            Logger.info("stopRecording() routed to the in-app path — isInAppMode is set", subsystem: .app)
            stopInAppRecording()
            return
        }

        guard case .recording = state else {
            Logger.warning("stopRecording() called but state is \(state), ignoring", subsystem: .app)
            return
        }

        state = .stopping

        startStopWatchdog()

        Task {
            // The dictation gate stays up until the text is in the user's app, not merely until
            // the decode returns: dictionary correction, LLM post-processing and the paste all
            // run below and all lose if a background job takes the GPU underneath them. A `defer`
            // rather than a call per exit, because this Task has six of them — the watchdog
            // bail-out, the force-idle repair, the empty-text branch and the normal path — and
            // the gate being process-wide makes one missed exit a session-long outage of all
            // background model work.
            defer { lowerDictationModelGate(reason: "dictation stop path finished") }

            let transcriber = streamingTranscriber
            let stopPreparation = Task.detached(priority: .userInitiated) { [weak transcriber] in
                await transcriber?.prepareForStopAsync()
            }
            await audioRecorder?.stopRecording()
            await stopPreparation.value

            // No separate live preview engine to stop — StreamingTranscriber handles everything

            // Unmute other audio sources now that recording is done
            if muteOtherAudioDuringRecording {
                audioMuter?.unmuteSystemAudio()
            }

            // Play stop sound AFTER unmuting (so user hears it)
            soundPlayer?.playStopSound()

            // Bail out if watchdog already forced idle
            guard case .stopping = state else {
                streamingTranscriber = nil
                return
            }

            // Get final transcription. The ceiling scales with the recording — see
            // `stopCeilingSeconds(forRecordedDuration:)`.
            var finalText = ""
            if let transcriber {
                // WhisperKit's final decoder already receives Prompt Words; avoid a
                // second fuzzy pass that can rewrite valid ordinary-language phrases.
                let skipCorrections = llmEnabled ||
                    (loadedBackendType ?? selectedBackendType) == .whisperKit
                // Run stopAsync() off the main actor so main thread stays free during tail transcription.
                let stopTask = Task.detached(priority: .userInitiated) { [weak transcriber] in
                    await transcriber?.stopAsync(skipCorrections: skipCorrections) ?? ""
                }
                finalText = await withTimeoutResult(
                    seconds: Self.stopCeilingSeconds(forRecordedDuration: transcriber.recordedDuration)
                ) {
                    await stopTask.value
                } ?? ""

                // Fallback: if final pass timed out, use the live streaming result. Say so
                // loudly — this means a complete decode was abandoned and the user is getting
                // the preview instead, which `fallback=true` alone did not make obvious.
                if finalText.isEmpty {
                    // Cancel the decode we just gave up on. `withTimeoutResult` is a
                    // `withTaskGroup` race, and `group.cancelAll()` cancels the group's own
                    // children — `stopTask` is created out here, so the group never touched it.
                    // The abandoned decode therefore kept running and kept holding the GPU, which
                    // is what turned the 2026-10-01 contention case from slow into 10.9s slow:
                    // the fallback's own dictionary pass and the following LLM post-processing
                    // were competing with a decode whose result nobody would ever read.
                    stopTask.cancel()
                    Logger.warning(
                        "Stop transcription produced nothing within \(String(format: "%.0f", Self.stopCeilingSeconds(forRecordedDuration: transcriber.recordedDuration)))s — cancelling the abandoned decode and falling back to the live preview",
                        subsystem: .app
                    )
                    let streamingResult = transcriber.currentTranscription
                    if !streamingResult.isEmpty {
                        // Off the main thread. `applyDictionary` is a synchronous method on a
                        // `@MainActor` class, so calling it from this `@MainActor` Task ran the
                        // whole fuzzy correction pass on thread 0 — measured at 2177 ms for a 15k
                        // character transcript, freezing the UI immediately before the paste. The
                        // normal path never had this problem because `stopAsync` hops to
                        // `DispatchQueue.global` first (StreamingTranscriber.swift:~3692); this
                        // branch simply never got the same treatment.
                        finalText = await Self.applyDictionaryOffMainThread(transcriber, to: streamingResult)
                        if fillerWordRemovalEnabled {
                            finalText = FillerWordFilter.removeFillers(from: finalText)
                        }
                        Logger.event(.asrDone, .transcription, ["chars": .int(finalText.count), "fallback": .bool(true)])
                    } else {
                        Logger.event(.asrFail, .transcription, ["reason": .string("timeout_empty")], level: .warning)
                    }
                } else {
                    Logger.step(.asrDone, .transcription, ["chars": .int(finalText.count), "text": .string(Logger.redact(finalText))])
                }
            }
            // Discard the in-progress CoreData session — saveRecordingFromTranscriber writes the clean final record
            discardCurrentSession()
            streamingTranscriber = nil

            // The watchdog may have force-idled while we were transcribing. This used to simply
            // return, discarding both this result (the complete one — 1064 chars against the
            // watchdog's 541 on 2026-09-16) and, fatally, `saveRecordingFromTranscriber`, the
            // only code that writes a permanent audio archive. Repair the row it left instead.
            guard case .stopping = state else {
                await repairForceIdledSession(finalText: finalText, transcriber: transcriber)
                return
            }
            forceIdledSession = nil

            if !finalText.isEmpty {
                // Archive the audio alongside the text — only when there are actual words.
                // Audio is always kept now; retention (AudioRetentionService) is the answer
                // to disk usage, not a switch that stops recordings from being saved.
                var savedRecordId: UUID?
                if let transcriber {
                    savedRecordId = saveRecordingFromTranscriber(transcriber, transcription: finalText)
                }

                // Per-chunk path: drain coordinator (tail already queued via onChunkCompleted).
                // Transformative modes or no chunks collected → existing full-text path.
                let mode = AIModeManager.shared.postProcessMode
                let processedText: String
                if llmEnabled && mode.supportsChunkProcessing && chunkLLMCoordinator.hasChunks
                    && !deterministicPolishHandlesPostProcessing {
                    processedText = await chunkLLMCoordinator.drain()
                } else {
                    let listFormatted = await applyListFormatting(finalText)
                    processedText = await applyLLMPostProcessingSegmented(listFormatted)
                }
                let textToInsert = appendTrailingSpace ? processedText + " " : processedText

                // Save AI enhancement if text was modified by post-processing
                if processedText != finalText, let recordId = savedRecordId {
                    // Name the arm that actually produced the change. "List Format" was the only
                    // non-LLM producer when this was written; arm B is now a second one, and
                    // attributing its output to list formatting makes the history lie about which
                    // path a result came from.
                    let modeName: String
                    if deterministicPolishHandlesPostProcessing {
                        modeName = "Fast Polish"
                    } else {
                        modeName = llmEnabled ? AIModeManager.shared.postProcessMode.name : "List Format"
                    }
                    Task { [historySave = historySaveTask] in
                        // Wait for the insert before updating the row it updates.
                        //
                        // `saveRecordingFromTranscriber` persists inside a detached Task and
                        // returns the id immediately, so this update used to race it.
                        // `updateAIEnhancementById` throws `recordNotFound` when it loses, and the
                        // `try?` here swallowed it: the polished text was dropped, the row kept the
                        // raw transcript, and the wand icon that means "this was post-processed"
                        // never appeared. Silently — a lost enhancement and an unenhanced
                        // recording are the same UI.
                        await historySave?.value
                        do {
                            try await HistoryManager.shared.updateAIEnhancementById(recordId, aiText: processedText, modeName: modeName)
                        } catch {
                            Logger.error("Failed to attach \(modeName) output to history: \(error)",
                                         subsystem: .app)
                        }
                    }
                } else {
                    Logger.debug("post-process no-op: text unchanged after \(deterministicPolishHandlesPostProcessing ? "Fast Polish" : llmEnabled ? "LLM" : "list format")",
                                 subsystem: .transcription)
                }

                Logger.step(.asrDone, .transcription, ["chars": .int(textToInsert.count), "text": .string(Logger.redact(textToInsert))])
                cancelStateWatchdog()
                state = .inserting(text: textToInsert)
                await insertText(textToInsert)
            } else {
                Logger.debug("No speech detected in recording", subsystem: .app)
                cancelStateWatchdog()
                state = .idle
            }
        }
    }

    /// Carries a non-`Sendable` transcriber across the hop to the global queue. The same
    /// unchecked hand-off `StreamingTranscriber.stopAsync` already performs with `self`, made
    /// explicit here rather than left to a capture.
    private nonisolated struct UncheckedTransfer<T>: @unchecked Sendable {
        let value: T
        init(_ value: T) { self.value = value }
    }

    /// Runs the dictionary pass on a global queue instead of the main thread.
    ///
    /// `Task.detached` would not do it. Under `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` plus
    /// `SWIFT_APPROACHABLE_CONCURRENCY = YES`, `applyDictionary` is a `@MainActor` method and the
    /// detached task hops straight back to the main actor to call it — the same trap documented
    /// at length in ModelWorkQueue.swift:40-75 and at StreamingTranscriber.swift:~3685. An
    /// explicit `DispatchQueue` is the only construct here that the compiler cannot move back.
    private nonisolated static func applyDictionaryOffMainThread(
        _ transcriber: StreamingTranscriber,
        to text: String
    ) async -> String {
        let box = UncheckedTransfer(transcriber)
        return await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: box.value.applyDictionary(text))
            }
        }
    }

    /// Run an async operation with a timeout. Returns nil if the operation times out.
    private nonisolated func withTimeoutResult<T: Sendable>(seconds: TimeInterval, operation: @escaping @Sendable () async -> T) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask {
                await operation()
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return nil
            }
            let result = await group.next() ?? nil
            group.cancelAll()
            return result
        }
    }

    /// Cancel recording without transcribing (e.g., Fn+key combo detected)
    /// Immediately stops recording, unmutes audio, and returns to idle state
    // MARK: - State Watchdog

    /// Poll interval for the startup watchdog.
    private static let startupWatchdogInterval: TimeInterval = 1.0
    /// No audio start in flight and still not recording — the pre-audio setup is what is wedged.
    private static let startupSetupDeadline: TimeInterval = 4.0
    /// A start the recorder reports as genuinely in flight gets this long. Deliberately above
    /// `AudioRecorder.startupHardDeadline` (20s) so the recorder aborts first and the failure
    /// arrives as a thrown error on the clean path, rather than as a force-idle from out here.
    private static let startupHardCeiling: TimeInterval = 25.0
    /// When to say out loud that CoreAudio is taking its time.
    private static let startupSlowThreshold: TimeInterval = 3.0

    /// Activity-aware watchdog for the startup phase, mirroring `startStopWatchdog()`.
    ///
    /// The fixed 4s version force-idled on wall clock alone, and force-idling is not passive:
    /// `forceIdleFromWatchdog()` calls `AudioRecorder.stopRecording()`, which bumps the
    /// recorder's generation and so invalidates whatever start it was waiting on. Creating the
    /// AUHAL audio unit (`AVAudioEngine.inputNode`) is a CoreAudio round trip with no bounded
    /// latency — normally 30–250ms, measured at 4.30s with coreaudiod cleaning up after a
    /// killed process — so the 4s deadline destroyed a start that was 400ms from succeeding and
    /// the meeting recorded nothing. A slow start is not a stuck start: while the recorder
    /// reports one in flight we wait, up to a hard ceiling.
    ///
    /// DispatchSourceTimer on the main RunLoop — independent of the Swift cooperative thread
    /// pool, so it fires even when every cooperative thread is exhausted.
    private func startStartupWatchdog() {
        stateWatchdog?.cancel()
        let began = Date()
        var loggedSlowStart = false
        // Sticky, not sampled per tick. The recorder clears its in-flight marker in a `defer`,
        // and `cancelStateWatchdog()` runs one main-actor hop later — so a tick landing in
        // between would see "no start in flight" and apply the 4s setup deadline to a start
        // that had just succeeded after 5s, force-idling it. Once a start has been observed,
        // only the hard ceiling applies.
        var sawStartInFlight = false
        let interval = Self.startupWatchdogInterval
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            guard case .recording = self.state else {
                self.stateWatchdog?.cancel()
                self.stateWatchdog = nil
                return
            }

            let elapsed = Date().timeIntervalSince(began)
            let startupInFlight = self.audioRecorder?.startupInFlightSince != nil
            if startupInFlight { sawStartInFlight = true }
            let deadline = sawStartInFlight ? Self.startupHardCeiling : Self.startupSetupDeadline

            if startupInFlight, elapsed >= Self.startupSlowThreshold, !loggedSlowStart {
                loggedSlowStart = true
                Logger.warning(
                    "Audio startup slow: \(String(format: "%.1f", elapsed))s and still in flight — waiting up to \(Int(Self.startupHardCeiling))s",
                    subsystem: .app
                )
            }

            guard elapsed >= deadline else { return }
            Logger.error(
                "Startup watchdog: stuck in \(self.state) for \(String(format: "%.1f", elapsed))s (audio start in flight: \(startupInFlight)), forcing idle",
                subsystem: .app
            )
            self.forceIdleFromWatchdog()
        }
        timer.resume()
        stateWatchdog = timer
    }

    private func cancelStateWatchdog() {
        stateWatchdog?.cancel()
        stateWatchdog = nil
    }

        /// Activity-aware watchdog for the stop phase. Repeats every 2s and checks
    /// whether transcription or LLM post-processing is still actively working.
    /// Forces idle after 5s of zero activity OR after 20s absolute (even if
    /// isProcessing stays true — e.g., whisper hung after encode failure).
    /// Wall-clock ceiling for one `StreamingTranscriber.stopAsync`.
    ///
    /// This was a flat 10s, which contradicted the transcriber's own design:
    /// `StreamingTranscriber.maxTailSeconds` is 600 precisely because a 90s cap silently
    /// truncated a 120s fixture. A two-minute dictation could therefore have its finished tail
    /// decode discarded here and replaced by the live preview (`asr.done fallback=true`).
    /// Scaling with the recording makes the 600s intent reachable while short dictations keep a
    /// short, responsive ceiling.
    static func stopCeilingSeconds(forRecordedDuration duration: Double) -> Double {
        min(600.0, max(10.0, duration * 0.5))
    }

    private func startStopWatchdog() {
        stateWatchdog?.cancel()
        let now = Date()
        lastStopActivityTime = now
        stopWatchdogStartTime = now
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 2, repeating: 2.0)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            guard case .stopping = self.state else {
                self.stateWatchdog?.cancel()
                self.stateWatchdog = nil
                return
            }

            // Absolute timeout: force idle regardless of activity. Catches cases where
            // isProcessing stays true (e.g., whisper hung after Metal encode failure, SafeLock
            // held indefinitely). It was 20s, which on a long recording was a de-facto cap on
            // legitimate stop work rather than a backstop — `maxTailSeconds` alone allows ten
            // minutes. This is now purely the wedged-forever case, so it is generous.
            let elapsed = Date().timeIntervalSince(self.stopWatchdogStartTime ?? Date())
            if elapsed > 90.0 {
                Logger.error("Stop watchdog: absolute timeout after \(String(format: "%.1f", elapsed))s, forcing idle", subsystem: .app)
                self.forceIdleFromWatchdog()
                return
            }

            let transcribing = self.streamingTranscriber?.isProcessing == true
            let llmProcessing = self.llmPostProcessor?.isProcessing == true
            // `isProcessing` is false in the gaps between passes and false for stop work that
            // never enters a decode at all — a Nemotron feed drain, a VAD scan that finds no
            // speech. Treat a recently advanced heartbeat as activity too.
            let heartbeat = self.streamingTranscriber.map { Date().timeIntervalSince($0.lastActivityAt) < 5.0 } ?? false

            if transcribing || llmProcessing || heartbeat {
                self.lastStopActivityTime = Date()
                return
            }

            let inactivity = Date().timeIntervalSince(self.lastStopActivityTime ?? Date())
            if inactivity > 5.0 {
                Logger.error("Stop watchdog: no activity for \(String(format: "%.1f", inactivity))s, forcing idle", subsystem: .app)
                self.forceIdleFromWatchdog()
            }
        }
        timer.resume()
        stateWatchdog = timer
    }

    /// Force state to idle from a watchdog — shared cleanup for all watchdog paths.
    private func forceIdleFromWatchdog() {
        stateWatchdog?.cancel()
        stateWatchdog = nil

        // Preserve any accumulated transcription text before destroying the transcriber.
        // If we have a live session, finalize it so the user's words aren't lost.
        let accumulatedText = streamingTranscriber?.currentTranscription ?? ""
        let duration = streamingTranscriber?.recordedDuration ?? 0
        if !accumulatedText.isEmpty, let sessionID = currentSessionID {
            // Archive the audio here too. This used to pass
            // `audioRecorder?.sessionAudioURL?.lastPathComponent` — a name under `Sessions/`
            // written into a field every consumer resolves against `Recordings/`. The row then
            // showed a duration and a play button for a file that could never be opened
            // (CoreAudio 2003334207), and the real archive was never written at all because the
            // only call site sat behind `guard case .stopping = state`.
            let archivedFileName = streamingTranscriber.flatMap {
                archiveRecordingAudio($0, transcription: accumulatedText, recordId: UUID())
            }
            if archivedFileName == nil {
                // A row with no audio is honest and the text still survives. A row naming a file
                // that does not exist is the corruption being removed here.
                Logger.error("Watchdog: could not archive audio — finalizing session without it", subsystem: .app)
            }
            Logger.info("Watchdog: finalizing session with \(accumulatedText.count) chars preserved", subsystem: .app)
            // Remember the row so a late-arriving real transcription can repair it instead of
            // being dropped on the floor — see `stopRecording`'s completion path.
            forceIdledSession = (id: sessionID, archivedFileName: archivedFileName, duration: duration)
            finalizeCurrentSession(text: accumulatedText, duration: duration, audioFileURL: archivedFileName)
        } else {
            forceIdledSession = nil
            discardCurrentSession()
        }

        streamingTranscriber = nil
        chunkLLMCoordinator.reset()  // Discard in-flight per-chunk corrections on watchdog force-idle
        llmBatchScheduler?.cancelAll()  // …and release anyone waiting on a queued batch row
        liveTranscription = ""
        state = .idle
        // The force-idle is a third way out of a dictation and the gate has to come down on it
        // too. `stopRecording()`'s Task may still be running behind this and will lower the gate
        // again in its own `defer`; `setDictationActive` is idempotent, so the second call is a
        // no-op rather than a double release.
        lowerDictationModelGate(reason: "recording watchdog force-idle")
        HealthManager.shared.recordingStopped()
        if muteOtherAudioDuringRecording {
            audioMuter?.unmuteSystemAudio()
        }
        isOutputAudioMuted = false
        // A meeting force-idled here used to keep every piece of its live state: the session, the
        // queue gate, the diarizer coordinator and a floating window still showing LIVE. The
        // recording was over; only the UI did not know, so the user stopped a meeting that had
        // not been running and got an empty transcript with no explanation.
        abandonMeetingMode(reason: "recording watchdog")
        if let recorder = audioRecorder {
            DispatchQueue.global(qos: .utility).async {
                Task { await recorder.stopRecording() }
            }
        }
    }

    /// Tear down meeting mode for a meeting that never really ran — a failed audio start or a
    /// watchdog force-idle. Not a substitute for `MeetingSession.stopRecording()`: there is no
    /// tail to flush, no title to generate and no overview to write, because nothing was
    /// captured. Ordered as in `stopInAppRecording()` — the queue gate comes down before the
    /// release job is submitted, or the release waits behind a gate nothing will lower.
    private func abandonMeetingMode(reason: String) {
        cancelMeetingInterlude(reason: "meeting abandoned (\(reason))")
        guard let session = activeMeetingSession else { return }
        // A meeting already stopping the normal way owns its own teardown: `stopInAppRecording()`
        // lowers the gate in its defer, the tail chunk is still being routed through
        // `activeMeetingSession`, and `MeetingSession.stopRecording()`'s Task is driving polish,
        // naming and summarizing. The stop watchdog reaches here too, and abandoning underneath
        // that pipeline would clear the processing banner and drop the tail.
        guard !isMeetingStopInFlight else {
            Logger.warning("Meeting teardown skipped (\(reason)) — a normal stop is already in flight", subsystem: .app)
            return
        }
        Logger.warning("Abandoning meeting mode: \(reason)", subsystem: .app)

        // Not left on screen: the window binds its session at construction and would keep
        // showing a LIVE badge over a recording that is not happening. Closing it also clears
        // `meetingWindowIsVisible` through the willClose observer, handing the HUD back.
        MeetingLiveWindowManager.shared.close()
        meetingWindowIsVisible = false
        meetingCallAudio.stop()

        Task { @MainActor in
            await session.abandonRecording()
            await ModelWorkQueue.shared.setMeetingActive(false)
            MeetingJobQueue.shared.resumeAfterRecording()
            #if canImport(FluidAudio)
            self.releaseMeetingASRBridge()
            if let coordinator = self.meetingSpeakerCoordinator {
                await self.drainCoordinatorChains()
                await coordinator.finish()
                self.meetingSpeakerCoordinator = nil
                self.activeMeetingSession?.coordinatorOwnsTail = false
                await Task.yield()
            }
            #endif
            // Outside the FluidAudio guard on purpose — a build without it still assigned
            // this in startMeetingRecording(), and leaving it set makes `isMeetingMode` true
            // forever, so every later dictation routes its chunks into a dead session.
            self.activeMeetingSession = nil
        }
    }

    // MARK: - Rewrite Selected Text

    /// Directly rewrites selected text through LLM — no recording, no voice input.
    /// Triggered by rewrite shortcut (Option+Shift+Tab by default).
    func rewriteSelectedText() async {
        guard state == .idle else { return }
        guard let processor = llmPostProcessor, processor.isModelLoaded else { return }

        #if !APP_STORE
        // Snapshot the clipboard before Cmd+C (getSelectedText mutates the pasteboard).
        let clipboardSnapshot = ClipboardSnapshot.capture(from: NSPasteboard.general)

        // Prefer the actual selection via TextSelectionService (sends Cmd+C, waits for changeCount).
        // Fall back to whatever is on the clipboard only when no selection is detected.
        let selectedText: String
        if let service = textSelectionService, let selection = await service.getSelectedText() {
            selectedText = selection
        } else if let clipboardText = NSPasteboard.general.string(forType: .string), !clipboardText.isEmpty {
            Logger.debug("Rewrite: no selection detected, falling back to clipboard", subsystem: .app)
            selectedText = clipboardText
        } else {
            Logger.warning("Rewrite: no selected text and clipboard is empty", subsystem: .app)
            clipboardSnapshot.restore(to: NSPasteboard.general)
            return
        }

        let mode = AIModeManager.shared.rewriteMode
        activeMode = .rewrite
        activeAIModeName = mode.name
        state = .rewriting

        Logger.info("Rewriting \(selectedText.count) chars with \(mode.name) mode", subsystem: .app)

        do {
            let (systemPrompt, userMessage) = splitPrompt(mode.prompt, text: selectedText)
            let result = try await processor.process(
                text: selectedText,
                systemPrompt: systemPrompt,
                userMessage: userMessage,
                targetLanguage: mode.targetLanguage,
                temperature: mode.temperature,
                topP: mode.topP,
                topK: mode.topK,
                repetitionPenalty: mode.repetitionPenalty,
                maxTokensCap: mode.maxTokensCap
            )
            Logger.debug("Rewrite (\(mode.name)): \(selectedText.prefix(30))... → \(result.prefix(30))...", subsystem: .app)
            state = .idle
            await insertText(result)
            clipboardSnapshot.restore(to: NSPasteboard.general)
        } catch {
            Logger.error("Rewrite failed: \(error)", subsystem: .transcription)
            state = .idle
            clipboardSnapshot.restore(to: NSPasteboard.general)
        }
        #endif
    }

    func cancelRecording() {
        // A meeting is never cancellable from the dictation shortcut. GlobalKeyListener tracks
        // its own `recordingInProgress` independently of AppState.state, so an Fn+key combo typed
        // during a meeting used to land here with state == .recording and tear the whole meeting
        // down through abandonMeetingMode() — no audio moved into Meetings/, no summary, no title,
        // and the live window closed mid-call. A meeting only ends through its own stop button.
        // Mirrors the same guard in stopRecording().
        if meetingInterlude != nil || dictationPendingAfterMeetingStop {
            // Cancels only the dictation; the meeting resumes untouched.
            cancelMeetingInterlude(reason: "cancelled from the shortcut")
            return
        }
        if isMeetingMode {
            Logger.info("cancelRecording() ignored — a meeting recording is active", subsystem: .app)
            return
        }

        guard case .recording = state else { return }

        Logger.debug("Recording cancelled (Fn+key combo)", subsystem: .app)
        cancelStateWatchdog()

        Task {
            // This dictation ends here with no stop path to run, so this is the only place that
            // can release the gate `startRecording()` raised.
            defer { lowerDictationModelGate(reason: "dictation cancelled") }

            // Cancel inference first so no stale progress callback can mutate the UI
            // while the recorder is shutting down.
            let transcriber = streamingTranscriber
            await transcriber?.cancelAsync()
            await audioRecorder?.stopRecording()

            // Unmute audio
            if muteOtherAudioDuringRecording {
                audioMuter?.unmuteSystemAudio()
            }

            // Clear streaming transcriber without doing final pass — discard incremental session (user cancelled)
            discardCurrentSession()
            streamingTranscriber = nil
            chunkLLMCoordinator.reset()  // Discard any in-flight per-chunk corrections
            llmBatchScheduler?.cancelAll()

            // Reset state
            state = .idle
            liveTranscription = ""
        }
    }

    // MARK: - Long-Record Session Helpers

    private func acquireIdleSleepAssertion() {
        guard idleSleepAssertion == 0 else { return }
        IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "Whisperer long-record session" as CFString,
            &idleSleepAssertion
        )
    }

    private func releaseIdleSleepAssertion() {
        guard idleSleepAssertion != 0 else { return }
        IOPMAssertionRelease(idleSleepAssertion)
        idleSleepAssertion = 0
    }

    private func beginRecordingSession(language: String, modelUsed: String) {
        guard !isMeetingMode else { return }
        guard let sessionURL = audioRecorder?.sessionAudioURL else { return }
        Task {
            let id = await HistoryManager.shared.beginSession(audioFileURL: sessionURL, language: language, modelUsed: modelUsed)
            await MainActor.run { self.currentSessionID = id }
        }
    }

    /// Update the history row the stop watchdog finalized with the real transcription that
    /// arrived afterwards, and archive the audio if the watchdog could not.
    ///
    /// History repair only — deliberately does not re-run text insertion or paste. The user has
    /// already moved on by the time this runs; silently typing into whatever they focused next
    /// would be worse than the truncation it fixes.
    private func repairForceIdledSession(finalText: String, transcriber: StreamingTranscriber?) async {
        guard let pending = forceIdledSession else { return }
        forceIdledSession = nil
        guard !finalText.isEmpty else { return }

        var fileName = pending.archivedFileName
        if fileName == nil, let transcriber {
            fileName = archiveRecordingAudio(transcriber, transcription: finalText, recordId: UUID())
        }

        // finalizeSession writes duration unconditionally; 0 would clobber what the watchdog
        // already recorded.
        let duration = transcriber?.recordedDuration ?? 0
        do {
            try await HistoryManager.shared.finalizeSession(
                sessionID: pending.id,
                finalText: finalText,
                duration: duration > 0 ? duration : pending.duration,
                audioFileURL: fileName
            )
            Logger.info(
                "Repaired force-idled session: \(finalText.count) chars, audio=\(fileName ?? "none")",
                subsystem: .app
            )
        } catch {
            Logger.error("Failed to repair force-idled session: \(error)", subsystem: .app)
        }
    }

    private func discardCurrentSession() {
        releaseIdleSleepAssertion()
        guard let id = currentSessionID else { return }
        currentSessionID = nil
        Task { await HistoryManager.shared.discardSession(sessionID: id) }
    }

    private func finalizeCurrentSession(text: String, duration: Double, audioFileURL: String?) {
        releaseIdleSleepAssertion()
        guard let id = currentSessionID else { return }
        currentSessionID = nil
        Task {
            try? await HistoryManager.shared.finalizeSession(
                sessionID: id,
                finalText: text,
                duration: duration,
                audioFileURL: audioFileURL
            )
        }
    }

    /// Write the in-memory recording to a permanent archive under `Recordings/` and return its
    /// bare filename — the exact form `TranscriptionRecord.audioURL` resolves — or nil if nothing
    /// was written.
    ///
    /// Split out of `saveRecordingFromTranscriber` so that archiving no longer depends on the
    /// transcription having completed successfully. Before this, the only call site sat behind
    /// `guard case .stopping = state`, so any watchdog force-idle lost the audio permanently
    /// (2026-09-16). Recorded audio is the user's data: it is persisted on every stop path.
    ///
    /// Sources from in-memory samples, so it does not require the session Ogg to be closed and
    /// must not be coupled to recorder teardown.
    private func archiveRecordingAudio(
        _ transcriber: StreamingTranscriber,
        transcription: String,
        recordId: UUID
    ) -> String? {
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let timestamp = dateFormatter.string(from: Date())

        // Create safe filename from transcription (first 30 chars)
        let safeText = transcription
            .prefix(30)
            .replacingOccurrences(of: "[^a-zA-Z0-9 ]", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: " ", with: "_")

        let ext = AudioArchiveFormat.fileExtension
        let fileName = safeText.isEmpty ? "\(timestamp).\(ext)" : "\(timestamp)_\(safeText).\(ext)"
        let destURL = recordingsDir.appendingPathComponent(fileName)

        guard transcriber.saveRecording(to: destURL) else { return nil }
        Logger.event(.recStop, .app, ["file": .string(recordId.uuidString)])

        // The archive is now a self-contained copy, so the session file is dead weight.
        // Without this it survived until a launch 7+ days later reaped it as an orphan,
        // doubling disk cost for every dictation in the meantime. Never in meeting mode —
        // MeetingSession.moveAudioToMeetingsDirectory consumes that same file.
        if activeMeetingSession == nil, let sessionURL = transcriber.sessionAudioURL {
            SessionStorage.deleteSessionFile(at: sessionURL)
        }
        return fileName
    }

    @discardableResult
    private func saveRecordingFromTranscriber(_ transcriber: StreamingTranscriber, transcription: String) -> UUID {
        let recordId = UUID()

        if let fileName = archiveRecordingAudio(transcriber, transcription: transcription, recordId: recordId) {
            // Save to history database. Retained so the post-processing update can await the
            // insert instead of racing it — see the `historySaveTask` declaration.
            historySaveTask = Task {
                do {
                    // Use the language the transcriber actually used (routing detection or configured)
                    let effectiveLang = transcriber.effectiveLanguage
                    let recordedLanguage: String
                    if effectiveLang == .auto, let detected = self.whisperBridge?.lastDetectedLanguage {
                        recordedLanguage = detected
                    } else {
                        recordedLanguage = effectiveLang.rawValue
                    }
                    self.considerLiveLanguageOffer(text: transcription,
                                                   detected: TranscriptionLanguage(rawValue: recordedLanguage))

                    let record = TranscriptionRecord(
                        id: recordId,
                        transcription: transcription,
                        audioFileURL: fileName,
                        duration: transcriber.recordedDuration,
                        language: recordedLanguage,
                        modelUsed: activeModelDisplayName,
                        corrections: transcriber.lastAppliedCorrections,
                        targetAppName: self.lastTargetAppName,
                        targetAppBundleID: self.lastTargetAppBundleID
                    )
                    try await HistoryManager.shared.saveTranscription(record)
                    Logger.debug("Transcription saved to history database", subsystem: .app)
                } catch {
                    Logger.error("Failed to save transcription to history: \(error)", subsystem: .app)
                    self.errorMessage = "Couldn't save that dictation to History — the text was still entered."
                }
            }
        }

        return recordId
    }

    private func insertText(_ text: String) async {
        guard let textInjector = textInjector else {
            errorMessage = "Text entry not initialized"
            state = .idle
            return
        }

        // Last mile: drop the ASR's trailing period when the destination is a chat box. Applied
        // here rather than in the polisher because whisper produces the period itself, so
        // `terminatesUtteranceEnd: false` alone does not remove it. A no-op for every profile
        // except `.messaging`, and for most messaging text too — see `TrailingPeriodSuppressor`.
        let text = TrailingPeriodSuppressor.suppress(text, profile: currentStyleProfile)

        // Store transcript for macOS Services provider
        lastTranscribedText = text
        lastTranscriptionDate = Date()

        // Dismiss HUD immediately — fade-out animation runs concurrently with text entry
        state = .idle
        liveTranscription = ""

        do {
            try await textInjector.insertText(text)
        } catch {
            errorMessage = "Failed to enter text: \(error.localizedDescription)"
        }
    }

    // MARK: - Pause/Resume Recording

    /// Toggle pause state during recording (soft pause — engine keeps running, samples discarded)
    func togglePause() {
        guard state.isRecording else { return }
        isPaused.toggle()

        if isPaused {
            Logger.info("Recording paused", subsystem: .app)
        } else {
            Logger.info("Recording resumed", subsystem: .app)
        }
    }

    /// Toggle microphone mute during recording. Dictation drops the samples; a meeting replaces
    /// the microphone with silence and keeps recording the call (`syncArchivePause`).
    func toggleMicMute() {
        guard state.isRecording else { return }
        isMicMuted.toggle()
        Logger.info("Mic mute toggled → \(isMicMuted)", subsystem: .audio)
    }

    /// Toggle system output audio mute during recording
    func toggleOutputAudioMute() {
        guard state.isRecording else { return }
        isOutputAudioMuted.toggle()

        if isOutputAudioMuted {
            audioMuter?.muteSystemAudio()
            Logger.info("Output audio muted", subsystem: .audio)
        } else {
            audioMuter?.unmuteSystemAudio()
            Logger.info("Output audio unmuted (meeting capture mode)", subsystem: .audio)
        }
    }

    func clearError() {
        errorMessage = nil
    }

    // MARK: - Cleanup for Graceful Shutdown

    /// Release all whisper-related resources before app termination
    /// This prevents crashes when C++ destructors run during exit()
    // MARK: - Async Shutdown Helpers (called by gracefulShutdown before releaseWhisperResources)

    /// Awaits full LLM teardown: drains in-flight inference, fences GPU, flushes MLX pool.
    /// Must be called BEFORE releaseWhisperResources() so that MLXLMCommon.BaseKVCache objects
    /// are destroyed while the process is still live — not during __cxa_finalize_ranges at exit().
    func releaseLLMAsync() async {
        guard let processor = llmPostProcessor else { return }
        llmPostProcessor = nil
        Logger.debug("Awaiting LLM unload (GPU fence + MLX pool flush)...", subsystem: .transcription)
        await processor.unloadModel()
    }

    #if canImport(FluidAudio)
    /// Awaits Nemotron + NemotronHebrew teardown so FluidAudio cleanup completes
    /// before exit() runs C++ static destructors.
    func releaseNemotronAsync() async {
        nemotronLoadTask?.cancel()
        nemotronLoadTask = nil
        nemotronHebrewLoadTask?.cancel()
        nemotronHebrewLoadTask = nil
        if let nemotron = nemotronBridgeInstance {
            nemotronBridgeInstance = nil
            await nemotron.shutdownAsync()
        }
        if let hebrew = nemotronHebrewBridgeInstance {
            nemotronHebrewBridgeInstance = nil
            await hebrew.shutdownAsync()
        }
    }

    /// Awaits Qwen3ASR teardown so CoreML/MLState cleanup completes before exit().
    func releaseQwen3ASRAsync() async {
        qwen3asrLoadTask?.cancel()
        qwen3asrLoadTask = nil
        if let qwen3 = qwen3asrBridgeInstance {
            qwen3asrBridgeInstance = nil
            await qwen3.shutdownAsync()
        }
    }
    #endif

    func releaseWhisperResources() {
        Logger.debug("Releasing whisper resources...", subsystem: .transcription)

        // Remove notification observers
        if let observer = dictionaryRebuildObserver {
            NotificationCenter.default.removeObserver(observer)
            dictionaryRebuildObserver = nil
        }
        if let observer = appActivationObserver {
            NotificationCenter.default.removeObserver(observer)
            appActivationObserver = nil
        }
        if let observer = clipboardNotificationObserver {
            NotificationCenter.default.removeObserver(observer)
            clipboardNotificationObserver = nil
        }

        // Cancel in-flight load tasks to prevent them from setting whisperBridge after we nil it
        whisperLoadTask?.cancel()
        whisperLoadTask = nil
        parakeetLoadTask?.cancel()
        parakeetLoadTask = nil

        // Shutdown Nemotron bridges
        // Note: on the graceful shutdown path these are already nil — released by
        // releaseNemotronAsync() before this method is called.  If still set here
        // (e.g. a code path that calls releaseWhisperResources directly), fall back
        // to fire-and-forget so we don't deadlock a synchronous context.
        #if canImport(FluidAudio)
        nemotronLoadTask?.cancel()
        nemotronLoadTask = nil
        nemotronHebrewLoadTask?.cancel()
        nemotronHebrewLoadTask = nil
        if let nemotron = nemotronBridgeInstance {
            nemotronBridgeInstance = nil
            Task { await nemotron.shutdownAsync() }
        }
        if let nemotronHebrew = nemotronHebrewBridgeInstance {
            nemotronHebrewBridgeInstance = nil
            Task { await nemotronHebrew.shutdownAsync() }
        }
        qwen3asrLoadTask?.cancel()
        qwen3asrLoadTask = nil
        if let qwen3 = qwen3asrBridgeInstance {
            qwen3asrBridgeInstance = nil
            whisperBridge = nil  // same object — prevent double-shutdown via the generic path
            Task { await qwen3.shutdownAsync() }
        }
        #endif

        // Stop any streaming transcription
        streamingTranscriber = nil

        // Release language routing model pool (detector + standby backends)
        modelPool?.releaseAll()
        modelPool = nil

        // Free VAD context first (smaller, faster)
        if sileroVAD != nil {
            Logger.debug("Freeing Silero VAD context", subsystem: .transcription)
            sileroVAD = nil
            isVADLoaded = false
        }

        // Free active transcription bridge
        if let bridge = whisperBridge {
            Logger.debug("Freeing transcription backend context", subsystem: .transcription)
            bridge.prepareForShutdown()
            if #available(macOS 26.0, *), let saBridge = bridge as? SpeechAnalyzerBridge {
                Task.detached { [weak saBridge] in
                    await saBridge?.clearCache()
                }
            }
            whisperBridge = nil
            loadedModel = nil
            loadedParakeetModel = nil
            isModelLoaded = false
        }

        // Cancel SpeechAnalyzer load task
        speechAnalyzerLoadTask?.cancel()
        speechAnalyzerLoadTask = nil

        // Free LLM resources
        // Note: on the graceful shutdown path llmPostProcessor is already nil — released by
        // releaseLLMAsync() before this method is called.  If still set here (unexpected),
        // fall back to fire-and-forget so we don't deadlock a synchronous context.
        if llmPostProcessor != nil {
            Logger.warning("LLM processor not pre-released — falling back to fire-and-forget", subsystem: .transcription)
            let processorToFree = llmPostProcessor
            llmPostProcessor = nil
            Task { await processorToFree?.unloadModel() }
        }

        // Free cached CTC models
        #if arch(arm64)
        VocabularyStore.releaseCachedModels()
        #endif

        Logger.debug("Transcription resources released", subsystem: .transcription)
    }

    // MARK: - Meeting Mode

    #if canImport(FluidAudio)
    /// Gets an ASR bridge ready for a meeting: the engine the user already dictates with.
    ///
    /// Live text in a meeting comes from the built-in engine (Apple dictation) whenever the
    /// user's engine is whisper.cpp or Qwen3 (`builtinEngineDrivesLiveText`); the engine itself
    /// only has to produce the final transcript, so the one already resident is the right one —
    /// a meeting loads nothing beside it. Tried in this order:
    ///
    /// 1. **The user's resident engine.** Borrowed, nothing loaded. With Qwen3 the meeting
    ///    records the borrow so the in-app path decodes through the Qwen3 bridge, but never owns
    ///    it: the bridge belongs to dictation and must outlive the meeting.
    /// 2. **The user's engine, loaded now** — the meeting waits for it.
    ///
    /// Never a second engine. Up to 2026-11-06 a meeting loaded Qwen3 whenever its weights were
    /// on disk, even for a Whisper user — 2.5 GB beside the resident model for one meeting.
    /// Accuracy is still recovered after the meeting: the cleanup pass re-decodes with the best
    /// model per language (`RefineModelTable`), which is where Hebrew gets ivrit-ai's fine-tune.
    ///
    /// Never Nemotron. It used to be the fallback for users without Qwen3, which loaded a ~650 MB
    /// model for one meeting and fed whisper's chunk deltas to the speaker coordinator (three
    /// "shorter than emittedWordCount" rejections in a 30 s meeting on 2026-11-04).
    ///
    /// Called before the meeting record is created so a failure leaves nothing half-started.
    ///
    /// Returns `false` when no suitable bridge can be made ready — the caller must not record.
    func prepareMeetingASRBridge() async -> Bool {
        meetingOwnsQwen3 = false

        // 1. Reuse what dictation already has up.
        if selectedBackendType == .qwen3asr, qwen3asrBridgeInstance != nil {
            meetingBorrowedBackend = .qwen3asr
            Logger.info("Meeting: reusing the resident Qwen3 bridge — no model load", subsystem: .model)
            return true
        }
        if whisperBridge != nil {
            meetingBorrowedBackend = nil
            Logger.info("Meeting: reusing resident \(selectedBackendType.displayName) — no model load", subsystem: .model)
            return true
        }

        // 2. The user's engine, loaded now.
        meetingBorrowedBackend = nil
        if !isModelBusy { preloadModel() }
        if selectedBackendType == .qwen3asr {
            await qwen3asrLoadTask?.value
            if qwen3asrBridgeInstance != nil {
                meetingBorrowedBackend = .qwen3asr
                Logger.info("Meeting: using Qwen3", subsystem: .model)
                return true
            }
        } else {
            await whisperLoadTask?.value
        }
        guard whisperBridge != nil else {
            errorMessage = "Meeting Notes needs a speech model. Download one from the Models tab, then start the meeting."
            return false
        }
        Logger.info("Meeting: using \(selectedBackendType.displayName)", subsystem: .model)
        return true
    }

    /// Hands back the ASR bridge a meeting borrowed.
    ///
    /// Submitted to `ModelWorkQueue` rather than torn down inline so the teardown cannot overlap
    /// another model load. It is the *first* job in line, not the last: title generation, the
    /// overview and the initial RAG index do not go through the queue at all, and transcript
    /// polish is submitted a second or two later. Callers must therefore lower the meeting gate
    /// before calling this — see the ordered Task in `stopInAppRecording()`.
    ///
    /// Releasing before the intelligence LLM loads also matters for memory: Qwen3 ASR and the
    /// Qwen3.5-4B overview model are both MLX consumers, and the post-meeting AI tail starts
    /// within a second or two of this call.
    private func releaseMeetingASRBridge() {
        guard let borrowed = meetingBorrowedBackend else { return }
        meetingBorrowedBackend = nil

        switch borrowed {
        case .nemotron:
            if let bridge = nemotronBridgeInstance, selectedBackendType != .nemotron {
                nemotronBridgeInstance = nil
                nemotronLoadTask = nil
                isLoadingNemotron = false
                Task {
                    // try? — run() now throws only on cancellation of this Task, in which case
                    // the bridge is being torn down by app shutdown anyway.
                    try? await ModelWorkQueue.shared.run("nemotron-meeting-release") {
                        await bridge.prepareForShutdown()
                    }
                }
            }
        case .qwen3asr:
            // Only tear it down if the meeting loaded it. When the user dictates with Qwen3 the
            // bridge is theirs, and releasing it would leave dictation with no backend.
            if meetingOwnsQwen3, let bridge = qwen3asrBridgeInstance {
                qwen3asrBridgeInstance = nil
                qwen3asrLoadTask = nil
                isLoadingQwen3ASR = false
                let needsReload = (whisperBridge === bridge)
                if needsReload { whisperBridge = nil }
                Task {
                    try? await ModelWorkQueue.shared.run("qwen3asr-meeting-release") {
                        await bridge.shutdownAsync()
                    }
                }
                // Always reload the user's backend when the meeting's Qwen3 instance is torn
                // down and the dictation bridge was the same object. Previously the reload was
                // gated on `meetingEvictedUserBackend`, which is only set when a backend switch
                // was forced by low memory — so on the common path (meeting and dictation both
                // use Qwen3) the user had no Qwen3 bridge after the meeting, and every Fn press
                // until the refine finished hit "Cannot start recording - model not pre-loaded".
                if needsReload {
                    meetingEvictedUserBackend = false   // clear so the guard below does not double-reload
                    preloadModel()
                }
            }
            meetingOwnsQwen3 = false
        default:
            break
        }

        guard meetingEvictedUserBackend else { return }
        meetingEvictedUserBackend = false
        // preloadModel() dispatches on selectedBackendType, which the meeting never changed.
        preloadModel()
    }
    #endif

    func startMeetingRecording(session: MeetingSession, surface: MeetingLiveSurface) {
        guard allowCaptureDuringAudioSetup() else { return }
        guard state == .idle else {
            Logger.warning("Cannot start meeting recording — AppState not idle", subsystem: .app)
            return
        }

        activeMeetingSession = session
        meetingAudioFileURL = nil
        meetingComputeBaseline = (ComputeLedger.snapshot(), Date())

        // Suppress HUD before recording starts so it never flashes. `meetingWindowIsVisible`
        // means "a meeting surface owns the recording UI", not "the floating window is up" —
        // the workspace is equally that surface, and `HistoryWindowManager`'s close observer
        // lowers this again if the workspace is closed with no floating window to take over.
        meetingWindowIsVisible = true

        // Raise the floating rail only for a detected call. Starting from Meeting Studio means
        // the user is already watching the transcript there; putting a second copy of it on top
        // of the window they pressed Start in is noise, and it covers what they came to read.
        meetingIndicatorHidden = false
        if MeetingWindowPreference.shouldOpenLiveWindow(surface: surface, autoOpen: MeetingWindowPreference.autoOpens()) {
            MeetingLiveWindowManager.shared.show(session: session)
        } else if surface == .floatingWindow {
            // The user turned the automatic window off: record quietly. With no window, the small bar at
            // the bottom of the screen is the surface; the live window opens from it on request.
            meetingWindowIsVisible = false
        }

        // Start silent-meeting watcher before audio begins.
        meetingSilenceWatcher.start(vad: sileroVAD)
        silenceWatcherObserver = meetingSilenceWatcher.$prompt
            .receive(on: RunLoop.main)
            .sink { [weak self] prompt in
                self?.showSilentMeetingToast = prompt != .none
            }
        meetingSilenceWatcher.onAutoDiscard = { [weak self] in
            self?.discardEmptyMeeting(reason: "nothing was said for the whole countdown")
        }

        // Reuse in-app recording path (isInAppMode = true suppresses text injection)
        isInAppMode = true
        startInAppRecording()

        // Only once recording actually began: startInAppRecording() bails out early when no
        // backend is ready, and a gate raised then would never be lowered.
        if case .recording = state {
            // The far end of the call, mixed into the recorder's stream. Attached before the
            // engine's first buffer lands, so the session file has both sides from the start.
            meetingCallAudio.start(for: session, recorder: audioRecorder)
            // suspendForRecording must be called BEFORE setMeetingActive(true) so the running
            // job stops enqueueing inner work before the gate rises. Both calls in one Task
            // with an explicit await between them — two Tasks have no ordering guarantee.
            Task {
                MeetingJobQueue.shared.suspendForRecording()
                await ModelWorkQueue.shared.setMeetingActive(true)
            }
        }
    }

    func stopMeetingRecording() {
        guard isMeetingMode else { return }

        if let baseline = meetingComputeBaseline {
            meetingComputeBaseline = nil
            let wall = Date().timeIntervalSince(baseline.at)
            let recent = EnergyMonitor.shared.recent(minutes: max(1, Int(wall / 60) + 1))
            Logger.info("Energy: meeting \(Int(wall / 60)) min — \(ComputeLedger.describe(ComputeLedger.delta(since: baseline.snapshot), wallSeconds: wall))"
                        + (recent.isEmpty ? "" : "; app \(EnergyMonitor.describe(recent))"), subsystem: .app)
        }

        // Stop the silence watcher — caller must have already captured speechDetected if needed.
        meetingSilenceWatcher.stop()
        silenceWatcherObserver = nil
        showSilentMeetingToast = false

        // Do NOT clear meetingWindowIsVisible here — the OverlayPanel uses it to suppress the HUD,
        // and we need that suppression to hold during the .stopping/.transcribing states.
        // It is cleared inside stopInAppRecording()'s Task once state reaches .idle.

        // Save audio file URL before tearing down
        meetingAudioFileURL = audioRecorder?.sessionAudioURL.map { $0.lastPathComponent }

        // Same reason, one line later: the transcriber is still alive here and gone by the time
        // the refiner asks. An empty tally is fine — the timeline treats it as no prior.
        if let id = activeMeetingSession?.meetingID {
            lastMeetingNemotronTally = (id, streamingTranscriber?.nemotronLanguageTally ?? [:])
            // The engine whose words became the cards. When Apple dictation fed them, recording
            // the borrowed Qwen3 instead told the refiner the text was already Qwen3's: it then
            // skipped every language without a measured specialist, and a Russian meeting whose
            // live text Apple had written in English kept that English for good (2026-11-08).
            let appleWroteCards = meetingTranscriptFeed == .accumulatedPartials
                && streamingTranscriber?.livePreviewFellBack != true
            lastMeetingASREngine = (id, appleWroteCards ? .speechAnalyzer : effectiveInAppBackend)
        }

        // NOTE: activeMeetingSession is NOT cleared here. The tail transcription fires
        // asynchronously inside stopInAppRecording()'s Task (after transcriber.stopAsync()
        // completes), and the onChunkCompleted closure routes via activeMeetingSession.
        // Clearing it here would drop the last ~10s of content. It is nilled inside the
        // stopInAppRecording Task after finalText is obtained.
        isMeetingStopInFlight = true
        meetingCallAudio.stop()
        // isInAppMode stays true so stopInAppRecording() takes the in-app path (not stopRecording())
        // and avoids both LLM post-processing and text insertion into other apps.

        stopInAppRecording()
    }

    /// Stops whichever recording mode is active. Used by the HUD stop button.
    /// Stops the live meeting and deletes it — the started-by-mistake card's countdown ran out,
    /// or the user pressed Discard. The deletion itself is decided at stop, after the tail has
    /// landed: a word that arrives with it keeps the meeting (`MeetingSilencePolicy.shouldDiscard`).
    func discardEmptyMeeting(reason: String) {
        guard let session = activeMeetingSession, session.isRecording,
              !meetingSilenceWatcher.hasContent, session.notes.isEmpty else { return }
        // Never mid-dictation: the user is talking, just not to the meeting.
        guard meetingInterlude == nil else { return }
        Logger.info("Meeting: discarding an empty meeting — \(reason)", subsystem: .app)
        session.discardRequested = true
        Task { await session.stopRecording() }
    }

    /// Shown for a few seconds after an empty meeting was discarded, so a meeting never just
    /// disappears without a word.
    @Published private(set) var emptyMeetingDiscardedToast = false {
        didSet { NotificationCenter.default.post(name: NSNotification.Name("AppStateChanged"), object: nil) }
    }

    func noteEmptyMeetingDiscarded() {
        emptyMeetingDiscardedToast = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            self?.emptyMeetingDiscardedToast = false
        }
    }

    func stopActiveRecording() {
        if let session = activeMeetingSession {
            Task { await session.stopRecording() }
        } else {
            stopRecording()
        }
    }
}

// MARK: - Dictation during a meeting

/// Where a dictation started on top of a meeting is.
enum MeetingInterludePhase: Equatable {
    /// The shortcut was pressed while the meeting was saving; starts when it finishes.
    case waitingForMeetingStop
    /// Capturing. The meeting is paused: its transcriber, diarizer and audio file all skip this.
    case listening
    /// Key released; the final decode, cleanup and paste are running. The meeting has resumed.
    case finishing
}

extension AppState {

    /// Starts a dictation on top of a live meeting.
    ///
    /// The shortcut used to be swallowed for the whole meeting. Now the meeting **pauses in place**
    /// — the audio engine keeps running, so there is no restart cost either way — and the mic is
    /// routed to a second, dictation-only transcriber. The meeting's transcriber, diarizer and
    /// session file all skip the span (`AudioRecorder.isArchivePaused`), so its transcript and
    /// audio stay aligned. Release types the text into the app the user was in, exactly like a
    /// normal dictation, and the meeting carries on.
    ///
    /// Deliberately not `startRecording()`: that restarts the one `AudioRecorder` and opens a new
    /// session file, which would cut the meeting's audio in two.
    func beginMeetingInterlude() {
        guard meetingInterlude == nil || meetingInterlude == .waitingForMeetingStop else { return }
        guard let bridge = inAppTranscriptionBridge ?? whisperBridge else {
            showModelLoadingToast = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in self?.showModelLoadingToast = false }
            Logger.warning("Meeting dictation: no speech model loaded", subsystem: .app)
            meetingInterlude = nil
            return
        }

        // Where the text goes: captured before our HUD takes focus.
        textInjector?.captureTargetApp()
        currentStyleProfile = perAppStyleEnabled
            ? AppStyleProfile.profile(forBundleID: textInjector?.targetBundleID)
            : .unknown
        if let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier != Bundle.main.bundleIdentifier {
            lastTargetAppName = front.localizedName
            lastTargetAppBundleID = front.bundleIdentifier
        }

        // Apple dictation is not used here: the meeting's transcriber holds its one streaming
        // session. The engine's own eager preview drives this dictation's live text instead.
        let startLanguage = routingConfig.singleLanguageStartLanguage ?? selectedLanguage
        let transcriber = StreamingTranscriber(
            backend: bridge, vad: sileroVAD, language: startLanguage,
            initialPrompt: promptWordsString, fillerWordRemovalEnabled: fillerWordRemovalEnabled,
            modelPool: modelPool,
            languageRouter: routingConfig.isRoutingEnabled ? LanguageRouter(allowed: routingConfig.allowedLanguages, primary: routingConfig.primaryLanguage) : nil,
            modelRouter: routingConfig.isRoutingEnabled ? ModelRouter(languageModelMap: buildLanguageModelMap(), fallbackProfile: buildFallbackProfile()) : nil,
            previewBridge: livePreviewBridge(for: bridge),
            nemotronBridge: nil, nemotronPreviewOnly: false)
        transcriber.start { [weak self] text in
            Task { @MainActor in
                guard let self, self.meetingInterlude == .listening else { return }
                self.interludeLiveText = self.normalizeLivePreviewCase(text)
            }
        }

        interludeLiveText = ""
        // Background work yields to this dictation exactly as it does to any other.
        raiseDictationModelGate()
        interludeTranscriber = transcriber          // the mic now feeds the dictation
        meetingInterlude = .listening               // and the meeting's file pauses
        activeMeetingSession?.isPausedForDictation = true
        Logger.info("Meeting dictation: started — meeting paused", subsystem: .app)
    }

    /// Key released: decode, clean up and type the dictation; resume the meeting at once.
    func finishMeetingInterlude() {
        guard meetingInterlude == .listening, let transcriber = interludeTranscriber else { return }

        // Resume the meeting's file immediately (no audio lost), but hold its transcriber's new
        // samples until the dictation's final decode is back — both share one model.
        interludeBacklog.startHolding()
        interludeTranscriber = nil
        meetingInterlude = .finishing
        activeMeetingSession?.isPausedForDictation = false

        interludeFinishTask = Task {
            defer {
                interludeFinishTask = nil
                lowerDictationModelGate(reason: "meeting dictation finished")
                if meetingInterlude == .finishing { meetingInterlude = nil }
                interludeLiveText = ""
            }

            let skipCorrections = llmEnabled || (loadedBackendType ?? selectedBackendType) == .whisperKit
            let stopTask = Task.detached(priority: .userInitiated) { [transcriber] in
                // Strong: the enclosing task holds `transcriber` for the whole finish anyway.
                await transcriber.stopAsync(skipCorrections: skipCorrections)
            }
            var finalText = await withTimeoutResult(
                seconds: Self.stopCeilingSeconds(forRecordedDuration: transcriber.recordedDuration)
            ) {
                await stopTask.value
            } ?? ""
            if finalText.isEmpty {
                stopTask.cancel()
                let preview = transcriber.currentTranscription
                if !preview.isEmpty {
                    finalText = await Self.applyDictionaryOffMainThread(transcriber, to: preview)
                }
            }

            // The model is free again: the meeting catches up on what it heard meanwhile.
            flushInterludeMeetingBacklog()

            guard !finalText.isEmpty else {
                Logger.info("Meeting dictation: no speech", subsystem: .app)
                return
            }
            let listFormatted = await applyListFormatting(finalText)
            let processed = await applyLLMPostProcessingSegmented(listFormatted)
            let textToInsert = TrailingPeriodSuppressor.suppress(
                appendTrailingSpace ? processed + " " : processed, profile: currentStyleProfile)

            // History, without audio: the span is not in the meeting's file, and a dictation
            // during a meeting has no file of its own.
            let record = TranscriptionRecord(
                id: UUID(), transcription: processed, audioFileURL: nil,
                duration: transcriber.recordedDuration,
                language: transcriber.effectiveLanguage.rawValue,
                modelUsed: activeModelDisplayName,
                corrections: transcriber.lastAppliedCorrections,
                targetAppName: lastTargetAppName, targetAppBundleID: lastTargetAppBundleID)
            Task { try? await HistoryManager.shared.saveTranscription(record) }

            lastTranscribedText = textToInsert
            lastTranscriptionDate = Date()
            do {
                try await textInjector?.insertText(textToInsert)
                Logger.info("Meeting dictation: typed \(textToInsert.count) chars — meeting resumed", subsystem: .app)
            } catch {
                errorMessage = "Failed to enter text: \(error.localizedDescription)"
            }
        }
    }

    #if DEBUG
    /// Test seam: attach a meeting session without starting capture.
    func _setActiveMeetingSessionForTesting(_ session: MeetingSession?) {
        activeMeetingSession = session
    }
    #endif

    /// Drops the dictation without typing anything and resumes the meeting.
    func cancelMeetingInterlude(reason: String) {
        dictationPendingAfterMeetingStop = false
        guard let phase = meetingInterlude else { return }
        if phase == .listening, let transcriber = interludeTranscriber {
            interludeTranscriber = nil
            Task.detached { [weak transcriber] in await transcriber?.cancelAsync() }
            lowerDictationModelGate(reason: "meeting dictation cancelled")
        }
        activeMeetingSession?.isPausedForDictation = false
        if phase != .finishing { meetingInterlude = nil }
        interludeLiveText = ""
        Logger.info("Meeting dictation: cancelled (\(reason)) — meeting resumed", subsystem: .app)
    }

    /// While the dictation's final decode runs, holds the meeting's samples instead of feeding
    /// them. Returns true when it took them. Called from the audio thread.
    func bufferMeetingSamplesIfInterludeFinishing(_ samples: [Float]) -> Bool {
        interludeBacklog.holdIfHolding(samples)
    }

    /// Feeds the meeting everything it heard while the dictation's final decode ran, then goes
    /// back to live feeding. Same samples the file got, so the clocks stay identical.
    func flushInterludeMeetingBacklog() {
        let backlog = interludeBacklog.release()
        guard !backlog.isEmpty, !isPaused else { return }
        streamingTranscriber?.addSamples(backlog)
        meetingSilenceWatcher.feed(backlog)
        feedMeetingDiarizer(backlog)
        Logger.debug("Meeting dictation: meeting caught up on \(backlog.count / 16_000)s of audio", subsystem: .app)
    }

    func feedMeetingDiarizer(_ samples: [Float]) {
        meetingDiarizerFeed?(samples)
    }

    /// The meeting finished saving while the shortcut was held: start the dictation now.
    func startDictationPendingAfterMeetingStop() {
        guard dictationPendingAfterMeetingStop else { return }
        dictationPendingAfterMeetingStop = false
        if meetingInterlude == .waitingForMeetingStop { meetingInterlude = nil }
        guard state == .idle, !isMeetingMode else { return }
        guard keyListener?.isShortcutHeld ?? true else {
            Logger.info("Dictation after meeting stop: key no longer held — not starting", subsystem: .app)
            return
        }
        Logger.info("Dictation after meeting stop: starting now", subsystem: .app)
        startRecording()
    }

    /// Holds a meeting start until a dictation in progress has typed its text — the meeting would
    /// otherwise be created, shown as recording, and refused the recorder (`state != .idle`).
    /// Returns false when the dictation did not finish within `timeout`.
    func waitForDictationToFinish(timeout: TimeInterval = 60) async -> Bool {
        let started = Date()
        while state != .idle, !isMeetingMode {
            if Date().timeIntervalSince(started) > timeout { return false }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return true
    }
}

/// Meeting samples held back while a dictation's final decode runs. Lock-protected and
/// nonisolated: it is filled from the audio thread and drained on the main actor.
nonisolated final class MeetingSampleBacklog: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []
    private var holding = false
    /// Ten minutes at 16 kHz. A stop decode is capped well below this; the cap only bounds
    /// memory if a release were somehow never called.
    private let capacity = 16_000 * 600

    func startHolding() {
        lock.lock(); samples.removeAll(keepingCapacity: true); holding = true; lock.unlock()
    }

    /// Takes the samples when holding. Returns false (caller feeds them live) otherwise.
    func holdIfHolding(_ incoming: [Float]) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard holding else { return false }
        if samples.count + incoming.count <= capacity { samples.append(contentsOf: incoming) }
        return true
    }

    /// Stops holding and returns everything held, in order.
    func release() -> [Float] {
        lock.lock(); defer { lock.unlock() }
        holding = false
        let out = samples
        samples.removeAll()
        return out
    }

    var isHolding: Bool { lock.lock(); defer { lock.unlock() }; return holding }
}
