import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
import RetinaLinkCore

// Hardware changes and conversion are serialized here. The HAL callback only
// copies samples to fixed storage and never calls into this queue.
final class AudioCapturePipeline: @unchecked Sendable {
    private let worker = DispatchQueue(label: "RetinaLink.audio.worker", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private var monitor: AudioActivityMonitor?
    private var defaultObservation: AudioPropertyObservation?
    private var outputObservations: [AudioPropertyObservation] = []
    private var output: AudioOutputDevice?
    private var guardState = AudioGuardState()
    private var capture: HardwareTap?
    private var captureDevice: AudioOutputDevice?
    private var lastControl: AudioControl?
    private var lastStatus: AudioRoutingStatus?
    private var failure: AudioRoutingStatus?
    private var outputIsRunning = false
    private var lastCapturedSamples: UInt64 = 0
    private var nextPoll: UInt64 = 0
    private var sequence: UInt64 = 0
    private var canCapture: (@Sendable () -> Bool)?
    private var sendPacket: (@Sendable (AudioPacket) -> Void)?
    private var sendControl: (@Sendable (AudioControl) -> Void)?
    private var publishStatus: (@Sendable (AudioRoutingStatus) -> Void)?

    func start(canCapture: @escaping @Sendable () -> Bool,
               onPacket: @escaping @Sendable (AudioPacket) -> Void,
               onControl: @escaping @Sendable (AudioControl) -> Void,
               onStatus: @escaping @Sendable (AudioRoutingStatus) -> Void) {
        worker.async { [self] in
            stopMonitoring()
            guard canCapture() else { return }
            self.canCapture = canCapture
            sendPacket = onPacket
            sendControl = onControl
            publishStatus = onStatus
            monitor = AudioActivityMonitor(queue: worker) { [weak self] in self?.evaluate() }
            defaultObservation = AudioPropertyObservation(id: AudioOutputDevice.system,
                property: AudioOutputDevice.defaultProperty, queue: worker) { [weak self] in self?.evaluate() }
            let timer = DispatchSource.makeTimerSource(queue: worker)
            timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in self?.tick() }
            self.timer = timer
            timer.resume()
            evaluate()
        }
    }

    func stop() {
        worker.sync { stopMonitoring() }
    }

    func reevaluate(retryPermission: Bool = false) {
        worker.async { [self] in
            if retryPermission, failure == .permissionRequired { failure = nil }
            monitor?.refresh()
            evaluate()
        }
    }

    private func tick() {
        guard canCapture?() == true else { stopMonitoring(); return }
        let now = DispatchTime.now().uptimeNanoseconds
        if now >= nextPoll {
            nextPoll = now + 100_000_000
            monitor?.refresh()
            evaluate()
        }
        guard let capture else { return }
        do {
            let reading = try capture.pcm.drain { [self] bytes, timestamp in
                sequence &+= 1
                status(.streaming)
                sendPacket?(AudioPacket(sequence: sequence, timestampNs: timestamp, sampleRate: 48_000,
                                        channels: 2, pcmBytes: bytes))
            }
            if reading.frames > 0 {
                lastCapturedSamples = now
            } else if outputIsRunning, now >= lastCapturedSamples + 2_000_000_000 {
                setFailure(.unavailable("The speaker tap stopped delivering audio."))
                return
            }
            if guardState.observesSilence(outputActive: outputIsRunning, containsSignal: reading.hasSignal,
                                           frames: reading.frames, sampleRate: capture.pcm.sampleRate) {
                setFailure(.permissionRequired)
            }
        } catch {
            setFailure(.unavailable(error.localizedDescription))
        }
    }

