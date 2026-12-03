import Synchronization

/// Single audio callback writer and single worker reader. Each side publishes
/// its cursor only after it has finished touching those slots.
package final class AudioCaptureRing: @unchecked Sendable {
    private struct Sample {
        var left: Float = 0
        var right: Float = 0
        var timestampNs: UInt64 = 0
    }

    private let capacity: Int
    private let samples: UnsafeMutablePointer<Sample>
    private let head = Atomic<Int>(0)
    private let tail = Atomic<Int>(0)

    package init(capacity: Int = 16_384) {
        precondition(capacity > 0 && capacity.nonzeroBitCount == 1)
        self.capacity = capacity
        samples = .allocate(capacity: capacity)
        samples.initialize(repeating: Sample(), count: capacity)
    }

    deinit {
        samples.deinitialize(count: capacity)
        samples.deallocate()
    }

    /// Drops incoming overflow. Only the reader may advance the read cursor.
    @discardableResult
    package func write(left: UnsafePointer<Float>, right: UnsafePointer<Float>, stride: Int, frames: Int,
                       timestampNs: UInt64 = 0, nanosecondsPerFrame: Double = 0) -> Int {
        let start = tail.load(ordering: .relaxed)
        let used = start - head.load(ordering: .acquiring)
        let count = min(frames, capacity - used)
        for index in 0..<count {
            let slot = (start + index) & (capacity - 1)
            samples[slot] = Sample(left: left[index * stride], right: right[index * stride],
                                   timestampNs: timestampNs + UInt64(Double(index) * nanosecondsPerFrame))
        }
        tail.store(start + count, ordering: .releasing)
        return count
    }

    @discardableResult
    package func read(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int,
                      firstTimestamp: UnsafeMutablePointer<UInt64>? = nil) -> Int {
        let start = head.load(ordering: .relaxed)
        let count = min(frames, tail.load(ordering: .acquiring) - start)
        if count > 0 { firstTimestamp?.pointee = samples[start & (capacity - 1)].timestampNs }
        for index in 0..<count {
            let sample = samples[(start + index) & (capacity - 1)]
            left[index] = sample.left
            right[index] = sample.right
        }
        head.store(start + count, ordering: .releasing)
        return count
    }
}
