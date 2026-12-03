import CoreAudio
import Foundation
import RetinaLinkCore

struct AudioStreamUpdate: Equatable, Sendable {
    let status: AudioRoutingStatus
    var deviceName: String? = nil
    var selected = false
    var forwarding = false
}

/// A worker owns the Core Audio lease, routing observers and PCM packetizer.
/// It never creates an input or process tap.
final class HALAudioCapturePipeline: @unchecked Sendable {
    private let worker = DispatchQueue(label: "RetinaLink.audio.driver", qos: .userInitiated)
    private var session: Session?

    func start(peerName: String, canCapture: @escaping @Sendable () -> Bool,
               onPacket: @escaping @Sendable (AudioPacket) -> Void,
               onControl: @escaping @Sendable (AudioControl) -> Void,
               onUpdate: @escaping @Sendable (AudioStreamUpdate) -> Void) {
        worker.async { [self] in
            finish()
            guard canCapture() else { return }
            guard let driver = HALAudioDriverClient() else {
                onUpdate(AudioStreamUpdate(status: .unavailable("The RetinaLink audio device is unavailable.")))
                return
            }
            let next = Session(driver: driver, name: "\(peerName) (RetinaLink)", canCapture: canCapture,
                               packet: onPacket, control: onControl, update: onUpdate)
            guard next.activate() else {
                onUpdate(AudioStreamUpdate(status: .unavailable("Couldn’t publish the RetinaLink audio device.")))
                return
            }
            session = next
            next.start(on: worker) { [weak self, weak next] in
                guard let self, let next, self.session === next else { return }
                self.tick(next)
            }
        }
    }

    func reevaluate() {
        worker.async { [self] in
            guard let session else { return }
            session.invalidateRouting()
            tick(session)
        }
    }

    func setSelected(_ selected: Bool) {
        worker.async { [self] in
            guard let session else { return }
            session.setSelected(selected)
            tick(session)
        }
    }

    func stop() { worker.sync { finish() } }

    private func tick(_ session: Session) {
        guard session.canCapture() else { finish(); return }
        if !session.tick(on: worker) {
            finish()
            session.report(AudioStreamUpdate(status: .unavailable("Lost the RetinaLink audio device.")))
        }
    }

    private func finish() {
        session?.stop()
        session = nil
    }

    deinit { finish() }

    private final class Session: @unchecked Sendable {
        private static let volumeKey = "retinalink.audioDriverVolume"
        private static let driverUID = HALAudioDriverClient.deviceUID

        private let driver: HALAudioDriverClient
        private let name: String
        let canCapture: @Sendable () -> Bool
        private let packet: @Sendable (AudioPacket) -> Void
        private let control: @Sendable (AudioControl) -> Void
        private let update: @Sendable (AudioStreamUpdate) -> Void

        private var routing: HALAudioRoutingState
        private var mic: AudioActivityMonitor?
        private var systemObservations = [AudioPropertyObservation]()
        private var deviceObservations = [AudioPropertyObservation]()
        private var timer: DispatchSourceTimer?
        private var wake: (@Sendable () -> Void)?
        private var device: AudioOutputDevice?
        private var defaultDevice: AudioOutputDevice?
        private var builtIn: AudioOutputDevice?
        private var running = false
        private var nextRoutingCheck: UInt64 = 0
        private var nextHeartbeat: UInt64 = 0
        private var nextDrain: UInt64 = 0
        private var idleSince: UInt64?
        private var activity: AudioActivityMonitor.Activity?
        private var lastMicName: String?
        private var paused = false
        private var lastControl: AudioControl?
        private var lastUpdate: AudioStreamUpdate?
        private var volume: Float
        private var muted = false
        private var dropped: UInt64 = 0
        private var sequence: UInt64 = 0
        private var remaining = Data()
        private var remainingTimestamp: UInt64 = 0
        private var persistentVolume: Float?

