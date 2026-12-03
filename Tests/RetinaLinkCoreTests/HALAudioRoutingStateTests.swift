import RetinaLinkCore
import XCTest

final class HALAudioRoutingStateTests: XCTestCase {
    private let builtIn = "Built-in Speakers"
    private let driver = "RetinaLink Output"
    private let headphones = "Headphones"

    func testReadyUntilSelectedOrOpenedByAnApp() {
        var state = HALAudioRoutingState(driverUID: driver, initialDefault: builtIn)
        XCTAssertFalse(state.update(defaultOutput: builtIn, builtIn: builtIn, driverRunning: false,
                                    microphoneActive: false, now: 0).selected)
        XCTAssertTrue(state.update(defaultOutput: builtIn, builtIn: builtIn, driverRunning: true,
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
}
