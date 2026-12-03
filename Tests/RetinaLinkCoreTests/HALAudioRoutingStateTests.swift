import Network
import RetinaLinkCore
@testable import RetinaLinkEngine
import Synchronization
import XCTest

final class HALAudioRoutingStateTests: XCTestCase {
    private let builtIn = "Built-in Speakers"
    private let driver = "RetinaLink Output"
    private let headphones = "Headphones"

    func testReadyUntilSelectedOrOpenedByAnApp() {
        var state = HALAudioRoutingState(driverUID: driver, initialDefault: builtIn)
        XCTAssertFalse(state.update(defaultOutput: builtIn, builtIn: builtIn, driverRunning: false,
                                    microphoneActive: false, now: 0).selected)
        XCTAssertFalse(state.update(defaultOutput: "AirPods", builtIn: builtIn, driverRunning: true,
                                    microphoneActive: false, now: 1).selected)
        XCTAssertEqual(state.select(true, defaultOutput: builtIn, builtIn: builtIn), driver)
        XCTAssertTrue(state.update(defaultOutput: driver, builtIn: builtIn, driverRunning: false,
                                   microphoneActive: false, now: 2).selected)
        XCTAssertEqual(state.select(false, defaultOutput: driver, builtIn: builtIn), builtIn)
    }

    func testCallSuspendsDefaultAndResumesAfterDebounce() {
        var state = HALAudioRoutingState(driverUID: driver, initialDefault: headphones)
        let call = state.update(defaultOutput: driver, builtIn: builtIn, driverRunning: true,
                                microphoneActive: true, now: 0)
        XCTAssertTrue(call.paused)
        XCTAssertEqual(call.switchTo, builtIn)
        XCTAssertEqual(state.restoreOnStop(defaultOutput: builtIn, builtIn: builtIn), headphones)
        let quiet = state.update(defaultOutput: builtIn, builtIn: builtIn, driverRunning: false,
                                 microphoneActive: false, now: 100)
        XCTAssertTrue(quiet.paused)
        XCTAssertNil(quiet.switchTo)
        let deadline = 100 + AudioGuardState.resumeDelayNs
        XCTAssertTrue(state.update(defaultOutput: builtIn, builtIn: builtIn, driverRunning: false,
                                   microphoneActive: false, now: deadline - 1).paused)
        let resumed = state.update(defaultOutput: builtIn, builtIn: builtIn, driverRunning: false,
                                   microphoneActive: false, now: deadline)
        XCTAssertFalse(resumed.paused)
        XCTAssertEqual(resumed.switchTo, driver)
        XCTAssertEqual(state.restoreOnStop(defaultOutput: driver, builtIn: builtIn), headphones)
    }

    func testManualHeadphoneChangeWinsOverAutomaticRestore() {
        var state = HALAudioRoutingState(driverUID: driver, initialDefault: builtIn)
        _ = state.update(defaultOutput: driver, builtIn: builtIn, driverRunning: true, microphoneActive: true, now: 0)
        _ = state.update(defaultOutput: headphones, builtIn: builtIn, driverRunning: false, microphoneActive: true, now: 1)
        _ = state.update(defaultOutput: headphones, builtIn: builtIn, driverRunning: false, microphoneActive: false, now: 2)
        let resumed = state.update(defaultOutput: headphones, builtIn: builtIn, driverRunning: false,
                                   microphoneActive: false, now: 2 + AudioGuardState.resumeDelayNs)
        XCTAssertFalse(resumed.paused)
        XCTAssertFalse(resumed.selected)
        XCTAssertNil(resumed.switchTo)
        XCTAssertNil(state.restoreOnStop(defaultOutput: headphones, builtIn: builtIn))
    }

    func testAppSpecificRoutingPausesPCMWithoutChangingDefault() {
        var state = HALAudioRoutingState(driverUID: driver, initialDefault: headphones)
        let call = state.update(defaultOutput: headphones, builtIn: builtIn, driverRunning: true,
                                microphoneActive: true, now: 0)
        XCTAssertTrue(call.paused)
        XCTAssertNil(call.switchTo)
        XCTAssertNil(state.restoreOnStop(defaultOutput: headphones, builtIn: builtIn))
    }

    func testCallUsesWiredHeadphonesWhenInternalSpeakersAreUnavailable() {
        var state = HALAudioRoutingState(driverUID: driver, initialDefault: headphones)
        let paused = state.update(defaultOutput: driver, builtIn: nil, driverRunning: true,
                                  microphoneActive: true, now: 0)
        XCTAssertTrue(paused.selected)
        XCTAssertTrue(paused.paused)
        XCTAssertEqual(paused.switchTo, headphones)
        let quiet = state.update(defaultOutput: headphones, builtIn: nil, driverRunning: false,
                                 microphoneActive: false, now: 1)
        XCTAssertTrue(quiet.paused)
        XCTAssertNil(quiet.switchTo)
        let resumed = state.update(defaultOutput: headphones, builtIn: nil, driverRunning: false,
                                   microphoneActive: false, now: 1 + AudioGuardState.resumeDelayNs)
        XCTAssertFalse(resumed.paused)
        XCTAssertEqual(resumed.switchTo, driver)
    }

