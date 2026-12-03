import Darwin
import Foundation
import OSLog

/// Requests normal screensaver dismissal from loginwindow. Authentication
/// remains entirely with macOS.
@MainActor
enum ScreensaverController {
    private struct API {
        let image: UnsafeMutableRawPointer
        let isRunning: @convention(c) () -> Bool
        let stop: @convention(c) () -> Void
    }

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "dev.retinalink", category: "display")
    private static let api: API? = {
        guard let image = dlopen("/System/Library/PrivateFrameworks/login.framework/login", RTLD_LAZY | RTLD_LOCAL)
        else {
            logger.warning("Could not load the system screensaver interface")
            return nil
        }
        guard let isRunning = dlsym(image, "SACScreenSaverIsRunning"),
              let stop = dlsym(image, "SACScreenSaverStopNow") else {
            logger.warning("Could not resolve the system screensaver functions")
            dlclose(image)
            return nil
        }
        // Keep the image loaded for the lifetime of these function pointers.
        return API(image: image, isRunning: unsafeBitCast(isRunning, to: (@convention(c) () -> Bool).self),
                   stop: unsafeBitCast(stop, to: (@convention(c) () -> Void).self))
    }()

    final class StopObservation: @unchecked Sendable {
        private let center = DistributedNotificationCenter.default()
        enum Event: Sendable {
            case saverStopped
            case unlocked
        }

        private let tokens: [NSObjectProtocol]

        init(_ notify: @escaping @Sendable (Event) -> Void) {
            let center = self.center
            tokens = [
                center.addObserver(forName: Notification.Name("com.apple.screensaver.didstop"),
                                   object: nil, queue: .main) { _ in notify(.saverStopped) },
                center.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"),
                                   object: nil, queue: .main) { _ in notify(.unlocked) },
            ]
        }

        deinit {
            tokens.forEach { center.removeObserver($0) }
        }
    }

    static func isRunning() -> Bool { api?.isRunning() ?? false }

    @discardableResult
    static func interruptIfRunning() -> Bool {
        guard let api, requestStop(isRunning: api.isRunning, stop: api.stop) else { return false }
        logger.info("Requested screensaver dismissal from loginwindow")
        return true
    }

    static func requestStop(isRunning: () -> Bool, stop: () -> Void) -> Bool {
        guard isRunning() else { return false }
        stop()
        return true
    }
}
