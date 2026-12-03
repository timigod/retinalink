import Foundation
import OSLog
import RetinaLinkCore

@MainActor
final class SenderAudioStream {
    enum Failure {
        case capture, connection
    }

    private static let log = Logger(subsystem: "dev.retinalink", category: "audio")
    private let tap = AudioCapturePipeline()
    private let delivery = AudioDelivery()
    private var session: TransportSession?
    private var captureGeneration = 0
    private var tapStarted = false
    private var onFailure: (@MainActor @Sendable (Failure) -> Void)?

    func start(host: String, port: UInt16, onStreaming: @escaping @MainActor @Sendable () -> Void,
               onFailure: @escaping @MainActor @Sendable (Failure) -> Void) {
        finishSocket()
        let session = TransportSession(audioHost: host, port: port)
        self.session = session
        self.onFailure = onFailure
        session.onReady = { [weak self, weak session] in
            DispatchQueue.main.async {
                guard let self, let session, self.session === session, !session.isClosed else { return }
                self.delivery.attach(session) { [weak self, weak session] in
                    DispatchQueue.main.async {
                        guard let self, let session, self.session === session else { return }
                        onStreaming()
                    }
                }
                self.startTapIfNeeded()
            }
        }
        session.onClose = { [weak self, weak session] _ in
            DispatchQueue.main.async {
                guard let self, let session, self.session === session else { return }
                self.fail(.connection)
            }
        }
        session.start()
    }

    func stop() {
        finishSocket()
        captureGeneration += 1
        tapStarted = false
        onFailure = nil
        delivery.reset(generation: captureGeneration)
        tap.stop()
    }

    private func finishSocket() {
        let previous = session
        session = nil
        delivery.detach()
        previous?.finishAudio()
    }

    private func startTapIfNeeded() {
        guard !tapStarted else { return }
        tapStarted = true
        let generation = captureGeneration
        tap.start(onPacket: { [delivery] in delivery.packet($0, generation: generation) },
                  onControl: { [delivery] in delivery.control($0, generation: generation) },
                  onError: { [weak self] error in
            DispatchQueue.main.async {
                guard let self, self.captureGeneration == generation else { return }
                Self.log.error("Audio capture failed: \(error.localizedDescription, privacy: .public)")
                self.fail(.capture)
            }
        })
    }

    private func fail(_ failure: Failure) {
        let handler = onFailure
        stop()
        handler?(failure)
    }
}

// Confined to AudioNetworkQueue. The tap stays open during a video route
// upgrade. When a new socket is ready it receives the current control first.
private final class AudioDelivery: @unchecked Sendable {
    private weak var session: TransportSession?
    private var latestControl: AudioControl?
    private var firstPacket: (@Sendable () -> Void)?
    private var generation = 0

    func attach(_ session: TransportSession, onStreaming: @escaping @Sendable () -> Void) {
        AudioNetworkQueue.queue.async { [self] in
            self.session = session
            firstPacket = onStreaming
        }
    }

    func detach() {
        AudioNetworkQueue.queue.async { [self] in
            session = nil
            firstPacket = nil
        }
    }

    func reset(generation: Int) {
        AudioNetworkQueue.queue.async { [self] in
            self.generation = generation
            latestControl = nil
        }
    }

    func control(_ message: AudioControl, generation: Int) {
        AudioNetworkQueue.queue.async { [self] in
            guard generation == self.generation else { return }
            latestControl = message
            if firstPacket == nil { session?.send(.audioControl(message)) }
        }
    }

    // Audio capture hands off on AudioNetworkQueue.
    func packet(_ packet: AudioPacket, generation: Int) {
        guard generation == self.generation, let session, !session.isClosed, let latestControl else { return }
        if let firstPacket {
            session.send(.audioControl(latestControl))
            self.firstPacket = nil
            firstPacket()
        }
        session.sendAudio(packet)
    }
}
