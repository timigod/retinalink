import CoreAudio
import CoreVideo
import Foundation
import Network
import RetinaLinkCore
import RetinaLinkEngine

/// Uses live loopback sockets, one video keyframe for admission, and an
/// in-memory render target. It never creates a tap or plays to a device.
@MainActor
enum AudioLoopbackProof {
    private struct Readings {
        var controls = [AudioControl]()
        var packets = [AudioPacket]()
        var latencyMs = [Double]()
        var ring = AudioRingBuffer()
        var error: String?
        var disconnected = false
        var unchangedVolumeVerified = false
    }

    static func run() async throws {
        let width: UInt16 = 128
        let height: UInt16 = 128
        let hello = ReceiverHello(name: "Audio Loopback", panelPixelWidth: Int(width), panelPixelHeight: Int(height),
                                  cursorPort: nil)
        let receiver = FrameReceiver(hello: hello) { _, _ in true }
        defer { receiver.dropConnections() }
        let readings = LockedReadings(Readings())
        receiver.onAudioControl = { control in
            let verified = control.active && !control.hasVolume && preservesVolume(control)
            readings.update {
                $0.controls.append(control)
                $0.unchangedVolumeVerified = $0.unchangedVolumeVerified || verified
            }
        }
        receiver.onAudioPacket = { packet in
            let now = DispatchTime.now().uptimeNanoseconds
            readings.update {
                $0.latencyMs.append(Double(now - min(now, packet.timestampNs)) / 1_000_000)
                $0.packets.append(packet)
                $0.ring.write(packet.pcmBytes)
            }
        }
        receiver.onAudioDisconnect = { readings.update { $0.disconnected = true } }
        receiver.onError = { reason in readings.update { $0.error = reason } }

        let audioListener = try await listener(parameters: TransportSession.audioTCPParameters()) { connection in
            receiver.acceptAudio(TransportSession(connection: connection, audio: true))
        }
        defer { audioListener.cancel() }
        guard let audioPort = audioListener.port?.rawValue else { throw failure("No audio listener port") }
        let videoListener = try await listener(parameters: TransportSession.tcpParameters()) { connection in
            receiver.accept(TransportSession(connection: connection), cursorPort: nil, addresses: [], audioPort: audioPort)
        }
        defer { videoListener.cancel() }
        guard let videoPort = videoListener.port?.rawValue, audioPort != videoPort else { throw failure("Ports are not separate") }
        let (video, negotiated) = try await SenderHandshake.open(candidate: EndpointCandidate(
            kind: .wiredEthernet, host: "127.0.0.1", port: videoPort
        ))
        defer { video.close() }
        guard negotiated.supportsAudio == true, negotiated.audioPort == audioPort,
              negotiated.audioControlVersion == AudioControl.protocolVersion else { throw failure("Audio hello failed") }
        let audio = TransportSession(audioHost: "127.0.0.1", port: audioPort)
        defer { audio.close() }
        let volume = AudioControl(active: true, muted: false, volume: 0.42)
        let mute = AudioControl(active: true, muted: true, volume: 0.42)
        let unchanged = AudioControl(active: true, muted: false, volume: nil)
        let off = AudioControl(active: false, muted: false, volume: nil)
        let ready = LockedReadings(false)
        audio.onReady = { ready.update { $0 = true } }
        audio.start()
        try await until("audio socket ready", readings: readings) { ready.snapshot() }
        guard readings.snapshot().controls.isEmpty else { throw failure("Audio arrived before its video peer") }

        let config = SenderConfig(name: "Loopback Sender", width: width, height: height, profile: .hevc420_8,
                                  colorSpace: .displayP3, linkKind: .wiredEthernet, cursorMode: .overlay)
        let videoAck = LockedReadings(false)
        let sender = try FrameSender(config: config)
        sender.onMeasurement = { _ in videoAck.update { $0 = true } }
        defer { sender.stop() }
        sender.onError = { error in readings.update { $0.error = error.localizedDescription } }
        video.send(.senderConfig(config))
        sender.attach(video, kind: .wiredEthernet)
        sender.submit(try testSurface(width: Int(width), height: Int(height)), captureTimeNs: DispatchTime.now().uptimeNanoseconds)
        try await until("video keyframe ACK", readings: readings) { videoAck.snapshot() }
        // The audio socket is admitted but has no active control yet. TCP
        // order makes the following ignored packet an unambiguous gate test.
        audio.sendAudio(AudioPacket(sequence: 0, timestampNs: DispatchTime.now().uptimeNanoseconds,
                                    sampleRate: 48_000, channels: 2, pcmBytes: sine(packetIndex: 0)))
        audio.send(.audioControl(unchanged))
        try await until("audio admission after video keyframe", readings: readings) {
            readings.snapshot().controls == [unchanged]
        }
        guard readings.snapshot().packets.isEmpty, readings.snapshot().unchangedVolumeVerified else {
            throw failure("Pre-control PCM was accepted or nil volume touched hardware controls")
        }
        audio.send(.audioControl(volume))
        var sent = [AudioPacket]()
        let clock = ContinuousClock()
        var due = clock.now
        for packetIndex in 0..<6 {
            try await clock.sleep(until: due)
            let packet = AudioPacket(sequence: UInt64(packetIndex + 1), timestampNs: DispatchTime.now().uptimeNanoseconds,
                                     sampleRate: 48_000, channels: 2, pcmBytes: sine(packetIndex: packetIndex))
            sent.append(packet)
            audio.sendAudio(packet)
            due += .milliseconds(10)
        }
        audio.send(.audioControl(mute))
        audio.finishAudio()
        try await until("PCM and control delivery", readings: readings) {
            let result = readings.snapshot()
            return result.controls.count == 4 && result.packets.count == sent.count
        }
        try await until("audio disconnect", readings: readings) { readings.snapshot().disconnected }
        guard receiver.activeSession != nil else { throw failure("Audio disconnect interrupted video") }
        let result = readings.snapshot()
        guard result.packets == sent, result.controls == [unchanged, volume, mute, off],
              let maximum = result.latencyMs.max(), maximum < 20 else {
            throw failure("Audio wire fidelity, controls, or latency check failed: \(result.latencyMs)")
        }
        let frameCount = sent.count * 480
        var left = [Float](repeating: 0, count: frameCount)
        var right = left
        let target = RealtimeAudioRenderBuffer(result.ring)
        let rendered = left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in target.render(left: l, right: r) }
        }
        guard rendered else { throw failure("Uncontended render returned silence") }
        let expected = sent.reduce(into: Data()) { $0.append($1.pcmBytes) }
        let maxError = expected.withUnsafeBytes { bytes in
            (0..<frameCount).reduce(Float(0)) { maximum, frame in
                let sampleLeft = Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: frame * 4, as: Int16.self))
                let sampleRight = Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: frame * 4 + 2, as: Int16.self))
                let fade = min(1, Float(frame + 1) / Float(AudioRingBuffer.fadeFrames))
                return max(maximum, abs(Float(sampleLeft) / 32_768 * fade - left[frame]),
                           abs(Float(sampleRight) / 32_768 * fade - right[frame]))
            }
        }
        guard maxError == 0 else { throw failure("Ring buffer sample error: \(maxError)") }
        print("audio-loopback 440Hz 48000Hz stereo packets=\(sent.count) frames=\(frameCount) pcmBytes=\(expected.count)")
        print("controls=nil-volume,volume(0.42),mute,stop preControlPacketDropped=true nilVolumeHardwareWrites=0")
        print("videoSurvived=true audioAndVideoPortsDistinct=true preRollFrames=960")
        print("exactPCM=true maxRenderedSampleError=\(maxError) tcpToReceiverMs=\(result.latencyMs) maxMs=\(maximum)")
    }

    nonisolated private static func preservesVolume(_ control: AudioControl) -> Bool {
        guard let device = AudioOutputDevice.current else { return false }
        let before = device.volume
        let snapshot = AudioOutputDevice.Snapshot(device: device)
        var volumeWrites = 0
        let gain = snapshot.apply(volume: control.volume, muted: control.muted, fallbackGain: 0.42) { property, _ in
            if property.mSelector == kAudioDevicePropertyMute { return true }
            volumeWrites += 1
            return true
        }
        return gain == 0.42 && volumeWrites == 0 && before == device.volume
    }

    private static func listener(parameters: NWParameters, accept: @escaping @Sendable (NWConnection) -> Void)
        async throws -> NWListener {
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let state = LockedReadings((ready: false, error: Optional<String>.none))
        listener.newConnectionHandler = accept
        listener.stateUpdateHandler = { change in
            switch change {
            case .ready: state.update { $0.ready = true }
            case .failed(let error): state.update { $0.error = error.localizedDescription }
            default: break
            }
        }
        listener.start(queue: DispatchQueue(label: "RetinaLink.proof.listener"))
        do {
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(3)
            while !state.snapshot().ready {
                if let error = state.snapshot().error { throw failure(error) }
                guard clock.now < deadline else { throw failure("Loopback listener did not start") }
                try await Task.sleep(for: .milliseconds(2))
            }
            return listener
        } catch {
            listener.cancel()
            throw error
        }
    }

    private static func until(_ label: String, readings: LockedReadings<Readings>, condition: () -> Bool)
        async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(3)
        while !condition() {
            if let error = readings.snapshot().error { throw failure(error) }
            guard clock.now < deadline else { throw failure("Timed out at \(label)") }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private static func sine(packetIndex: Int) -> Data {
        var pcm = Data(capacity: 1_920)
        for sample in 0..<480 {
            let phase = Double(packetIndex * 480 + sample) * 440 * 2 * .pi / 48_000
            let value = Int16((sin(phase) * 16_000).rounded())
            for channel in [value, -value] {
                pcm.append(UInt8(truncatingIfNeeded: channel))
                pcm.append(UInt8(truncatingIfNeeded: channel >> 8))
            }
        }
        return pcm
    }

    private static func testSurface(width: Int, height: Int) throws -> VideoSurface {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        guard status == kCVReturnSuccess, let buffer, CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess
        else { throw failure("Could not allocate the proof video keyframe") }
        memset(CVPixelBufferGetBaseAddress(buffer), 255, CVPixelBufferGetDataSize(buffer))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return VideoSurface(buffer)
    }

    private static func failure(_ message: String) -> RetinaLinkError { .operation(message) }
}