    func testCallRemainsAudibleWhenNoOtherOutputIsAvailable() {
        var state = HALAudioRoutingState(driverUID: driver, initialDefault: driver)
        let decision = state.update(defaultOutput: driver, builtIn: nil, driverRunning: true,
                                    microphoneActive: true, now: 0)
        XCTAssertFalse(decision.paused)
        XCTAssertTrue(decision.selected)
        XCTAssertNil(decision.switchTo)

        var disconnected = HALAudioRoutingState(driverUID: driver, initialDefault: headphones)
        let unplugged = disconnected.update(defaultOutput: driver, builtIn: nil, driverRunning: true,
                                             microphoneActive: true, now: 0, isAvailable: { _ in false })
        XCTAssertFalse(unplugged.paused)
    }

    func testPauseAndResumeDiscardQueuedFramesEvenAfterStopIO() {
        for paused in [true, false] {
            XCTAssertEqual(HALAudioCapturePipeline.drainAction(
                paused: paused, pauseChanged: true, transportChanged: false,
                running: false, wasRunning: false, pollDue: false), .discard)
        }
        XCTAssertEqual(HALAudioCapturePipeline.drainAction(
            paused: false, pauseChanged: false, transportChanged: false,
            running: false, wasRunning: true, pollDue: false), .finishTail)
        XCTAssertNil(HALAudioCapturePipeline.drainAction(
            paused: true, pauseChanged: false, transportChanged: false,
            running: false, wasRunning: true, pollDue: true))
    }

    @MainActor
    func testSamePeerUpgradeAndAudioRetryKeepTheSelectedLease() async throws {
        let first = try Loopback()
        let second = try Loopback()
        defer {
            first.stop()
            second.stop()
        }
        try await waitUntil("listeners") { first.ready && second.ready }
        let firstPort = try XCTUnwrap(first.listener.port?.rawValue)
        let secondPort = try XCTUnwrap(second.listener.port?.rawValue)
        let driver = TestDriver()
        let stream = SenderAudioStream(driver: driver)
        defer { stream.stop() }

        stream.start(host: "127.0.0.1", port: firstPort, controlVersion: AudioControl.protocolVersion,
                     peerName: "Display", mode: .outputDevice) { _ in }
        try await waitUntil("initial socket") { driver.starts == 1 }
        stream.setSelected(true)
        XCTAssertTrue(driver.selected)
        let stops = driver.stops

        stream.start(host: "127.0.0.1", port: secondPort, controlVersion: AudioControl.protocolVersion,
                     peerName: "Display", mode: .outputDevice, preserveDriverSession: true) { _ in }
        try await waitUntil("replacement socket") { driver.starts == 2 && second.count == 1 }
        XCTAssertEqual(driver.stops, stops)
        XCTAssertTrue(driver.selected)

        second.closeLatest()
        try await waitUntil("retried socket") { driver.starts == 3 && second.count == 2 }
        XCTAssertEqual(driver.stops, stops)
        XCTAssertTrue(driver.selected)

        stream.stop()
        XCTAssertEqual(driver.stops, stops + 1)
        XCTAssertFalse(driver.selected)
    }

    @MainActor
    private func waitUntil(_ stage: String, _ check: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !check() {
            guard ContinuousClock.now < deadline else {
                throw HandoffTimeout(stage: stage)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private struct HandoffTimeout: Error { let stage: String }

    @MainActor
    private final class TestDriver: HALAudioStreaming {
        var starts = 0
        var stops = 0
        var selected = false

        func start(peerName: String, transport: HALAudioTransport) { starts += 1 }
        func detachTransport() {}
        func setSelected(_ value: Bool) { selected = value }
        func reevaluate() {}
        func stop() {
            stops += 1
            selected = false
        }
    }

    private final class Loopback: Sendable {
        let listener: NWListener
        private let connections = Mutex([TransportSession]())
        private let listening = Mutex(false)
        var ready: Bool { listening.withLock { $0 } }
        var count: Int { connections.withLock { $0.count } }

        init() throws {
            let parameters = TransportSession.audioTCPParameters()
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
            let queue = DispatchQueue(label: "RetinaLink.audio-handoff-test")
            listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [weak self] connection in
                let session = TransportSession(connection: connection, audio: true)
                self?.connections.withLock { $0.append(session) }
                session.start()
            }
            listener.stateUpdateHandler = { [weak self] state in
                if case .ready = state { self?.listening.withLock { $0 = true } }
            }
            listener.start(queue: queue)
        }

        func closeLatest() { connections.withLock { $0.last }?.disconnect(reason: "Test socket dropped") }

        func stop() {
            listener.cancel()
            connections.withLock { $0 }.forEach { $0.close() }
        }
    }
}
