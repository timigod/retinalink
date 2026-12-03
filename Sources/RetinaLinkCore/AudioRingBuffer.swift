import Foundation
import Synchronization

/// Stereo PCM at 48 kHz. The owner serializes access. All render storage is
/// allocated at initialization, and reads only write into caller-owned buffers.
public struct AudioRingBuffer: Sendable {
    public static let capacity = 7_680
    public static let preRoll = 960
    public static let driftLimit = 3_840
    public static let targetFill = 1_440
    public static let fadeFrames = 96

    private var samples = [Int16](repeating: 0, count: capacity * 2)
    private var head = 0
    private var playing = false
    private var stopping = false
    private var fade = 0
    private var tailFade = 0
    private var lastLeft: Float = 0
    private var lastRight: Float = 0
    private var fromLeft: Float = 0
    private var fromRight: Float = 0
    public private(set) var bufferedFrames = 0

    public init() {}

    /// Appends stereo little-endian Int16 data. Partial frames are ignored.
    public mutating func write(_ pcm: Data) {
        guard !stopping, pcm.count >= 4 else { return }
        let incoming = pcm.count / 4
        let keeping = min(incoming, Self.capacity)
        let total = bufferedFrames + keeping
        if total > Self.capacity {
            discard(total - Self.capacity)
        }
        pcm.withUnsafeBytes { bytes in
            let tail = (head + bufferedFrames) % Self.capacity
            for index in 0..<keeping {
                let offset = (incoming - keeping + index) * 4
                let destination = ((tail + index) % Self.capacity) * 2
                samples[destination] = Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: Int16.self))
                samples[destination + 1] = Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + 2, as: Int16.self))
            }
        }
        bufferedFrames += keeping
        if bufferedFrames > Self.driftLimit {
            discard(bufferedFrames - Self.targetFill)
            if playing {
                fromLeft = lastLeft
                fromRight = lastRight
                fade = Self.fadeFrames
            }
        }
    }

    public mutating func render(left: UnsafeMutableBufferPointer<Float>, right: UnsafeMutableBufferPointer<Float>) {
        precondition(left.count == right.count)
        for frame in left.indices {
            if !stopping && !playing && tailFade == 0 && bufferedFrames >= Self.preRoll {
                playing = true
                fade = Self.fadeFrames
                fromLeft = 0
                fromRight = 0
            }
            if playing && bufferedFrames == 0 {
                beginTail()
            }
            if playing {
                let newLeft = Float(samples[head * 2]) / 32_768
                let newRight = Float(samples[head * 2 + 1]) / 32_768
                discard(1)
                if fade > 0 {
                    let blend = Float(Self.fadeFrames - fade + 1) / Float(Self.fadeFrames)
                    lastLeft = fromLeft + (newLeft - fromLeft) * blend
                    lastRight = fromRight + (newRight - fromRight) * blend
                    fade -= 1
                } else {
                    lastLeft = newLeft
                    lastRight = newRight
                }
            } else if tailFade > 0 {
                tailFade -= 1
                let gain = Float(tailFade) / Float(Self.fadeFrames)
                lastLeft = fromLeft * gain
                lastRight = fromRight * gain
            } else {
                lastLeft = 0
                lastRight = 0
            }
            left[frame] = lastLeft
            right[frame] = lastRight
        }
    }

    public mutating func fadeOut() {
        stopping = true
        bufferedFrames = 0
        beginTail()
    }

    public mutating func reset() {
        head = 0
        bufferedFrames = 0
        playing = false
        stopping = false
        fade = 0
        tailFade = 0
        lastLeft = 0
        lastRight = 0
        fromLeft = 0
        fromRight = 0
    }

    private mutating func beginTail() {
        playing = false
        fromLeft = lastLeft
        fromRight = lastRight
        tailFade = Self.fadeFrames
    }

    private mutating func discard(_ count: Int) {
        head = (head + count) % Self.capacity
        bufferedFrames -= count
    }
}


// Both the hardware and the loopback render from owned, preallocated storage.
package final class RealtimeAudioRenderBuffer: Sendable {
    package let ring: Mutex<AudioRingBuffer>

    package init(_ initial: AudioRingBuffer = AudioRingBuffer()) {
        ring = Mutex(initial)
    }

    /// Core Audio must never wait for a producer writing PCM.
    @discardableResult
    package func render(left: UnsafeMutableBufferPointer<Float>, right: UnsafeMutableBufferPointer<Float>) -> Bool {
        let rendered = ring.withLockIfAvailable { ring in
            ring.render(left: left, right: right)
            return true
        }
        if rendered == true { return true }
        for index in left.indices { left[index] = 0 }
        for index in right.indices { right[index] = 0 }
        return false
    }
}
