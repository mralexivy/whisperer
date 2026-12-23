//
//  AudioPartReader.swift
//  WhispererIOS
//
//  Reads recorded/imported audio parts window by window as 16 kHz mono Float32, the format
//  whisper.cpp and the VAD expect. Only one window is ever in memory, so a 3-hour recording costs
//  the same as a 30-second one (30 s × 16 kHz × 4 B ≈ 1.9 MB per window).
//

import AVFoundation
import Foundation

nonisolated enum AudioTimeline {
    /// Durations of each part laid end to end. An unreadable part is not skipped (that would shift every later
    /// timestamp): it becomes a gap whose length is estimated from the file size (16 kHz mono 16-bit PCM, the
    /// capture format) and is flagged `isGap`.
    static func spans(for urls: [URL]) -> [AudioPartSpan] {
        var offset: TimeInterval = 0
        var out: [AudioPartSpan] = []
        for url in urls {
            var duration: TimeInterval = 0
            var gap = false
            if let file = try? AVAudioFile(forReading: url), file.processingFormat.sampleRate > 0 {
                duration = Double(file.length) / file.processingFormat.sampleRate
            } else {
                gap = true
                duration = estimatedDuration(of: url)
                Logger.error("Audio part unreadable, treated as a \(Int(duration)) s gap: \(url.lastPathComponent)", subsystem: .transcription)
            }
            out.append(AudioPartSpan(offset: offset, duration: duration, isGap: gap))
            offset += duration
        }
        return out
    }

    /// Duration guessed from the byte size of a part we cannot decode.
    static func estimatedDuration(of url: URL) -> TimeInterval {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        let payload = max(0, size - Int(CAFPartFile.headerBytes))
        return Double(payload) / (16_000 * Double(CAFPartFile.bytesPerFrame))
    }
}

/// `ChunkAudioSource` over AVAudioFile parts. Opens the file per window (cheap) so no file handle
/// is held across a suspended job.
nonisolated struct AVAudioFileChunkSource: ChunkAudioSource {
    static let targetRate: Double = 16_000

    let urls: [URL]
    let parts: [AudioPartSpan]

    init(urls: [URL]) {
        self.urls = urls
        self.parts = AudioTimeline.spans(for: urls)
    }

    func samples(part: Int, from: TimeInterval, to: TimeInterval) throws -> [Float] {
        guard urls.indices.contains(part) else { return [] }
        let span = parts[part]
        // An unreadable part is a gap: silence of the right length keeps later timestamps true.
        if span.isGap {
            let count = Int(max(0, min(to, span.end) - max(from, span.offset)) * Self.targetRate)
            return [Float](repeating: 0, count: count)
        }
        let file = try AVAudioFile(forReading: urls[part])
        let inFormat = file.processingFormat
        let rate = inFormat.sampleRate
        let startFrame = AVAudioFramePosition(max(0, (from - span.offset) * rate))
        let endFrame = min(file.length, AVAudioFramePosition(max(0, (to - span.offset) * rate)))
        guard endFrame > startFrame else { return [] }
        file.framePosition = startFrame
        let frameCount = AVAudioFrameCount(endFrame - startFrame)
        guard let input = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: frameCount) else {
            throw WhispererErrorCode.asrFailed
        }
        try file.read(into: input, frameCount: frameCount)
        return try Self.convertTo16kMono(input)
    }

    static func convertTo16kMono(_ input: AVAudioPCMBuffer) throws -> [Float] {
        guard let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: targetRate,
                                            channels: 1, interleaved: false) else { throw WhispererErrorCode.asrFailed }
        let inFormat = input.format
        if inFormat.sampleRate == targetRate, inFormat.channelCount == 1,
           inFormat.commonFormat == .pcmFormatFloat32, let data = input.floatChannelData {
            return Array(UnsafeBufferPointer(start: data[0], count: Int(input.frameLength)))
        }
        guard let converter = AVAudioConverter(from: inFormat, to: outFormat) else { throw WhispererErrorCode.asrFailed }
        let ratio = targetRate / inFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(input.frameLength) * ratio) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { throw WhispererErrorCode.asrFailed }
        let feeder = OneShotFeeder(input)
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in feeder.next(outStatus) }
        if status == .error {
            Logger.error("Audio conversion failed: \(error?.localizedDescription ?? "unknown")", subsystem: .transcription)
            throw WhispererErrorCode.asrFailed
        }
        guard let data = output.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: data[0], count: Int(output.frameLength)))
    }
}

/// Hands the converter its single input buffer once, then reports end of stream.
nonisolated private final class OneShotFeeder: @unchecked Sendable {
    private var buffer: AVAudioPCMBuffer?
    init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
    func next(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        guard let b = buffer else { status.pointee = .endOfStream; return nil }
        buffer = nil
        status.pointee = .haveData
        return b
    }
}

/// RMS gate used when the Silero VAD model is not on disk (it is a separate download).
nonisolated enum EnergyGate {
    static func hasSpeech(_ samples: [Float], threshold: Float = 0.004) -> Bool {
        guard !samples.isEmpty else { return false }
        // Any 0.5 s block above the threshold counts.
        let block = 8_000
        var i = 0
        while i < samples.count {
            let end = min(samples.count, i + block)
            var sum: Float = 0
            for j in i..<end { sum += samples[j] * samples[j] }
            if (sum / Float(end - i)).squareRoot() > threshold { return true }
            i = end
        }
        return false
    }
}
