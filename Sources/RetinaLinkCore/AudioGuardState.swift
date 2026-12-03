/// Pure routing and signal checks. The caller supplies a monotonic clock and
/// counts captured source frames, so neither guard depends on timer cadence.
package struct AudioGuardState {
    package enum Route: Equatable {
        case speakers
        case microphone(String?)
        case otherOutput(String)
        case unavailable
    }

    package static let resumeDelayNs: UInt64 = 1_500_000_000
    private var microphone: (appName: String?, resumeAt: UInt64?)?
    private var silentFrames = 0

    package init() {}

    package static func isBuiltInSpeakers(builtIn: Bool, uid: String, jackConnected: Bool,
                                         dataSource: UInt32?) -> Bool {
        builtIn && !uid.isEmpty && !uid.lowercased().contains("headphone")
            && !jackConnected && dataSource != 0x6864_706e // 'hdpn'
    }

    package mutating func route(now: UInt64, inputActive: Bool, appName: String?,
                                output: Route) -> Route {
        if inputActive {
            microphone = (appName, nil)
        } else if let previous = microphone {
            let deadline = previous.resumeAt ?? now + Self.resumeDelayNs
            microphone = now < deadline ? (previous.appName, deadline) : nil
        }
        if let microphone { return .microphone(microphone.appName) }
        return output
    }

    package mutating func observesSilence(outputActive: Bool, containsSignal: Bool,
                                          frames: Int, sampleRate: Double) -> Bool {
        guard outputActive, !containsSignal else {
            resetSignal()
            return false
        }
        let limit = Int((sampleRate * 2).rounded(.up))
        silentFrames = min(limit, silentFrames + frames)
        return silentFrames >= limit
    }

    package mutating func resetSignal() { silentFrames = 0 }
}
