/// Selection and call routing are independent of Core Audio. Effects are
/// expressed as a destination UID and applied by the capture pipeline.
package struct HALAudioRoutingState {
    package struct Decision: Equatable {
        package let selected: Bool
        package let paused: Bool
        package let switchTo: String?
    }

    private struct Suspension {
        let fallback: String?
        var wantsResume: Bool
        var resumeAt: UInt64?
    }

    private let driver: String
    private var previous: String?
    private var observedDefault: String?
    private var suspension: Suspension?

    package init(driverUID: String, initialDefault: String?) {
        driver = driverUID
        previous = initialDefault == driverUID ? nil : initialDefault
        observedDefault = initialDefault
    }

    package mutating func update(defaultOutput: String?, builtIn: String?, driverRunning: Bool,
                                 microphoneActive: Bool, now: UInt64, isAvailable: (String) -> Bool = { _ in true }) -> Decision {
        let defaultChanged = defaultOutput != observedDefault
        observedDefault = defaultOutput
        if var paused = suspension {
            if defaultOutput == driver, microphoneActive,
               let fallback = paused.fallback, !isAvailable(fallback) {
                suspension = nil
                return Decision(selected: true, paused: false, switchTo: nil)
            }
            if defaultOutput != paused.fallback && defaultOutput != driver, let defaultOutput {
                paused.wantsResume = false
                previous = defaultOutput
            }
            if microphoneActive {
                paused.resumeAt = nil
            } else if paused.resumeAt == nil {
                paused.resumeAt = now + AudioGuardState.resumeDelayNs
            }
            if let resumeAt = paused.resumeAt, now >= resumeAt {
                suspension = nil
                let restore = paused.wantsResume && defaultOutput == paused.fallback && defaultOutput != nil
                return Decision(selected: restore || defaultOutput == driver,
                                paused: false, switchTo: restore ? driver : nil)
            }
            suspension = paused
            return Decision(selected: paused.wantsResume || defaultOutput == driver,
                            paused: true, switchTo: defaultOutput == driver ? paused.fallback : nil)
        }

        if defaultChanged, let defaultOutput, defaultOutput != driver { previous = defaultOutput }
        if microphoneActive && defaultOutput == driver {
            guard let fallback = builtIn ?? previous, fallback != driver, isAvailable(fallback) else {
                return Decision(selected: true, paused: false, switchTo: nil)
            }
            suspension = Suspension(fallback: fallback, wantsResume: true, resumeAt: nil)
            return Decision(selected: true, paused: true, switchTo: fallback)
        }

        // An app may open the driver without selecting it system-wide. Keep
        // the default route in that case, and still prevent call audio echo.
        if microphoneActive && driverRunning {
            suspension = Suspension(fallback: defaultOutput, wantsResume: false, resumeAt: nil)
            return Decision(selected: false, paused: true, switchTo: nil)
        }
        return Decision(selected: defaultOutput == driver, paused: false, switchTo: nil)
    }

    package mutating func select(_ selected: Bool, defaultOutput: String?, builtIn: String?) -> String? {
        let target = selected ? driver : restoreOnStop(defaultOutput: defaultOutput, builtIn: builtIn)
        if selected, let defaultOutput, defaultOutput != driver, suspension == nil {
            previous = defaultOutput
        }
        suspension = nil
        return target == defaultOutput ? nil : target
    }

    package func restoreOnStop(defaultOutput: String?, builtIn: String?) -> String? {
        let pausedOnFallback = suspension?.wantsResume == true && defaultOutput != nil && defaultOutput == suspension?.fallback
        guard defaultOutput == driver || pausedOnFallback else { return nil }
        return previous ?? builtIn
    }
}
