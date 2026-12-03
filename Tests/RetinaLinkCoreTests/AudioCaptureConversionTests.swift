import Foundation
import RetinaLinkEngine
import XCTest

final class AudioCaptureConversionTests: XCTestCase {
    func test44k1StereoConversionProducesContinuous48kPackets() throws {
        let capture = try CapturePCM(rate: 44_100)
        var packets = [Data]()
        for _ in 0..<20 {
            let left = [Float](repeating: 0.25, count: 441)
            let right = [Float](repeating: -0.125, count: 441)
            left.withUnsafeBufferPointer { l in
                right.withUnsafeBufferPointer { r in
                    XCTAssertEqual(capture.ring.write(left: l.baseAddress!, right: r.baseAddress!, stride: 1, frames: 441),
                                   441)
                }
            }
            let result = try capture.drain { bytes, _ in packets.append(bytes) }
            XCTAssertEqual(result.frames, 441)
            XCTAssertTrue(result.hasSignal)
        }
        // A streaming sample rate converter may hold back one partial
        // packet while it retains filter history.
        XCTAssertTrue((19...20).contains(packets.count), "Output packets: \(packets.count)")
        for pcm in packets.dropFirst().dropLast() {
            XCTAssertEqual(pcm.count, 1_920)
            let error = pcm.withUnsafeBytes { bytes in
                (0..<480).reduce(0) { worst, frame in
                    let l = Int(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: frame * 4, as: Int16.self)))
                    let r = Int(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: frame * 4 + 2, as: Int16.self)))
                    return max(worst, abs(l - 8192), abs(r + 4096))
                }
            }
            XCTAssertLessThanOrEqual(error, 2)
        }
    }
}
