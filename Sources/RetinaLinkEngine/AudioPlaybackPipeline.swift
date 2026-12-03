import AVFoundation
import OSLog
import Foundation
import RetinaLinkCore

// Engine and HAL writes live on a control queue. Only the ring buffer is
// shared with the render callback.
final class AudioPlaybackPipeline: @unchecked Sendable {
    private static let log = Logger(subsystem: "dev.retinalink", category: "audio")
    private let queue = DispatchQueue(label: "RetinaLink.audio.playback", qos: .userInitiated)
    private let renderBuffer = RealtimeAudioRenderBuffer()
    private let pendingPackets = DispatchSemaphore(value: 16)
    private var engine: AVAudioEngine?
    private var output: AudioOutputDevice.Snapshot?
    private var outputGain: Float = 0
    private var defaultObservation: AudioPropertyObservation?
    private var configurationObservation: (any NSObjectProtocol)?
    private var control: AudioControl?
    private var stopping = false
    private var generation = 0
    private var lastSequence: UInt64?

    func receive(_ packet: AudioPacket) {
        guard packet.sampleRate == 48_000, packet.channels == 2,
              pendingPackets.wait(timeout: .now()) == .success else { return }
        queue.async { [self] in
            defer { pendingPackets.signal() }
            guard !stopping, lastSequence.map({ packet.sequence > $0 }) ?? true else { return }
            guard control?.active == true, engine != nil else { return }
            lastSequence = packet.sequence
            renderBuffer.ring.withLock { $0.write(packet.pcmBytes) }
        }
    }

    func receive(_ control: AudioControl, onError: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            if control.active { start(control, onError: onError) }
            else { fadeAndStop() }
        }
    }

    func stop() { queue.async { [self] in fadeAndStop() } }

    func shutdown() { queue.sync { finish() } }

    private func start(_ message: AudioControl, onError: @escaping @Sendable () -> Void) {
        if stopping {
            finish()
        }
        guard message != control || engine == nil else { return }
        control = message
        do {
            if engine == nil { try buildEngine(onError: onError) }
            applyControl()
        } catch {
            failed(error, onError: onError)
        }
    }

    private func buildEngine(onError: @escaping @Sendable () -> Void) throws {
        let engine = AVAudioEngine()
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let source = AVAudioSourceNode(format: format) { [renderBuffer] silence, _, frameCount, audio in
            let buffers = UnsafeMutableAudioBufferListPointer(audio)
            guard buffers.count == 2,
                  let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = buffers[1].mData?.assumingMemoryBound(to: Float.self) else { return kAudio_ParamError }
            let frameCount = Int(frameCount)
            let rendered = renderBuffer.render(left: UnsafeMutableBufferPointer(start: left, count: frameCount),
                right: UnsafeMutableBufferPointer(start: right, count: frameCount))
            silence.pointee = ObjCBool(!rendered)
            return noErr
        }
        engine.attach(source)
        #if compiler(>=6.4)
        if #available(macOS 27.0, *) {
            try engine.connectNode(source, to: engine.mainMixerNode, format: format)
        } else {
            engine.connect(source, to: engine.mainMixerNode, format: format)
        }
        #else
        engine.connect(source, to: engine.mainMixerNode, format: format)
        #endif
        engine.mainMixerNode.outputVolume = 0
        try engine.start()
        self.engine = engine
        let identity = ObjectIdentifier(engine)
        configurationObservation = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            self?.queue.async { [weak self] in
                guard let self, let engine = self.engine, ObjectIdentifier(engine) == identity else { return }
                self.reconfigure(onError: onError)
            }
        }
        defaultObservation = AudioPropertyObservation(id: AudioOutputDevice.system,
            property: AudioOutputDevice.defaultProperty, queue: queue) { [weak self] in
            guard let self, self.output?.device != AudioOutputDevice.current else { return }
            self.reconfigure(onError: onError)
        }
    }

    private func reconfigure(onError: @escaping @Sendable () -> Void) {
        guard let control, !stopping else { return }
        let sequence = lastSequence
        finish()
        lastSequence = sequence
        start(control, onError: onError)
    }

    private func applyControl() {
        guard let control, let engine else { return }
        let device = AudioOutputDevice.current
        if output?.device != device {
            output?.restore()
            output = device.map { AudioOutputDevice.Snapshot(device: $0) }
            // A device with a known hardware level can use unity gain.
            // Keep an unknown device quiet until the sender supplies a level.
            outputGain = device?.volume == nil ? 0 : 1
        }
        outputGain = output?.apply(volume: control.volume, muted: control.muted, fallbackGain: outputGain)
            ?? (control.volume ?? 0)
        engine.mainMixerNode.outputVolume = control.muted ? 0 : outputGain
    }

    private func fadeAndStop() {
        guard engine != nil, !stopping else { return }
        stopping = true
        renderBuffer.ring.withLock { $0.fadeOut() }
        let generation = generation
        // Give the output unit a render quantum to consume the 2 ms ramp.
        queue.asyncAfter(deadline: .now() + .milliseconds(20)) { [self] in
            guard generation == self.generation else { return }
            finish()
        }
    }

    private func failed(_ error: Error, onError: @Sendable () -> Void) {
        Self.log.error("Audio playback failed: \(error.localizedDescription, privacy: .public)")
        finish()
        onError()
    }

    private func finish() {
        generation += 1
        if let observation = configurationObservation { NotificationCenter.default.removeObserver(observation) }
        configurationObservation = nil
        defaultObservation?.remove()
        defaultObservation = nil
        engine?.stop()
        engine = nil
        output?.restore()
        output = nil
        outputGain = 0
        control = nil
        stopping = false
        lastSequence = nil
        renderBuffer.ring.withLock { $0.reset() }
    }

    deinit { finish() }
}
