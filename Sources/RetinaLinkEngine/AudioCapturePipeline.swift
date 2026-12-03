import AudioToolbox
import CoreAudio
import Foundation
import RetinaLinkCore

// Hardware setup and listener callbacks run on the control queue. The IOProc
// only reads PCM, and hands packets to a bounded network delivery queue.
final class AudioCapturePipeline: @unchecked Sendable {
    private let control = DispatchQueue(label: "RetinaLink.audio.capture")
    private var capture: Capture?
    private var defaultObservation: AudioPropertyObservation?
    private var outputObservations: [AudioPropertyObservation] = []
    private var output: AudioOutputDevice?
    private var lastControl: AudioControl?

    func start(onPacket: @escaping @Sendable (AudioPacket) -> Void,
               onControl: @escaping @Sendable (AudioControl) -> Void,
               onError: @escaping @Sendable (Error) -> Void) {
        control.async { [self] in
            stopCapture()
            do {
                let capture = try Capture(onPacket: onPacket)
                self.capture = capture
                defaultObservation = AudioPropertyObservation(id: AudioOutputDevice.system,
                    property: AudioOutputDevice.defaultProperty, queue: control) { [weak self, weak capture] in
                    guard let self, let capture, self.capture === capture else { return }
                    self.observeOutput(capture: capture, send: onControl)
                }
                observeOutput(capture: capture, send: onControl)
                try capture.start()
            } catch {
                stopCapture()
                onError(error)
            }
        }
    }

    func stop() { control.async { [self] in stopCapture() } }

    private func observeOutput(capture: Capture, send: @escaping @Sendable (AudioControl) -> Void) {
        outputObservations.forEach { $0.remove() }
        output = AudioOutputDevice.current
        outputObservations = output.map { device in
            device.properties.compactMap { property in
                AudioPropertyObservation(id: device.id, property: property, queue: control) { [weak self, weak capture] in
                    guard let self, let capture, self.capture === capture else { return }
                    self.publishControl(send)
                }
            }
        } ?? []
        publishControl(send)
    }

    private func publishControl(_ send: @Sendable (AudioControl) -> Void) {
        let message = AudioControl(active: true, muted: output?.muted ?? false, volume: output?.volume ?? 1)
        guard message != lastControl else { return }
        lastControl = message
        send(message)
    }

    private func stopCapture() {
        defaultObservation?.remove()
        defaultObservation = nil
        outputObservations.forEach { $0.remove() }
        outputObservations.removeAll()
        output = nil
        lastControl = nil
        capture?.stop()
        capture = nil
    }

    deinit { stopCapture() }

    private final class Capture: @unchecked Sendable {
        private var tap = AudioObjectID(kAudioObjectUnknown)
        private var aggregate = AudioDeviceID(kAudioObjectUnknown)
        private var proc: AudioDeviceIOProcID?
        private var running = false
        private let io = DispatchQueue(label: "RetinaLink.audio.tap", qos: .userInteractive)
        private let packetizer: CapturePCM

        init(onPacket: @escaping @Sendable (AudioPacket) -> Void) throws {
            // Check the installed bundle declaration before invoking a HAL
            // function that can request System Audio Recording permission.
            guard Bundle.main.object(forInfoDictionaryKey: "NSAudioCaptureUsageDescription") as? String != nil else {
                throw RetinaLinkError.operation("This build lacks the System Audio Recording usage description")
            }
            packetizer = CapturePCM(onPacket: onPacket)
            do {
                var pid = getpid()
                var address = AudioOutputDevice.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
                var processID = AudioObjectID(kAudioObjectUnknown)
                var size = UInt32(MemoryLayout<AudioObjectID>.size)
                try Self.check(AudioObjectGetPropertyData(AudioOutputDevice.system, &address,
                    UInt32(MemoryLayout.size(ofValue: pid)), &pid, &size, &processID), "Find RetinaLink audio process")
                guard processID != kAudioObjectUnknown else {
                    throw RetinaLinkError.operation("Could not find the RetinaLink audio process")
                }
                let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [processID])
                description.name = "RetinaLink Audio"
                description.isPrivate = true
                description.muteBehavior = .mutedWhenTapped
                try Self.check(AudioHardwareCreateProcessTap(description, &tap), "Create system audio tap")
                var format = AudioStreamBasicDescription()
                guard let tapFormat = AudioOutputDevice.read(tap, AudioOutputDevice.address(kAudioTapPropertyFormat), format) else {
                    throw RetinaLinkError.operation("Could not read the system audio tap format")
                }
                format = tapFormat
                guard format.mFormatID == kAudioFormatLinearPCM, format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                      format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0, format.mBitsPerChannel == 32,
                      format.mChannelsPerFrame == 2, format.mSampleRate.isFinite, format.mSampleRate > 0,
                      format.mBytesPerFrame == (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0 ? 4 : 8)
                else { throw RetinaLinkError.operation("The system audio tap did not provide Float32 stereo") }
                packetizer.rate = format.mSampleRate
                let properties: [String: Any] = [
                    kAudioAggregateDeviceUIDKey: UUID().uuidString,
                    kAudioAggregateDeviceNameKey: "RetinaLink Audio",
                    kAudioAggregateDeviceIsPrivateKey: true,
                    kAudioAggregateDeviceTapAutoStartKey: true,
                    kAudioAggregateDeviceTapListKey: [[
                        kAudioSubTapUIDKey: description.uuid.uuidString,
                        kAudioSubTapDriftCompensationKey: true,
                    ]],
                ]
                try Self.check(AudioHardwareCreateAggregateDevice(properties as CFDictionary, &aggregate),
                               "Create private audio device")
                try Self.check(AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, io) { [packetizer] _, input, time, _, _ in
                    let stamp = time.pointee
                    let ns = stamp.mFlags.contains(.hostTimeValid)
                        ? AudioConvertHostTimeToNanos(stamp.mHostTime) : DispatchTime.now().uptimeNanoseconds
                    packetizer.receive(input, timestamp: ns)
                }, "Register audio capture callback")
            } catch {
                stop()
                throw error
            }
        }

        func start() throws {
            guard let proc else { throw RetinaLinkError.operation("Audio capture callback is unavailable") }
            try Self.check(AudioDeviceStart(aggregate, proc), "Start system audio capture")
            running = true
        }

        func stop() {
            if let proc {
                if running { AudioDeviceStop(aggregate, proc) }
                AudioDeviceDestroyIOProcID(aggregate, proc)
                self.proc = nil
            }
            if aggregate != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregate) }
            if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
            aggregate = kAudioObjectUnknown
            tap = kAudioObjectUnknown
            running = false
        }

        private static func check(_ status: OSStatus, _ operation: String) throws {
            guard status == noErr else { throw RetinaLinkError.operation("\(operation) failed (\(status))") }
        }

        deinit { stop() }
    }
}