    private func evaluate() {
        guard canCapture?() == true else { stopMonitoring(); return }
        guard let monitor else { return }
        let current = AudioOutputDevice.current
        let builtInSpeakers = current?.isBuiltInSpeakers == true
        if capture != nil, current != captureDevice || !builtInSpeakers {
            stopTap()
        }
        if current != output {
            outputObservations.forEach { $0.remove() }
            output = current
            outputObservations = current.map { device in
                device.properties.compactMap { property in
                    AudioPropertyObservation(id: device.id, property: property, queue: worker) { [weak self] in
                        self?.evaluate()
                    }
                }
            } ?? []
        }

        let activity = monitor.read()
        if activity.inputActive || !activity.readable { stopTap() }
        if outputIsRunning != activity.outputActive {
            guardState.resetSignal()
            lastCapturedSamples = DispatchTime.now().uptimeNanoseconds
        }
        outputIsRunning = activity.outputActive
        let outputRoute: AudioGuardState.Route = current.map {
            builtInSpeakers ? .speakers : .otherOutput($0.name)
        } ?? .unavailable
        let route = guardState.route(now: DispatchTime.now().uptimeNanoseconds, inputActive: activity.inputActive,
                                    appName: AudioActivityMonitor.appName(for: activity.inputPID), output: outputRoute)
        switch route {
        case .microphone(let name): pause(.pausedForMicrophone(appName: name))
        case .otherOutput(let name): pause(.pausedForOutputDevice(deviceName: name))
        case .unavailable: pause(.unavailable("No audio output device is available."))
        case .speakers:
            guard activity.readable else { pause(.unavailable("Couldn’t check whether the microphone is in use.")); return }
            if let failure { pause(failure); return }
            guard let current else { return }
            guard let muted = current.muted else {
                pause(.unavailable("Couldn’t read the speaker mute setting."))
                return
            }
            if captureDevice != current {
                stopTap()
                startTap(device: current)
            }
            guard capture != nil else { return }
            publishControl(AudioControl(active: true, muted: muted, volume: current.volume))
        }
    }

    private func startTap(device: AudioOutputDevice) {
        do {
            let tap = try HardwareTap(device: device)
            // Verify again after allocating the tap and aggregate, before the
            // call that starts muting the hardware stream.
            monitor?.refresh()
            guard canCapture?() == true, let activity = monitor?.read(), activity.readable, !activity.inputActive,
                  AudioOutputDevice.current == device, device.isBuiltInSpeakers else {
                tap.stop()
                nextPoll = 0
                return
            }
            try tap.start(queue: worker) { [weak self, weak tap] in
                guard let self, let tap, self.capture === tap else { return }
                self.stopTap()
                self.evaluate()
            }
            capture = tap
            captureDevice = device
            lastCapturedSamples = DispatchTime.now().uptimeNanoseconds
            status(.connecting)
        } catch let error as AudioTapError {
            setFailure(error.isPermissionError ? .permissionRequired : .unavailable(error.localizedDescription))
        } catch {
            setFailure(.unavailable(error.localizedDescription))
        }
    }

    private func pause(_ reason: AudioRoutingStatus) {
        stopTap()
        status(reason)
    }

    private func status(_ status: AudioRoutingStatus) {
        guard lastStatus != status else { return }
        lastStatus = status
        publishStatus?(status)
    }

    private func setFailure(_ reason: AudioRoutingStatus) {
        failure = reason
        pause(reason)
    }

    private func publishControl(_ control: AudioControl) {
        guard lastControl != control else { return }
        lastControl = control
        sendControl?(control)
    }

    private func stopTap() {
        capture?.stop()
        capture = nil
        captureDevice = nil
        guardState.resetSignal()
        if lastControl?.active == true {
            publishControl(AudioControl(active: false, muted: false, volume: nil))
        }
    }

    private func stopMonitoring() {
        timer?.cancel()
        timer = nil
        stopTap()
        monitor = nil
        defaultObservation?.remove()
        defaultObservation = nil
        outputObservations.forEach { $0.remove() }
        outputObservations.removeAll()
        output = nil
        outputIsRunning = false
        nextPoll = 0
        lastControl = nil
        lastStatus = nil
        failure = nil
        canCapture = nil
        sendPacket = nil
        sendControl = nil
        publishStatus = nil
    }

