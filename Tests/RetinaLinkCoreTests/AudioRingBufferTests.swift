import Foundation
import RetinaLinkCore
import XCTest

final class AudioRingBufferTests: XCTestCase {
    func testRoundTripWaitsForPreRollAndFadesIn() {
        var ring = AudioRingBuffer()
        ring.write(pcm(480, left: 16_384, right: -8_192))
        XCTAssertEqual(render(&ring, 32).left, [Float](repeating: 0, count: 32))
        XCTAssertEqual(ring.bufferedFrames, 480)
        ring.write(pcm(480, left: 16_384, right: -8_192))
        let output = render(&ring, 480)
        XCTAssertEqual(output.left[0], 0.5 / 96, accuracy: 0.000001)
        XCTAssertEqual(output.right[0], -0.25 / 96, accuracy: 0.000001)
        XCTAssertEqual(output.left[95], 0.5)
        XCTAssertEqual(output.right[479], -0.25)
        XCTAssertEqual(ring.bufferedFrames, 480)
    }

    func testUnderrunFadesOutThenRequiresAnotherPreRoll() {
        var ring = AudioRingBuffer()
        ring.write(pcm(960, left: 16_384, right: -8_192))
        let output = render(&ring, 1_058)
        XCTAssertEqual(output.left[959], 0.5)
        XCTAssertEqual(output.left[960], 0.5 * 95 / 96, accuracy: 0.000001)
        XCTAssertEqual(output.right[1_007], -0.125)
        XCTAssertEqual(output.left[1_055], 0)
        ring.write(pcm(480, left: 16_384, right: -8_192))
        XCTAssertEqual(render(&ring, 16).left, [Float](repeating: 0, count: 16))
        ring.write(pcm(480, left: 16_384, right: -8_192))
        XCTAssertEqual(render(&ring, 96).left[95], 0.5)
    }

    func testOverflowAndDriftRetainNewestFrames() {
        var ring = AudioRingBuffer()
        ring.write(pcm(3_840, left: 8_192, right: 8_192))
        XCTAssertEqual(ring.bufferedFrames, 3_840)
        ring.write(pcm(2_000, left: 16_384, right: -16_384))
        XCTAssertEqual(ring.bufferedFrames, 1_440)
        XCTAssertEqual(render(&ring, 96).right[95], -0.5)
        ring.write(pcm(9_000, left: 24_576, right: -24_576))
        XCTAssertEqual(ring.bufferedFrames, 1_440)
        let output = render(&ring, 96)
        XCTAssertEqual(output.left[0], 0.5 + 0.25 / 96, accuracy: 0.000001)
        XCTAssertEqual(output.left[95], 0.75)
        XCTAssertEqual(output.right[95], -0.75)
    }

    func testStopFadesAndResetRestartsWithSilence() {
        var ring = AudioRingBuffer()
        ring.write(pcm(1_200, left: 16_384, right: -16_384))
        _ = render(&ring, 100)
        ring.fadeOut()
        ring.write(pcm(960, left: 16_384, right: -16_384))
        let tail = render(&ring, 100)
        XCTAssertEqual(tail.left[47], 0.25)
        XCTAssertEqual(tail.right[95], 0)
        XCTAssertEqual(ring.bufferedFrames, 0)
        ring.reset()
        XCTAssertEqual(render(&ring, 1).left[0], 0)
        ring.write(pcm(960, left: 8_192, right: -8_192))
        XCTAssertEqual(render(&ring, 96).right[95], -0.25)
    }

    func testCaptureSPSCWrapsAndBoundsOverflow() {
        let ring = AudioCaptureRing(capacity: 4)
        let input: [Float] = [1, -1, 2, -2, 3, -3, 4, -4, 5, -5]
        input.withUnsafeBufferPointer { pcm in
            XCTAssertEqual(ring.write(left: pcm.baseAddress!, right: pcm.baseAddress! + 1, stride: 2, frames: 5,
                                      timestampNs: 500, nanosecondsPerFrame: 20), 4)
        }
        let left = UnsafeMutablePointer<Float>.allocate(capacity: 4)
        let right = UnsafeMutablePointer<Float>.allocate(capacity: 4)
        defer { left.deallocate(); right.deallocate() }
        XCTAssertEqual(ring.read(left: left, right: right, frames: 2), 2)
        XCTAssertEqual(left[1], 2)
        XCTAssertEqual(right[1], -2)
        input.withUnsafeBufferPointer { pcm in
            XCTAssertEqual(ring.write(left: pcm.baseAddress! + 8, right: pcm.baseAddress! + 9, stride: 2, frames: 1), 1)
        }
        var timestamp: UInt64 = 0
        XCTAssertEqual(ring.read(left: left, right: right, frames: 4, firstTimestamp: &timestamp), 3)
        XCTAssertEqual(timestamp, 540)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: left, count: 3)), [3, 4, 5])
        XCTAssertEqual(Array(UnsafeBufferPointer(start: right, count: 3)), [-3, -4, -5])
        XCTAssertEqual(ring.read(left: left, right: right, frames: 4), 0)
    }

    func testRealtimeRenderReturnsSilenceWhenProducerHoldsLock() {
        let buffer = RealtimeAudioRenderBuffer()
        let producerEntered = DispatchSemaphore(value: 0)
        let releaseProducer = DispatchSemaphore(value: 0)
        let producer = DispatchGroup()
        producer.enter()
        DispatchQueue.global().async {
            buffer.ring.withLock { _ in
                producerEntered.signal()
                _ = releaseProducer.wait(timeout: .now() + .seconds(2))
            }
            producer.leave()
        }
        defer {
            releaseProducer.signal()
            producer.wait()
        }
        XCTAssertEqual(producerEntered.wait(timeout: .now() + .seconds(2)), .success)
        var left: [Float] = [1, 1]
        var right: [Float] = [1, 1]
        let rendered = left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in buffer.render(left: l, right: r) }
        }
        XCTAssertFalse(rendered)
        XCTAssertEqual(left, [0, 0])
        XCTAssertEqual(right, [0, 0])
    }

    private func pcm(_ frames: Int, left: Int16, right: Int16) -> Data {
        var bytes = Data(capacity: frames * 4)
        for _ in 0..<frames {
            bytes.append(UInt8(truncatingIfNeeded: left))
            bytes.append(UInt8(truncatingIfNeeded: left >> 8))
            bytes.append(UInt8(truncatingIfNeeded: right))
            bytes.append(UInt8(truncatingIfNeeded: right >> 8))
        }
        return bytes
    }

    private func render(_ ring: inout AudioRingBuffer, _ frames: Int) -> (left: [Float], right: [Float]) {
        var left = [Float](repeating: -1, count: frames)
        var right = left
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in ring.render(left: l, right: r) }
        }
        return (left, right)
    }
}
