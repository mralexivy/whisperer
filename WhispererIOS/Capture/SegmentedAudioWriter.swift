//
//  SegmentedAudioWriter.swift
//  WhispererIOS
//
//  Drains `CaptureRingBuffer` on its own serial queue, resamples to the storage rate with
//  `AVAudioConverter` (never in the tap), and writes `part-NNN.caf` files in the recording's
//  directory. A new part starts on every `openPart` (start, each resume, a route reconfiguration)
//  and every `partSeconds` of audio, so a crash loses at most the unsynced tail of one part.
//
//  Gaps: frames the ring dropped are written as silence of the same length, so the audio clock
//  keeps matching wall time, and are recorded in `gaps.json` next to the parts and reported
//  through `onEvent`. Nothing is lost without a trace.
//
//  Threading: every mutable property is touched only on `queue`. Public methods are synchronous
//  hops onto it and may be called from any thread except `queue` itself.
//

import AVFAudio
import Foundation

nonisolated final class SegmentedAudioWriter: @unchecked Sendable {

    nonisolated enum Event: Sendable, Equatable {
        case partStarted(name: String, index: Int)
        case partClosed(name: String, duration: TimeInterval)
        /// Audio dropped at `at` seconds (recording clock) for `duration` seconds.
        case gap(at: TimeInterval, duration: TimeInterval)
        /// Free space fell below `minimumFreeBytes`; the writer stopped and closed its part.
        case storageLow
        /// A write failed; the writer stopped and closed its part.
        case writeFailed
    }

    nonisolated struct Gap: Codable, Sendable, Equatable {
        var at: TimeInterval
        var duration: TimeInterval
    }

    static let standardSampleRate: Double = 16_000

    let directory: URL
    let ring: CaptureRingBuffer
    /// Storage rate; nil writes at the hardware rate (`RecordingQuality.high`).
    let storageRate: Double?
    let partSeconds: TimeInterval
    let minimumFreeBytes: Int64
    private let freeBytes: @Sendable (URL) -> Int64?

    private let queue = DispatchQueue(label: "com.ivy.whisperer.capture.writer", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Bool>()

    // Queue-confined state.
    private var onEvent: (@Sendable (Event) -> Void)?
    private var previewSink: (@Sendable ([Float]) -> Void)?
    private var part: CAFPartFile?
    private var nextIndex: Int
    private var partNames: [String] = []
    private var inputRate: Double = 0
    private var outputRate: Double = 16_000
    private var inputFormat: AVAudioFormat?
    private var outputFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var previewConverter: AVAudioConverter?
    private var inputScratch: AVAudioPCMBuffer?
    private var outputScratch: AVAudioPCMBuffer?
    private var previewScratch: AVAudioPCMBuffer?
    private var totalSeconds: TimeInterval = 0
    private var gaps: [Gap] = []
    private var timer: DispatchSourceTimer?
    private var lastSync = Date.distantPast
    private var lastDiskCheck = Date.distantPast
    private var stopped = false

    init(directory: URL, ring: CaptureRingBuffer, storageRate: Double? = SegmentedAudioWriter.standardSampleRate,
         partSeconds: TimeInterval = 600, minimumFreeBytes: Int64 = 200 * 1024 * 1024,
         freeBytes: @escaping @Sendable (URL) -> Int64? = SegmentedAudioWriter.volumeFreeBytes) {
        self.directory = directory
        self.ring = ring
        self.storageRate = storageRate
        self.partSeconds = partSeconds
        self.minimumFreeBytes = minimumFreeBytes
        self.freeBytes = freeBytes
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        let existing = CAFPartFile.existingParts(in: directory)
        partNames = existing
        nextIndex = existing.count
        queue.setSpecific(key: queueKey, value: true)
    }

    deinit {
        timer?.cancel()
        try? part?.close()
    }

    private func onQueue<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: queueKey) == true { return try body() }
        return try queue.sync(execute: body)
    }

    // MARK: - Configuration

    func setEventHandler(_ handler: (@Sendable (Event) -> Void)?) {
        onQueue { onEvent = handler }
    }

    /// 16 kHz mono floats for the live transcriber, delivered on the writer queue.
    func setPreviewSink(_ sink: (@Sendable ([Float]) -> Void)?) {
        queue.async { [weak self] in
            self?.previewSink = sink
            self?.previewConverter = nil
        }
    }

    // MARK: - Lifecycle

    /// Closes the current part (draining first) and creates the next one, durable on return.
    /// `inputSampleRate` is the tap's rate; the ring holds mono floats at that rate.
    @discardableResult
    func openPart(inputSampleRate: Double) throws -> String {
        try onQueue {
            // Whatever the ring still holds was captured at the previous input rate: write it into the part it
            // belongs to before the converter is reconfigured (a rate change would otherwise convert old-rate
            // slots at the new rate and write a trailing gap ahead of undrained audio).
            drainLocked()
            closeCurrentPartLocked()
            guard inputSampleRate > 0 else { throw WhispererErrorCode.audioSessionFailed }
            if let free = freeBytes(directory), free < minimumFreeBytes { throw WhispererErrorCode.storageFull }
            stopped = false
            configureConversionLocked(inputRate: inputSampleRate)
            let name = CAFPartFile.partName(nextIndex)
            let file = try CAFPartFile(creating: directory.appendingPathComponent(name), sampleRate: outputRate)
            part = file
            partNames.append(name)
            let index = nextIndex
            nextIndex += 1
            lastSync = Date()
            startTimerLocked()
            onEvent?(.partStarted(name: name, index: index))
            return name
        }
    }

    /// Drains what the ring holds and closes the current part. The writer stays usable:
    /// `openPart` starts the next one.
    func closePart() {
        onQueue {
            drainLocked()
            closeCurrentPartLocked()
            stopTimerLocked()
        }
    }

    /// Closes the part and writes `gaps.json`. Returns the part names.
    @discardableResult
    func finish() -> [String] {
        onQueue {
            drainLocked()
            closeCurrentPartLocked()
            stopTimerLocked()
            stopped = true
            persistGapsLocked()
            return partNames
        }
    }

    /// Stops without draining (discard).
    func cancel() {
        onQueue {
            stopTimerLocked()
            try? part?.close()
            part = nil
            stopped = true
            ring.reset()
        }
    }

    /// Processes everything queued now (normally done by the 100 ms timer).
    func drainNow() {
        onQueue { drainLocked() }
    }

    var recordedSeconds: TimeInterval { onQueue { totalSeconds + (part?.duration ?? 0) } }
    var parts: [String] { onQueue { partNames } }
    var recordedGaps: [Gap] { onQueue { gaps } }
    var currentPartName: String? { onQueue { part?.url.lastPathComponent } }

    // MARK: - Queue internals

    private func configureConversionLocked(inputRate rate: Double) {
        let target = storageRate ?? rate
        guard rate != inputRate || target != outputRate || inputFormat == nil else { return }
        inputRate = rate
        outputRate = target
        inputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)
        outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: target, channels: 1, interleaved: false)
        converter = nil
        previewConverter = nil
        if let inputFormat, let outputFormat, rate != target {
            converter = AVAudioConverter(from: inputFormat, to: outputFormat)
            converter?.primeMethod = .none
        }
        if let inputFormat {
            inputScratch = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(ring.slotCapacity))
        }
        if let outputFormat {
            let capacity = Int((Double(ring.slotCapacity) * target / rate).rounded(.up)) + 64
            outputScratch = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(capacity))
        }
    }

    private func startTimerLocked() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100), leeway: .milliseconds(20))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func stopTimerLocked() {
        timer?.cancel()
        timer = nil
    }

    private func tick() {
        drainLocked()
        guard let part, !stopped else { return }
        let now = Date()
        if now.timeIntervalSince(lastSync) >= 5 {
            part.synchronize()
            lastSync = now
        }
        if now.timeIntervalSince(lastDiskCheck) >= 10 {
            lastDiskCheck = now
            if let free = freeBytes(directory), free < minimumFreeBytes {
                Logger.warning("Capture: free space below \(minimumFreeBytes / 1_048_576) MB — stopping the writer", subsystem: .audio)
                stopLocked(.storageLow)
            }
        }
    }

    private func stopLocked(_ event: Event) {
        closeCurrentPartLocked()
        stopTimerLocked()
        stopped = true
        persistGapsLocked()
        onEvent?(event)
    }

    private func closeCurrentPartLocked() {
        guard let part else { return }
        self.part = nil
        do {
            try part.close()
        } catch {
            Logger.error("Capture: closing \(part.url.lastPathComponent) failed — \(error.localizedDescription)", subsystem: .audio)
        }
        let name = part.url.lastPathComponent
        if part.frameCount == 0, partNames.count > 1, partNames.last == name {
            // A part that never received audio (resume that failed, pause right after resume):
            // drop it so the list holds only audio. The first part always stays.
            try? FileManager.default.removeItem(at: part.url)
            partNames.removeLast()
            nextIndex -= 1
            return
        }
        totalSeconds += part.duration
        onEvent?(.partClosed(name: name, duration: part.duration))
    }

    private func drainLocked() {
        guard part != nil, !stopped else { return }
        ring.drain { [self] chunk, dropped in
            if dropped > 0 { writeGapLocked(inputFrames: dropped) }
            writeLocked(chunk)
        }
    }

    /// The tap is gone; account for anything it dropped after its last delivered buffer.
    func accountTrailingDrop() {
        onQueue {
            let dropped = ring.takeTrailingDrop()
            if dropped > 0, part != nil, !stopped { writeGapLocked(inputFrames: dropped) }
        }
    }

    private func writeGapLocked(inputFrames: Int) {
        guard let part, inputRate > 0 else { return }
        let seconds = Double(inputFrames) / inputRate
        let at = totalSeconds + part.duration
        gaps.append(Gap(at: at, duration: seconds))
        Logger.warning(String(format: "Capture: audio gap of %.2fs at %.1fs (writer fell behind)", seconds, at), subsystem: .audio)
        do {
            try part.appendSilence(frames: Int((seconds * outputRate).rounded()))
        } catch {
            stopLocked(.writeFailed)
            return
        }
        onEvent?(.gap(at: at, duration: seconds))
        rotateIfDueLocked()
    }

    private func writeLocked(_ chunk: UnsafeBufferPointer<Float>) {
        guard !chunk.isEmpty, let part, !stopped else { return }
        do {
            if let converter, let input = inputScratch, let output = outputScratch {
                guard let dst = input.floatChannelData?[0], let base = chunk.baseAddress else { return }
                dst.update(from: base, count: chunk.count)
                input.frameLength = AVAudioFrameCount(chunk.count)
                output.frameLength = 0
                var fed = false
                var error: NSError?
                let status = converter.convert(to: output, error: &error) { _, inputStatus in
                    if fed { inputStatus.pointee = .noDataNow; return nil }
                    fed = true
                    inputStatus.pointee = .haveData
                    return input
                }
                guard status != .error, let out = output.floatChannelData?[0] else {
                    Logger.error("Capture: resampling failed — \(error?.localizedDescription ?? "unknown")", subsystem: .audio)
                    stopLocked(.writeFailed)
                    return
                }
                let converted = UnsafeBufferPointer(start: out, count: Int(output.frameLength))
                try part.appendFloat(converted)
                feedPreviewLocked(converted, rate: outputRate)
            } else {
                try part.appendFloat(chunk)
                feedPreviewLocked(chunk, rate: outputRate)
            }
        } catch {
            Logger.error("Capture: write failed — \(error.localizedDescription)", subsystem: .audio)
            stopLocked(.writeFailed)
            return
        }
        rotateIfDueLocked()
    }

    private func feedPreviewLocked(_ samples: UnsafeBufferPointer<Float>, rate: Double) {
        guard let previewSink, !samples.isEmpty else { return }
        if rate == Self.standardSampleRate {
            previewSink(Array(samples))
            return
        }
        // High quality stores at the hardware rate; the live transcriber still wants 16 kHz.
        guard let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Self.standardSampleRate, channels: 1, interleaved: false),
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(samples.count)),
              let base = samples.baseAddress else { return }
        if previewConverter == nil || previewConverter?.inputFormat.sampleRate != rate {
            previewConverter = AVAudioConverter(from: source, to: target)
            previewConverter?.primeMethod = .none
        }
        guard let previewConverter else { return }
        input.floatChannelData?[0].update(from: base, count: samples.count)
        input.frameLength = AVAudioFrameCount(samples.count)
        let capacity = AVAudioFrameCount((Double(samples.count) * Self.standardSampleRate / rate).rounded(.up) + 64)
        if previewScratch == nil || (previewScratch?.frameCapacity ?? 0) < capacity {
            previewScratch = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity)
        }
        guard let output = previewScratch else { return }
        output.frameLength = 0
        var fed = false
        let status = previewConverter.convert(to: output, error: nil) { _, inputStatus in
            if fed { inputStatus.pointee = .noDataNow; return nil }
            fed = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error, let out = output.floatChannelData?[0], output.frameLength > 0 else { return }
        previewSink(Array(UnsafeBufferPointer(start: out, count: Int(output.frameLength))))
    }

    private func rotateIfDueLocked() {
        guard let part, part.duration >= partSeconds else { return }
        closeCurrentPartLocked()
        let name = CAFPartFile.partName(nextIndex)
        do {
            if let free = freeBytes(directory), free < minimumFreeBytes {
                stopLocked(.storageLow)
                return
            }
            self.part = try CAFPartFile(creating: directory.appendingPathComponent(name), sampleRate: outputRate)
        } catch {
            Logger.error("Capture: could not start \(name) — \(error.localizedDescription)", subsystem: .audio)
            stopLocked(.writeFailed)
            return
        }
        partNames.append(name)
        let index = nextIndex
        nextIndex += 1
        lastSync = Date()
        onEvent?(.partStarted(name: name, index: index))
    }

    private func persistGapsLocked() {
        let url = directory.appendingPathComponent("gaps.json")
        guard !gaps.isEmpty else { return }
        do {
            try JSONEncoder().encode(gaps).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            Logger.warning("Capture: could not save the gap list — \(error.localizedDescription)", subsystem: .audio)
        }
    }

    // MARK: - Disk

    @Sendable static func volumeFreeBytes(_ url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }
}