    deinit { stopMonitoring() }
}

private struct AudioTapError: LocalizedError {
    let operation: String
    let status: OSStatus

    var isPermissionError: Bool {
        status == OSStatus(kAudioDevicePermissionsError) || status == kAudioUnitErr_Unauthorized
    }
    var errorDescription: String? { "\(operation) failed (\(status))." }

    static func check(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else { throw Self(operation: operation, status: status) }
    }
}

final class HardwareTap: @unchecked Sendable {
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var aggregate = AudioDeviceID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?
    private var running = false
    private var formatObservation: AudioPropertyObservation?
    let pcm: CapturePCM

    static func description(deviceUID: String, excluding processes: [AudioObjectID]) -> CATapDescription {
        let description = CATapDescription(excludingProcesses: processes, deviceUID: deviceUID, stream: 0)
        description.name = "RetinaLink Audio"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        return description
    }

    init(device: AudioOutputDevice) throws {
        guard Bundle.main.object(forInfoDictionaryKey: "NSAudioCaptureUsageDescription") as? String != nil else {
            throw RetinaLinkError.operation("This build lacks the System Audio Recording usage description.")
        }
        guard let uid = device.uid, device.isBuiltInSpeakers, let process = AudioActivityMonitor.ownProcessObject() else {
            throw RetinaLinkError.operation("Couldn’t identify the built-in speaker stream.")
        }
        let description = Self.description(deviceUID: uid, excluding: [process])
        var tap = AudioObjectID(kAudioObjectUnknown)
        try AudioTapError.check(AudioHardwareCreateProcessTap(description, &tap), "Create system audio tap")
        do {
            let property = AudioOutputDevice.address(kAudioTapPropertyFormat)
            guard let format = AudioOutputDevice.read(tap, property, AudioStreamBasicDescription()),
                  format.mFormatID == kAudioFormatLinearPCM, format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0, format.mBitsPerChannel == 32,
                  format.mChannelsPerFrame == 2, (8_000...192_000).contains(format.mSampleRate),
                  format.mBytesPerFrame == (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0 ? 4 : 8)
            else { throw RetinaLinkError.operation("The speaker tap did not provide Float32 stereo.") }
            pcm = try CapturePCM(rate: format.mSampleRate)
            self.tap = tap
        } catch {
            AudioHardwareDestroyProcessTap(tap)
            throw error
        }
        do {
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
            try AudioTapError.check(AudioHardwareCreateAggregateDevice(properties as CFDictionary, &aggregate),
                                    "Create private audio device")
            let ring = pcm.ring
            let nanosecondsPerFrame = 1_000_000_000 / pcm.sampleRate
            try AudioTapError.check(AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, nil) { _, input, time, _, _ in
                let timestamp = time.pointee.mFlags.contains(.hostTimeValid)
                    ? AudioConvertHostTimeToNanos(time.pointee.mHostTime) : DispatchTime.now().uptimeNanoseconds
                let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
                guard let first = list.first, let data = first.mData?.assumingMemoryBound(to: Float.self) else { return }
                if first.mNumberChannels == 2 {
                    ring.write(left: data, right: data + 1, stride: 2, frames: Int(first.mDataByteSize) / 8,
                               timestampNs: timestamp, nanosecondsPerFrame: nanosecondsPerFrame)
                } else if first.mNumberChannels == 1, list.count == 2, list[1].mNumberChannels == 1,
                          let right = list[1].mData?.assumingMemoryBound(to: Float.self) {
                    ring.write(left: data, right: right, stride: 1,
                               frames: Int(min(first.mDataByteSize, list[1].mDataByteSize)) / 4,
                               timestampNs: timestamp, nanosecondsPerFrame: nanosecondsPerFrame)
                }
            }, "Register audio capture callback")
        } catch {
            stop()
            throw error
        }
    }

    func start(queue: DispatchQueue, formatChanged: @escaping @Sendable () -> Void) throws {
        guard let proc else { throw RetinaLinkError.operation("Audio capture callback is unavailable.") }
        formatObservation = AudioPropertyObservation(id: tap,
            property: AudioOutputDevice.address(kAudioTapPropertyFormat), queue: queue, changed: formatChanged)
        try AudioTapError.check(AudioDeviceStart(aggregate, proc), "Start system audio capture")
        running = true
    }

    func stop() {
        formatObservation?.remove()
        formatObservation = nil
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

    deinit { stop() }
}

