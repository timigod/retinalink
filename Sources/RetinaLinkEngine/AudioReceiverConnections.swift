import Foundation
import RetinaLinkCore

// Confined to AudioNetworkQueue. Video publishes peer changes asynchronously,
// so message delivery never waits for video serialization or decode.
final class AudioReceiverConnections: @unchecked Sendable {
    var onPacket: (@Sendable (AudioPacket) -> Void)?
    var onControl: (@Sendable (AudioControl) -> Void)?
    var onDisconnect: (@Sendable () -> Void)?

    private var videoPeer: String?
    private var changingRoute = false
    private var active: Pending?
    private var pending: [ObjectIdentifier: Pending] = [:]

    func accept(_ session: TransportSession) {
        guard pending.count < 4 else { session.close(reason: "Audio connection limit"); return }
        let entry = Pending(session)
        let id = ObjectIdentifier(session)
        pending[id] = entry
        session.onReady = { [weak self, weak entry] in
            guard let self, let entry else { return }
            entry.ready = true
            self.admit(entry)
        }
        session.onMessage = { [weak self, weak entry] message in
            guard let self, let entry else { return }
            switch message {
            case .audioControl(let control):
                if self.active === entry { self.onControl?(control) }
                else { entry.control = control }
            case .audioPacket(let packet):
                if self.active === entry { self.onPacket?(packet) }
            default: break
            }
        }
        session.onClose = { [weak self, weak entry] _ in
            guard let self, let entry else { return }
            self.pending[id] = nil
            if self.active === entry {
                self.active = nil
                self.onDisconnect?()
                if !self.changingRoute {
                    for waiting in Array(self.pending.values) { self.admit(waiting) }
                }
            }
        }
        session.start()
        AudioNetworkQueue.queue.asyncAfter(deadline: .now() + .seconds(2)) { [weak self, weak entry] in
            guard let self, let entry, self.pending[id] === entry else { return }
            entry.session.close(reason: "No matching video session")
        }
    }

    func updateVideoPeer(_ address: String?) {
        videoPeer = address
        changingRoute = true
        active?.session.close(reason: "Audio video route changed")
        changingRoute = false
        if address == nil {
            for entry in Array(pending.values) { entry.session.close(reason: "Video disconnected") }
        } else {
            for entry in Array(pending.values) { admit(entry) }
        }
    }

    func closePlayback() {
        active?.session.close(reason: "Receiver audio playback is unavailable")
    }

    private func admit(_ entry: Pending) {
        guard entry.ready, active == nil, let videoPeer,
              videoPeer == entry.session.remoteAddress else { return }
        pending[ObjectIdentifier(entry.session)] = nil
        active = entry
        if let control = entry.control { onControl?(control) }
        entry.control = nil
    }

    private final class Pending: @unchecked Sendable {
        let session: TransportSession
        var ready = false
        var control: AudioControl?

        init(_ session: TransportSession) { self.session = session }
    }
}