private final class CapturePCM: @unchecked Sendable {
    private let onPacket: @Sendable (AudioPacket) -> Void
    private let deliveries = DispatchSemaphore(value: 4)
    private var chunk = [Int16](repeating: 0, count: 960)
    private var frames = 0
    private var sequence: UInt64 = 0
    private var chunkTimestamp: UInt64 = 0
    private var previous: (Float, Float)?
    private var phase: Double = 0
    var rate = 48_000.0

    init(onPacket: @escaping @Sendable (AudioPacket) -> Void) { self.onPacket = onPacket }

    func receive(_ input: UnsafePointer<AudioBufferList>, timestamp: UInt64) {
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let first = list.first, let data = first.mData?.assumingMemoryBound(to: Float.self) else { return }
        let right: UnsafePointer<Float>
        let stride: Int
        let count: Int
        if first.mNumberChannels == 2 {
            right = UnsafePointer(data + 1)
            stride = 2
            count = Int(first.mDataByteSize) / 8
        } else {
            guard first.mNumberChannels == 1, list.count == 2, list[1].mNumberChannels == 1,
                  let other = list[1].mData?.assumingMemoryBound(to: Float.self) else { return }
            right = UnsafePointer(other)
            stride = 1
            count = Int(min(first.mDataByteSize, list[1].mDataByteSize)) / 4
        }
        if rate == 48_000 {
            for frame in 0..<count {
                append(data[frame * stride], right[frame * stride], timestamp + UInt64(frame) * 1_000_000_000 / 48_000)
            }
        } else {
            let step = rate / 48_000
            for frame in 0..<count {
                let next = (data[frame * stride], right[frame * stride])
                if let previous {
                    while phase < 1 {
                        let blend = Float(phase)
                        let offset = (Double(frame) - 1 + phase) * 1_000_000_000 / rate
                        let time = offset >= 0 ? timestamp + UInt64(offset) : timestamp - min(timestamp, UInt64(-offset))
                        append(previous.0 + (next.0 - previous.0) * blend,
                               previous.1 + (next.1 - previous.1) * blend, time)
                        phase += step
                    }
                    phase -= 1
                }
                previous = next
            }
        }
    }

    private func append(_ left: Float, _ right: Float, _ timestamp: UInt64) {
        if frames == 0 { chunkTimestamp = timestamp }
        chunk[frames * 2] = Self.quantize(left)
        chunk[frames * 2 + 1] = Self.quantize(right)
        frames += 1
        guard frames == 480 else { return }
        frames = 0
        sequence &+= 1
        guard deliveries.wait(timeout: .now()) == .success else { return }
        let bytes = chunk.withUnsafeBytes { Data($0) }
        let packet = AudioPacket(sequence: sequence, timestampNs: chunkTimestamp, sampleRate: 48_000,
                                 channels: 2, pcmBytes: bytes)
        AudioNetworkQueue.queue.async { [onPacket, deliveries] in
            defer { deliveries.signal() }
            onPacket(packet)
        }
    }

    private static func quantize(_ value: Float) -> Int16 {
        guard value.isFinite else { return 0 }
        return Int16(clamping: Int((max(-1, min(1, value)) * 32_768).rounded())).littleEndian
    }
}