package final class CapturePCM {
    package let ring = AudioCaptureRing()
    let sampleRate: Double
    private let input: AVAudioPCMBuffer
    private let converted: AVAudioPCMBuffer?
    private let converter: AVAudioConverter?
    private var chunk = [Int16](repeating: 0, count: 960)
    private var frames = 0
    private var chunkTimestamp: UInt64 = 0

    package init(rate: Double) throws {
        sampleRate = rate
        let inputCapacity: AVAudioFrameCount = 2_048
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2),
              let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: inputCapacity)
        else { throw RetinaLinkError.operation("Couldn’t allocate the audio capture buffer.") }
        self.input = input
        if rate == 48_000 {
            converter = nil
            converted = nil
        } else {
            let capacity = AVAudioFrameCount(ceil(Double(inputCapacity) * 48_000 / rate)) + 64
            guard let output = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2),
                  let converter = AVAudioConverter(from: format, to: output),
                  let converted = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity)
            else { throw RetinaLinkError.operation("Couldn’t configure audio sample rate conversion.") }
            converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue
            self.converter = converter
            self.converted = converted
        }
    }

    package func drain(packet: (Data, UInt64) -> Void) throws -> (frames: Int, hasSignal: Bool) {
        let channels = input.floatChannelData!
        var timestamp: UInt64 = 0
        let count = ring.read(left: channels[0], right: channels[1], frames: Int(input.frameCapacity),
                              firstTimestamp: &timestamp)
        guard count > 0 else { return (0, false) }
        let hasSignal = (0..<count).contains {
            channels[0][$0] != 0 || channels[1][$0] != 0
        }
        input.frameLength = AVAudioFrameCount(count)

        if let converter, let converted {
            var suppliedInput = false
            var error: NSError?
            let result = converter.convert(to: converted, error: &error) { [input] _, status in
                status.pointee = suppliedInput ? .noDataNow : .haveData
                if suppliedInput { return nil }
                suppliedInput = true
                return input
            }
            if result == .error {
                throw RetinaLinkError.operation(error?.localizedDescription ?? "Audio sample rate conversion failed.")
            }
            packetize(converted, timestamp: timestamp, packet)
        } else {
            packetize(input, timestamp: timestamp, packet)
        }
        return (count, hasSignal)
    }

    private func packetize(_ buffer: AVAudioPCMBuffer, timestamp: UInt64, _ packet: (Data, UInt64) -> Void) {
        let channels = buffer.floatChannelData!
        for index in 0..<Int(buffer.frameLength) {
            if frames == 0 { chunkTimestamp = timestamp + UInt64(index) * 1_000_000_000 / 48_000 }
            chunk[frames * 2] = Self.quantize(channels[0][index])
            chunk[frames * 2 + 1] = Self.quantize(channels[1][index])
            frames += 1
            if frames == 480 {
                frames = 0
                packet(chunk.withUnsafeBytes { Data($0) }, chunkTimestamp)
            }
        }
    }

    private static func quantize(_ sample: Float) -> Int16 {
        guard sample.isFinite else { return 0 }
        return Int16(clamping: Int((max(-1, min(1, sample)) * 32_768).rounded())).littleEndian
    }
}
