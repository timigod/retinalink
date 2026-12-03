import Foundation
import Network
import RetinaLinkCore

public final class TransportSession: @unchecked Sendable {
    private let connection: NWConnection
    private let executor: SessionExecutor
    private let carriesAudio: Bool
    private let legacyAudioControl: Bool
    // Set by the receiver before starting the socket. The video config
    // determines how buffered controls are decoded once this peer is admitted.
    var onAudioControlPayload: (@Sendable (Data) -> Void)?
    private var pendingAudioSends = 0
    private var endingAudio = false
    private var _advertisedAudioPort: UInt16?
    var advertisedAudioControlVersion: UInt8? {
        get { executor.sync { _advertisedAudioControlVersion } }
        set { executor.sync { _advertisedAudioControlVersion = newValue } }
    }
    private var _advertisedAudioControlVersion: UInt8?
    var advertisedAudioPort: UInt16? {
        get { executor.sync { _advertisedAudioPort } }
        set { executor.sync { _advertisedAudioPort = newValue } }
    }
    private var cursorConnection: NWConnection?
    private var reader = FrameBufferReader()
    private var sequence: UInt32 = 0
    private var lastHeartbeatNs = DispatchTime.now().uptimeNanoseconds
    private var heartbeatTimer: (any DispatchSourceTimer)?
    private var closed = false
    private var started = false
    private var ready = false

    private var _onReady: (@Sendable () -> Void)?
    public var onReady: (@Sendable () -> Void)? {
        get { executor.sync { _onReady } }
        set { executor.sync { _onReady = newValue } }
    }
    private var _onMessage: (@Sendable (WireMessage) -> Void)?
    public var onMessage: (@Sendable (WireMessage) -> Void)? {
        get { executor.sync { _onMessage } }
        set { executor.sync { _onMessage = newValue } }
    }
    private var _onClose: (@Sendable (String) -> Void)?
    public var onClose: (@Sendable (String) -> Void)? {
        get { executor.sync { _onClose } }
        set { executor.sync { _onClose = newValue } }
    }
    private var _onRTT: (@Sendable (Double) -> Void)?
    public var onRTT: (@Sendable (Double) -> Void)? {
        get { executor.sync { _onRTT } }
        set { executor.sync { _onRTT = newValue } }
    }
    private var _roundTripMs: Double?
    public var roundTripMs: Double? {
        get { executor.sync { _roundTripMs } }
        set { executor.sync { _roundTripMs = newValue } }
    }
    var smoothedRoundTripMs: Double? { executor.sync { smoothedRTT } }
    private var smoothedRTT: Double?
    var isClosed: Bool { executor.sync { closed } }
    var localAddress: String? { connection.currentPath?.localEndpoint.flatMap(Self.address) }
    public var remoteAddress: String? {
        Self.address(connection.currentPath?.remoteEndpoint ?? connection.endpoint)
    }

    private var localIPv4: LocalIPv4? {
        guard let host = localAddress?.replacingOccurrences(of: "::ffff:", with: "") else { return nil }
        return LocalIPv4.snapshot().first { $0.host == host }
    }

    public var localLinkSpeedMbps: Int? {
        localIPv4.flatMap { LocalIPv4.linkSpeedMbps(forInterface: $0.interface) }
    }

    public func effectiveLinkKind(receiverIngress: LinkKind) -> LinkKind {
        if let local = localIPv4 {
            let hardware = LocalIPv4.hardwareKinds()
            let kind = hardware[local.interface] == .wifi ? .wifi : local.kind(hardware: hardware)
            if let kind {
                return EndpointRanker.effectiveLinkKind(localEgress: kind, receiverIngress: receiverIngress)
            }
        }
        let path = connection.currentPath
        let egress: LinkKind? = switch path {
        case let path? where path.usesInterfaceType(.wifi): .wifi
        case let path? where path.usesInterfaceType(.wiredEthernet): .wiredEthernet
        default: nil
        }
        return EndpointRanker.effectiveLinkKind(localEgress: egress, receiverIngress: receiverIngress)
    }

    public init(candidate: EndpointCandidate) {
        executor = .video
        carriesAudio = false
        legacyAudioControl = false
        connection = NWConnection(
            host: NWEndpoint.Host(candidate.host), port: NWEndpoint.Port(rawValue: candidate.port) ?? .any,
            using: Self.tcpParameters()
        )
        smoothedRTT = candidate.rttMs
        roundTripMs = candidate.rttMs
    }