        init(driver: HALAudioDriverClient, name: String, canCapture: @escaping @Sendable () -> Bool,
             packet: @escaping @Sendable (AudioPacket) -> Void, control: @escaping @Sendable (AudioControl) -> Void,
             update: @escaping @Sendable (AudioStreamUpdate) -> Void) {
            self.driver = driver
            self.name = name
            self.canCapture = canCapture
            self.packet = packet
            self.control = control
            self.update = update
            defaultDevice = AudioOutputDevice.current
            builtIn = AudioOutputDevice.builtInSpeakers
            routing = HALAudioRoutingState(driverUID: Self.driverUID, initialDefault: defaultDevice?.uid)
            let stored = UserDefaults.standard.object(forKey: Self.volumeKey) as? NSNumber
            let saved = stored.flatMap { (0...1).contains($0.floatValue) ? $0.floatValue : nil }
            volume = saved ?? builtIn?.volume ?? 0.5
            persistentVolume = volume
        }

        func activate() -> Bool { driver.configure(active: true, name: name, volume: volume, muted: false) }

        func start(on queue: DispatchQueue, wake: @escaping @Sendable () -> Void) {
            let changed: @Sendable () -> Void = { [weak self] in
                guard let self else { return }
                self.invalidateRouting()
                wake()
            }
            self.wake = changed
            mic = AudioActivityMonitor(queue: queue, changed: changed)
            for property in [AudioOutputDevice.defaultProperty, AudioOutputDevice.devicesListProperty] {
                if let observation = AudioPropertyObservation(id: AudioOutputDevice.system, property: property,
                                                              queue: queue, changed: changed) {
                    systemObservations.append(observation)
                }
            }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
            timer.setEventHandler(handler: wake)
            self.timer = timer
            timer.resume()
        }

        func invalidateRouting() {
            nextRoutingCheck = 0
            nextHeartbeat = 0
        }

        func setSelected(_ selected: Bool) {
            defaultDevice = AudioOutputDevice.current
            let current = defaultDevice?.uid
            let builtIn = AudioOutputDevice.builtInSpeakers?.uid
            if let uid = routing.select(selected, defaultOutput: current, builtIn: builtIn) {
                _ = setDefault(uid, fallbackToBuiltIn: !selected)
            }
            invalidateRouting()
        }

        func tick(on queue: DispatchQueue) -> Bool {
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= nextRoutingCheck {
                nextRoutingCheck = now + 100_000_000
                refreshDevices(on: queue)
                mic?.refresh()
                activity = mic?.read()
                if activity?.inputActive == true { lastMicName = AudioActivityMonitor.appName(for: activity?.inputPID) }
            }
            if now >= nextHeartbeat {
                nextHeartbeat = now + 500_000_000
                guard let status = driver.heartbeat(), status.active else { return false }
                running = status.running
                updateLevels(volume: status.volume, muted: status.muted)
            }

            let inputActive = activity?.inputActive == true || activity?.readable != true
            let current = defaultDevice?.uid
            let decision = routing.update(defaultOutput: current, builtIn: builtIn?.uid, driverRunning: running,
                                          microphoneActive: inputActive, now: now)
            if let uid = decision.switchTo, setDefault(uid) {
                defaultDevice = AudioOutputDevice.current
            }
            if paused != decision.paused {
                remaining.removeAll(keepingCapacity: true)
                // Drop PCM queued on the driver before this routing transition.
                if running, driver.drainPCM() == nil { return false }
                paused = decision.paused
                if paused { deactivatePlayback() }
            }

            if running && now >= nextDrain {
                nextDrain = now + 5_000_000
                guard let read = driver.drainPCM() else { return false }
                running = read.running
                updateLevels(volume: read.volume, muted: read.muted)
                if paused {
                    remaining.removeAll(keepingCapacity: true)
                } else if read.running && !read.pcm.isEmpty {
                    publishControl(AudioControl(active: true, muted: muted, volume: volume))
                    append(read)
                }
            }

            if !paused, lastControl?.active == true {
                if running {
                    publishControl(AudioControl(active: true, muted: muted, volume: volume))
                    idleSince = nil
                } else {
                    let idle = idleSince ?? now
                    idleSince = idle
                    if now >= idle + 250_000_000 { deactivatePlayback() }
                }
            }
            let selected = defaultDevice?.uid == Self.driverUID || running || (paused && decision.selected)
            let status: AudioRoutingStatus = paused ? .pausedForMicrophone(appName: lastMicName) :
                selected ? .streaming : .readyToSelect(deviceName: name)
            report(AudioStreamUpdate(status: status, deviceName: name, selected: selected,
                                     forwarding: !paused && running && lastControl?.active == true))
            return true
        }

