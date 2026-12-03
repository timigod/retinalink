import Foundation
import RetinaLinkCore

// Confined to AudioNetworkQueue. Video publishes peer changes asynchronously,
// so audio never waits for video serialization or decode.
final class AudioReceiverConnections: @unchecked Sendable {
    var onPacket: (@Sendable (AudioPacket) -> Void)?
    var onControl: (@Sendable (AudioControl) -> Void)?
    var onScopedControl: (@Sendable (AudioControl, @escaping @Sendable () -> Void) -> Void)?
    var onDisconnect: (@Sendable () -> Void)?

    private var videoPeer: String?
    private var legacyControl = false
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
        session.onAudioControlPayload = { [weak self, weak entry] data in
            guard let self, let entry else { return }
            guard data.count == 8 else {
                entry.session.close(reason: "Malformed audio control")
                return
            }
            if self.active === entry { self.receiveControl(data, entry: entry) }
            else { entry.control = data }
        }
        session.onMessage = { [weak self, weak entry] message in
            guard let self, let entry, self.active === entry, entry.playing,
                  case .audioPacket(let packet) = message else { return }
            self.onPacket?(packet)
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

    func updateVideoPeer(_ address: String?, controlVersion: UInt8? = nil) {
        videoPeer = address
        legacyControl = controlVersion != AudioControl.protocolVersion
        changingRoute = true
        active?.session.close(reason: "Audio video route changed")
        changingRoute = false
        if address == nil {
            for entry in Array(pending.values) { entry.session.close(reason: "Video disconnected") }
        } else {
            for entry in Array(pending.values) { admit(entry) }
        }
    }

    private func admit(_ entry: Pending) {
        guard entry.ready, active == nil, let videoPeer, videoPeer == entry.session.remoteAddress else { return }
        pending[ObjectIdentifier(entry.session)] = nil
        active = entry
        if let control = entry.control { receiveControl(control, entry: entry) }
        entry.control = nil
    }

    private func receiveControl(_ data: Data, entry: Pending) {
        guard let control = try? AudioControl(decoding: data, legacy: legacyControl) else {
            entry.session.close(reason: "Malformed audio control")
            return
        }
        entry.playing = control.active
        onControl?(control)
        onScopedControl?(control) { [weak self, weak entry] in
            AudioNetworkQueue.queue.async { [weak self, weak entry] in
                // The entry has the socket's identity and cannot be reused by
                // a later session even if its address or port is unchanged.
                guard let self, let entry, self.active === entry else { return }
                entry.session.close(reason: "Receiver audio playback is unavailable")
            }
        }
    }

    private final class Pending: @unchecked Sendable {
        let session: TransportSession
        var ready = false
        var playing = false
        var control: Data?

        init(_ session: TransportSession) { self.session = session }
    }
}
