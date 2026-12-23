//
//  CaptureRingBuffer.swift
//  WhispererIOS
//
//  Single-producer / single-consumer hand-off from the audio tap to the writer queue.
//
//  The producer (audio thread) never allocates, locks or does I/O: it mixes the tap buffer down to
//  mono into a preallocated slot and publishes it with one atomic store. When every slot is full
//  the audio is dropped and the dropped frame count travels with the next slot that gets through,
//  so the consumer knows exactly where the gap is and how long it was (spec §5: never lose audio
//  silently). Storage is preallocated once: `slotCount × slotCapacity` floats (4 MB by default,
//  ~21 s at 48 kHz of writer stall before anything is dropped).
//

import Accelerate
import AVFAudio
import Foundation
import Synchronization

nonisolated final class CaptureRingBuffer: @unchecked Sendable {
    let slotCapacity: Int
    let slotCount: Int

    private let samples: UnsafeMutablePointer<Float>
    private let frames: UnsafeMutablePointer<Int>
    private let droppedBefore: UnsafeMutablePointer<Int>
    /// Slots published (monotonic). Written by the producer only.
    private let head = Atomic<Int>(0)
    /// Slots consumed (monotonic). Written by the consumer only.
    private let tail = Atomic<Int>(0)
    /// Frames dropped and not yet attached to a slot. Producer-private while the tap is installed.
    private var pendingDropped = 0
    /// Highest RMS since the meter last read it, as Float bits.
    private let peakRMSBits = Atomic<UInt32>(0)
    /// Total frames ever dropped (diagnostics).
    let droppedFramesTotal = Atomic<Int>(0)

    init(slotCapacity: Int = 8_192, slotCount: Int = 128) {
        self.slotCapacity = slotCapacity
        self.slotCount = slotCount
        samples = .allocate(capacity: slotCapacity * slotCount)
        samples.initialize(repeating: 0, count: slotCapacity * slotCount)
        frames = .allocate(capacity: slotCount)
        frames.initialize(repeating: 0, count: slotCount)
        droppedBefore = .allocate(capacity: slotCount)
        droppedBefore.initialize(repeating: 0, count: slotCount)
    }

    deinit {
        samples.deallocate()
        frames.deallocate()
        droppedBefore.deallocate()
    }

    // MARK: - Producer (audio thread)

    /// Mixes `buffer` to mono and enqueues it. Real-time safe.
    func write(_ buffer: AVAudioPCMBuffer) {
        let count = Int(buffer.frameLength)
        guard count > 0, let channels = buffer.floatChannelData else { return }
        let channelCount = Int(buffer.format.channelCount)
        let stride = buffer.stride
        let interleaved = buffer.format.isInterleaved

        var offset = 0
        while offset < count {
            let chunk = min(slotCapacity, count - offset)
            let h = head.load(ordering: .relaxed)
            let t = tail.load(ordering: .acquiring)
            guard h - t < slotCount else {
                drop(count - offset)
                break
            }
            let slot = h % slotCount
            let dst = samples + slot * slotCapacity
            if interleaved {
                let src = channels[0] + offset * stride
                // Interleaved: average every channel of each frame.
                var scale = 1 / Float(max(channelCount, 1))
                vDSP_vsmul(src, vDSP_Stride(stride), &scale, dst, 1, vDSP_Length(chunk))
                for ch in 1..<max(channelCount, 1) {
                    vDSP_vsma(src + ch, vDSP_Stride(stride), &scale, dst, 1, dst, 1, vDSP_Length(chunk))
                }
            } else if channelCount <= 1 {
                dst.update(from: channels[0] + offset, count: chunk)
            } else {
                var scale = 1 / Float(channelCount)
                vDSP_vsmul(channels[0] + offset, 1, &scale, dst, 1, vDSP_Length(chunk))
                for ch in 1..<channelCount {
                    vDSP_vsma(channels[ch] + offset, 1, &scale, dst, 1, dst, 1, vDSP_Length(chunk))
                }
            }
            frames[slot] = chunk
            droppedBefore[slot] = pendingDropped
            pendingDropped = 0
            head.store(h + 1, ordering: .releasing)
            meter(dst, count: chunk)
            offset += chunk
        }
    }

    /// Enqueues mono float samples (tests and synthetic sources). Real-time safe.
    func write(mono src: UnsafeBufferPointer<Float>) {
        guard let base = src.baseAddress else { return }
        var offset = 0
        while offset < src.count {
            let chunk = min(slotCapacity, src.count - offset)
            let h = head.load(ordering: .relaxed)
            let t = tail.load(ordering: .acquiring)
            guard h - t < slotCount else {
                drop(src.count - offset)
                break
            }
            let slot = h % slotCount
            let dst = samples + slot * slotCapacity
            dst.update(from: base + offset, count: chunk)
            frames[slot] = chunk
            droppedBefore[slot] = pendingDropped
            pendingDropped = 0
            head.store(h + 1, ordering: .releasing)
            meter(dst, count: chunk)
            offset += chunk
        }
    }

    private func drop(_ count: Int) {
        pendingDropped += count
        droppedFramesTotal.add(count, ordering: .relaxed)
    }

    private func meter(_ p: UnsafePointer<Float>, count: Int) {
        var rms: Float = 0
        vDSP_rmsqv(p, 1, &rms, vDSP_Length(count))
        var current = peakRMSBits.load(ordering: .relaxed)
        while Float(bitPattern: current) < rms {
            let (exchanged, original) = peakRMSBits.compareExchange(
                expected: current, desired: rms.bitPattern, ordering: .relaxed)
            if exchanged { break }
            current = original
        }
    }

    // MARK: - Consumer (writer queue)

    /// Hands every published slot to `body` in order, with the frames dropped just before it.
    /// Returns the number of frames read.
    @discardableResult
    func drain(_ body: (UnsafeBufferPointer<Float>, _ droppedBefore: Int) -> Void) -> Int {
        var t = tail.load(ordering: .relaxed)
        let h = head.load(ordering: .acquiring)
        var total = 0
        while t < h {
            let slot = t % slotCount
            let n = frames[slot]
            body(UnsafeBufferPointer(start: samples + slot * slotCapacity, count: n), droppedBefore[slot])
            total += n
            t += 1
            tail.store(t, ordering: .releasing)
        }
        return total
    }

    /// Frames dropped after the last published slot. Call only once the producer has stopped
    /// (tap removed); returns and clears them.
    func takeTrailingDrop() -> Int {
        let n = pendingDropped
        pendingDropped = 0
        return n
    }

    /// Discards everything queued. Producer must be stopped.
    func reset() {
        tail.store(head.load(ordering: .acquiring), ordering: .releasing)
        pendingDropped = 0
    }

    // MARK: - Meter (any thread)

    /// Highest RMS (linear) since the last call.
    func takePeakRMS() -> Float {
        Float(bitPattern: peakRMSBits.exchange(0, ordering: .relaxed))
    }
}
