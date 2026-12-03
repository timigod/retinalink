import Foundation
import RetinaLinkCore
import Synchronization

@MainActor
final class SenderAudioStream {
    private let tap = AudioCapturePipeline()
    private let driver = HALAudioCapturePipeline()
    private var session: TransportSession?
    private var retry: Task<Void, Never>?
    private var generation = 0

    func start(host: String, port: UInt16, controlVersion: UInt8?, peerName: String, mode: AudioRoutingMode,
               onUpdate: @escaping @MainActor @Sendable (AudioStreamUpdate) -> Void) {
        stop()
        connect(host: host, port: port, legacy: controlVersion != AudioControl.protocolVersion,
                peerName: peerName, mode: mode, canRetry: true, onUpdate: onUpdate)
    }

    func stop() {
        generation += 1
        retry?.cancel()
        retry = nil
        finish()
    }

    func reevaluate(retryPermission: Bool = false) {
        tap.reevaluate(retryPermission: retryPermission)
        driver.reevaluate()
    }

    func setSelected(_ selected: Bool) { driver.setSelected(selected) }

    private func finish() {
        let previous = session
        session = nil
        driver.stop()
        tap.stop()
        previous?.finishAudio()
    }

    private func connect(host: String, port: UInt16, legacy: Bool, peerName: String, mode: AudioRoutingMode,
                         canRetry: Bool, onUpdate: @escaping @MainActor @Sendable (AudioStreamUpdate) -> Void) {
        let session = TransportSession(audioHost: host, port: port, legacyAudioControl: legacy)
        self.session = session
        let delivery = AudioDelivery(session)
        onUpdate(AudioStreamUpdate(status: .connecting))
        session.onReady = { [weak self, weak session] in
            DispatchQueue.main.async {
                guard let self, let session, self.session === session, !session.isClosed else { return }
                let canCapture: @Sendable () -> Bool = { delivery.connected }
                let packet: @Sendable (AudioPacket) -> Void = { delivery.packet($0) }
                let control: @Sendable (AudioControl) -> Void = { delivery.control($0) }
                let update: @Sendable (AudioStreamUpdate) -> Void = { [weak self, weak session] status in
                    DispatchQueue.main.async {
                        guard let self, let session, self.session === session else { return }
                        onUpdate(status)
                    }
                }
                switch mode {
                case .outputDevice:
                    self.driver.start(peerName: peerName, canCapture: canCapture, onPacket: packet,
                                      onControl: control, onUpdate: update)
                case .automaticTap:
                    self.tap.start(canCapture: canCapture, onPacket: packet, onControl: control) { status in
                        update(AudioStreamUpdate(status: status, forwarding: status == .streaming))
                    }
                }
            }
        }
        session.onClose = { [weak self, weak session] _ in
            delivery.invalidate()
            DispatchQueue.main.async {
                guard let self, let session, self.session === session else { return }
                self.finish()
                guard canRetry else {
                    onUpdate(AudioStreamUpdate(status: .unavailable("The audio connection to \(peerName) closed.")))
                    return
                }
                onUpdate(AudioStreamUpdate(status: .connecting))
                let generation = self.generation
                self.retry = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(500))
                    guard !Task.isCancelled, let self, self.generation == generation else { return }
                    self.retry = nil
                    self.connect(host: host, port: port, legacy: legacy, peerName: peerName,
                                 mode: mode, canRetry: false, onUpdate: onUpdate)
                }
            }
        }
        session.start()
    }
}

/// Capture conversion can get ahead of the socket, but its worker never waits
/// on TCP. Limit queued PCM while preserving control/packet ordering.
private final class AudioDelivery: @unchecked Sendable {
    private weak var session: TransportSession?
    private let slots = DispatchSemaphore(value: 4)
    private let live = Atomic<Bool>(true)

    var connected: Bool { live.load(ordering: .acquiring) }

    func invalidate() { live.store(false, ordering: .releasing) }

    init(_ session: TransportSession) { self.session = session }

    func packet(_ packet: AudioPacket) {
        guard connected, let session, slots.wait(timeout: .now()) == .success else { return }
        AudioNetworkQueue.queue.async { [session, slots] in
            defer { slots.signal() }
            session.sendAudio(packet)
        }
    }

    func control(_ control: AudioControl) {
        guard connected, let session else { return }
        AudioNetworkQueue.queue.async { session.send(.audioControl(control)) }
    }
}