        private func refreshDevices(on queue: DispatchQueue) {
            defaultDevice = AudioOutputDevice.current
            builtIn = AudioOutputDevice.builtInSpeakers
            let current = AudioOutputDevice.find(uid: Self.driverUID)
            if current != device {
                deviceObservations.forEach { $0.remove() }
                device = current
                deviceObservations = []
                if let current, let wake {
                    let properties = current.properties +
                        [AudioOutputDevice.address(kAudioDevicePropertyDeviceIsRunningSomewhere)]
                    deviceObservations = properties.compactMap {
                        AudioPropertyObservation(id: current.id, property: $0, queue: queue, changed: wake)
                    }
                }
            }
            if current?.isRunningSomewhere == true { running = true }
        }

        private func setDefault(_ uid: String, fallbackToBuiltIn: Bool = false) -> Bool {
            if defaultDevice?.uid == uid { return true }
            if let output = AudioOutputDevice.find(uid: uid), AudioOutputDevice.setDefault(output) { return true }
            return fallbackToBuiltIn && (AudioOutputDevice.builtInSpeakers.map(AudioOutputDevice.setDefault) ?? false)
        }

        private func updateLevels(volume: Float, muted: Bool) {
            self.volume = volume
            self.muted = muted
            if persistentVolume != volume {
                UserDefaults.standard.set(Double(volume), forKey: Self.volumeKey)
                persistentVolume = volume
            }
        }

        private func append(_ read: HALAudioDriverClient.DrainedAudio) {
            if dropped != read.droppedFrames {
                remaining.removeAll(keepingCapacity: true)
                dropped = read.droppedFrames
            }
            if remaining.isEmpty { remainingTimestamp = read.timestampNs }
            remaining.append(read.pcm)
            var offset = 0
            while offset + 1_920 <= remaining.count {
                sequence &+= 1
                packet(AudioPacket(sequence: sequence, timestampNs: remainingTimestamp, sampleRate: 48_000,
                                   channels: 2, pcmBytes: remaining.subdata(in: offset..<(offset + 1_920))))
                remainingTimestamp += 10_000_000
                offset += 1_920
            }
            if offset > 0 { remaining.removeSubrange(0..<offset) }
        }

        private func publishControl(_ message: AudioControl) {
            guard message != lastControl else { return }
            lastControl = message
            control(message)
        }

        private func deactivatePlayback() {
            idleSince = nil
            remaining.removeAll(keepingCapacity: true)
            publishControl(AudioControl(active: false, muted: false, volume: nil))
        }

        func report(_ status: AudioStreamUpdate) {
            guard status != lastUpdate else { return }
            lastUpdate = status
            update(status)
        }

        func stop() {
            timer?.cancel()
            timer = nil
            mic = nil
            systemObservations.forEach { $0.remove() }
            deviceObservations.forEach { $0.remove() }
            defaultDevice = AudioOutputDevice.current
            if let restore = routing.restoreOnStop(defaultOutput: defaultDevice?.uid,
                                                   builtIn: AudioOutputDevice.builtInSpeakers?.uid) {
                _ = setDefault(restore, fallbackToBuiltIn: true)
            }
            _ = driver.configure(active: false, name: name, volume: nil, muted: nil)
            deactivatePlayback()
        }
    }
}
