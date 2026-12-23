//
//  CaptureTestSupport.swift
//  WhispererIOSTests
//

import AVFoundation
import Foundation
@testable import WhispererIOS

nonisolated enum CaptureTestSupport {
    static func tempDirectory(_ label: String = "Capture") -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func sine(frames: Int, rate: Double, frequency: Double = 440, amplitude: Float = 0.3, phase: Int = 0) -> [Float] {
        (0..<frames).map { i in amplitude * Float(sin(2 * .pi * frequency * Double(i + phase) / rate)) }
    }

    /// A PCM or compressed file written through AVAudioFile from a sine wave.
    static func writeTone(to url: URL, seconds: Double, rate: Double = 44_100, channels: AVAudioChannelCount = 2,
                          settings extra: [String: Any]? = nil) throws {
        var settings: [String: Any] = extra ?? [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        settings[AVSampleRateKey] = rate
        settings[AVNumberOfChannelsKey] = channels
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        let total = Int(seconds * rate)
        let chunk = 4096
        var written = 0
        while written < total {
            let n = min(chunk, total - written)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n))!
            buffer.frameLength = AVAudioFrameCount(n)
            let tone = sine(frames: n, rate: rate, phase: written)
            for ch in 0..<Int(format.channelCount) {
                buffer.floatChannelData![ch].update(from: tone, count: n)
            }
            try file.write(from: buffer)
            written += n
        }
    }

    static func frames(of url: URL) throws -> (frames: AVAudioFramePosition, rate: Double, channels: AVAudioChannelCount) {
        let file = try AVAudioFile(forReading: url)
        return (file.length, file.fileFormat.sampleRate, file.fileFormat.channelCount)
    }
}

/// Thread-safe event collector for writer callbacks (delivered on the writer queue).
nonisolated final class EventLog<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func append(_ item: T) { lock.lock(); items.append(item); lock.unlock() }
    var all: [T] { lock.lock(); defer { lock.unlock() }; return items }
}