    public convenience init(audioHost: String, port: UInt16) {
        self.init(audioHost: audioHost, port: port, legacyAudioControl: false)
    }

    convenience init(audioHost: String, port: UInt16, legacyAudioControl: Bool) {
        let connection = NWConnection(host: NWEndpoint.Host(audioHost), port: NWEndpoint.Port(rawValue: port) ?? .any,
                                      using: Self.audioTCPParameters())
        self.init(connection: connection, audio: true, legacyAudioControl: legacyAudioControl)
    }

    package init(connection: NWConnection, audio: Bool = false, legacyAudioControl: Bool = false) {
        self.connection = connection
        carriesAudio = audio
        self.legacyAudioControl = legacyAudioControl
        executor = audio ? .audio : .video
        if audio { reader = FrameBufferReader(maxPayloadSize: 65_560) }
    }

    package static func tcpParameters() -> NWParameters { tcpParameters(serviceClass: .interactiveVideo) }
    public static func audioTCPParameters() -> NWParameters { tcpParameters(serviceClass: .interactiveVoice) }

    private static func tcpParameters(serviceClass: NWParameters.ServiceClass) -> NWParameters {
        let options = NWProtocolTCP.Options()
        options.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: options)
        parameters.includePeerToPeer = true
        parameters.serviceClass = serviceClass
        return parameters
    }

    public func start(heartbeats: Bool = true) {
        executor.sync {
            guard !started, !closed else { return }
            started = true
            connection.stateUpdateHandler = { [weak self] state in self?.handle(state, heartbeats: heartbeats) }
            connection.start(queue: executor.queue)
            let timer = DispatchSource.makeTimerSource(queue: executor.queue)
            timer.schedule(deadline: .now() + .milliseconds(750), repeating: .milliseconds(750))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                let now = DispatchTime.now().uptimeNanoseconds
                if now - lastHeartbeatNs >= 3_000_000_000 {
                    close(reason: ready ? "Heartbeat timed out" : "Connection timed out")
                } else if ready && heartbeats {
                    ping(timestamp: now)
                }
            }
            heartbeatTimer = timer
            timer.resume()
        }
    }

    public func send(_ message: WireMessage) {
        executor.sync {
            guard !endingAudio else { return }
            enqueue(message, completion: nil)
        }
    }

    // Called off the hardware callback. Bound the socket backlog to 80 ms
    // of 10 ms packets and retire a stalled route instead of replaying stale audio.
    package func sendAudio(_ packet: AudioPacket) {
        executor.sync {
            guard carriesAudio, ready, !closed, !endingAudio else { return }
            guard pendingAudioSends < 8 else { close(reason: "Audio connection is congested"); return }
            pendingAudioSends += 1
            enqueue(.audioPacket(packet), completion: nil, tracksAudio: true)
        }
    }

    package func finishAudio() {
        executor.sync {
            guard ready, !closed else { close(); return }
            guard !endingAudio else { return }
            endingAudio = true
            enqueue(.audioControl(AudioControl(active: false, muted: false, volume: nil))) { [self] in close() }
            executor.queue.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in self?.close() }
        }
    }

    private func enqueue(_ message: WireMessage, completion: (@Sendable () -> Void)?, tracksAudio: Bool = false) {
        guard !closed else { return }
        do {
            let frame: WireFrame
            if legacyAudioControl, case .audioControl(let control) = message {
                frame = WireFrame(type: .audioControl, sequence: sequence, payload: control.encoded(legacy: true))
            } else {
                frame = try message.frame(sequence: sequence)
            }
            let bytes = try frame.encoded()
            sequence &+= 1
            connection.send(content: bytes, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if tracksAudio { self.pendingAudioSends -= 1 }
                if let error { self.close(reason: error.localizedDescription) }
            })
            if let completion {
                connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                                completion: .contentProcessed { _ in completion() })
            }
        } catch {
            close(reason: error.localizedDescription)
        }
    }

    func ping(timestamp: UInt64) {
        send(.heartbeat(Heartbeat(timestampNs: timestamp, isReply: false)))
    }

    public func configureCursor(port: UInt16?) {
        executor.sync {
            cursorConnection?.cancel()
            cursorConnection = nil
            guard !closed, let port, let nwPort = NWEndpoint.Port(rawValue: port), let remoteAddress else { return }
            let cursor = NWConnection(host: NWEndpoint.Host(remoteAddress), port: nwPort, using: .udp)
            cursorConnection = cursor
            cursor.start(queue: executor.queue)
        }
    }

    public func sendCursor(_ position: CursorPosition) {
        executor.sync {
            guard let cursorConnection, case .ready = cursorConnection.state else {
                send(.cursorPosition(position))
                return
            }
            cursorConnection.send(content: position.encoded(), completion: .contentProcessed { [weak self] error in
                if error != nil {
                    self?.configureCursor(port: nil)
                    self?.send(.cursorPosition(position))
                }
            })
        }
    }

    public func disconnect(reason: String = "Disconnected") {
        executor.sync {
            guard ready else { close(reason: reason); return }
            enqueue(.disconnect(DisconnectReason(reason: reason))) { [weak self] in self?.close(reason: reason) }
        }
    }

    public func close(reason: String = "Connection closed") {
        executor.sync {
            guard !closed else { return }
            closed = true
            heartbeatTimer?.cancel()
            heartbeatTimer = nil
            cursorConnection?.cancel()
            cursorConnection = nil
            connection.stateUpdateHandler = nil
            connection.cancel()
            let callback = onClose
            onMessage = nil
            onAudioControlPayload = nil
            onClose = nil
            onReady = nil
            onRTT = nil
            callback?(reason)
        }
    }

    private func handle(_ state: NWConnection.State, heartbeats: Bool) {
        guard !closed else { return }
        switch state {
        case .ready where !ready:
            ready = true
            lastHeartbeatNs = DispatchTime.now().uptimeNanoseconds
            receive()
            onReady?()
            if heartbeats { ping(timestamp: lastHeartbeatNs) }
        case .failed(let error): close(reason: error.localizedDescription)
        case .cancelled: close()
        default: break
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, eof, error in
            guard let self, !closed else { return }
            do {
                if let data {
                    for frame in try reader.append(data) {
                        guard !closed else { return }
                        if frame.type == .audioControl, let onAudioControlPayload {
                            onAudioControlPayload(frame.payload)
                        } else {
                            try handle(WireMessage(frame: frame))
                        }
                    }
                }
            } catch {
                close(reason: error.localizedDescription)
                return
            }
            if eof || error != nil {
                close(reason: error?.localizedDescription ?? "Peer closed the TCP stream")
            } else {
                receive()
            }
        }
    }

    private func handle(_ message: WireMessage) throws {
        if carriesAudio {
            switch message {
            case .audioPacket, .audioControl, .heartbeat, .disconnect: break
            default: throw WireError.malformedPayload
            }
        }
        switch message {
        case .heartbeat(let beat):
            let now = DispatchTime.now().uptimeNanoseconds
            lastHeartbeatNs = now
            if beat.isReply {
                guard beat.timestampNs <= now, now - beat.timestampNs < 3_000_000_000 else { return }
                let rtt = Double(now - beat.timestampNs) / 1_000_000
                smoothedRTT = smoothedRTT.map { $0 * 0.75 + rtt * 0.25 } ?? rtt
                roundTripMs = rtt
                onRTT?(rtt)
            } else {
                send(.heartbeat(Heartbeat(timestampNs: beat.timestampNs, isReply: true)))
            }
        case .disconnect(let reason): close(reason: reason.reason)
        default: onMessage?(message)
        }
    }

    static func address(_ endpoint: NWEndpoint) -> String? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        return "\(host)"
    }

    deinit {
        heartbeatTimer?.cancel()
        cursorConnection?.cancel()
        connection.cancel()
    }
}


private final class SessionExecutor: @unchecked Sendable {
    static let video = SessionExecutor(queue: MediaQueue.queue, usesMediaQueue: true)
    static let audio = SessionExecutor(queue: AudioNetworkQueue.queue, usesMediaQueue: false)
    let queue: DispatchQueue
    private let usesMediaQueue: Bool

    init(queue: DispatchQueue, usesMediaQueue: Bool) {
        self.queue = queue
        self.usesMediaQueue = usesMediaQueue
    }

    func sync<T>(_ body: () -> T) -> T {
        if usesMediaQueue { return MediaQueue.sync(body) }
        return AudioNetworkQueue.sync(body)
    }
}
