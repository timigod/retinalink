@testable import RetinaLinkEngine
import XCTest

final class ScreensaverControllerTests: XCTestCase {
    @MainActor
    func testRequestsDismissalOnlyWhenSaverIsRunning() async {
        var stopRequests = 0
        XCTAssertFalse(ScreensaverController.requestStop(isRunning: { false }) { stopRequests += 1 })
        XCTAssertEqual(stopRequests, 0)
        XCTAssertTrue(ScreensaverController.requestStop(isRunning: { true }) { stopRequests += 1 })
        XCTAssertEqual(stopRequests, 1)
    }
}
