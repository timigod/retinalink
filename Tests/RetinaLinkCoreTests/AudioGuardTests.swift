import RetinaLinkCore
import XCTest

final class AudioGuardTests: XCTestCase {
    func testOnlyBuiltInSpeakersQualify() {
        for uid in ["Bluetooth Output", "USB Headset", "Virtual Output"] {
            XCTAssertFalse(AudioGuardState.isBuiltInSpeakers(builtIn: false, uid: uid,
                                                              jackConnected: false, dataSource: nil))
        }
        XCTAssertFalse(AudioGuardState.isBuiltInSpeakers(builtIn: true, uid: "BuiltInHeadphoneOutputDevice",
                                                          jackConnected: false, dataSource: nil))
        XCTAssertFalse(AudioGuardState.isBuiltInSpeakers(builtIn: true, uid: "BuiltInSpeakerDevice",
                                                          jackConnected: true, dataSource: nil))
        XCTAssertFalse(AudioGuardState.isBuiltInSpeakers(builtIn: true, uid: "BuiltInSpeakerDevice",
                                                          jackConnected: false, dataSource: 0x6864_706e))
        XCTAssertTrue(AudioGuardState.isBuiltInSpeakers(builtIn: true, uid: "BuiltInSpeakerDevice",
                                                         jackConnected: false, dataSource: nil))
    }

    func testMicrophonePausesImmediatelyAndResumesOnlyAfterQuietOnSpeakers() {
        var guardState = AudioGuardState()
        XCTAssertEqual(guardState.route(now: 0, inputActive: false, appName: nil, output: .speakers), .speakers)
        XCTAssertEqual(guardState.route(now: 1, inputActive: true, appName: "Meeting", output: .speakers),
                       .microphone("Meeting"))
        let resumed = 2 + AudioGuardState.resumeDelayNs
        XCTAssertEqual(guardState.route(now: 2, inputActive: false, appName: nil, output: .speakers),
                       .microphone("Meeting"))
        XCTAssertEqual(guardState.route(now: resumed - 1, inputActive: false, appName: nil, output: .speakers),
                       .microphone("Meeting"))
        XCTAssertEqual(guardState.route(now: resumed, inputActive: false, appName: nil,
                                        output: .otherOutput("Headphones")), .otherOutput("Headphones"))
        XCTAssertEqual(guardState.route(now: resumed + 1, inputActive: false, appName: nil, output: .speakers), .speakers)
    }

    func testMicrophoneReactivationRestartsDebounceEvenWithoutAnAppName() {
        var guardState = AudioGuardState()
        _ = guardState.route(now: 1, inputActive: true, appName: nil, output: .speakers)
        _ = guardState.route(now: 2, inputActive: false, appName: nil, output: .speakers)
        let reactivation = AudioGuardState.resumeDelayNs
        XCTAssertEqual(guardState.route(now: reactivation, inputActive: true, appName: nil,
                                        output: .otherOutput("Headphones")), .microphone(nil))
        XCTAssertEqual(guardState.route(now: reactivation + 3, inputActive: false, appName: nil,
                                        output: .speakers), .microphone(nil))
    }

    func testSilentDenialRequiresTwoContinuousSecondsOfZerosDuringOutput() {
        var guardState = AudioGuardState()
        func sample(_ count: Int, output: Bool = true, signal: Bool = false) -> Bool {
            guardState.observesSilence(outputActive: output, containsSignal: signal, frames: count, sampleRate: 48_000)
        }
        XCTAssertFalse(sample(96_000, output: false))
        XCTAssertFalse(sample(95_999))
        XCTAssertFalse(sample(1, signal: true))
        XCTAssertFalse(sample(95_999))
        XCTAssertFalse(sample(0))
        XCTAssertTrue(sample(1))
        XCTAssertFalse(sample(0, output: false))
        XCTAssertFalse(sample(1))
    }
}
