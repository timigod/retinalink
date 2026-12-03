/// Selection and call routing are independent of Core Audio. Effects are
/// expressed as a destination UID and applied by the capture pipeline.
package struct HALAudioRoutingState {
    package struct Decision: Equatable {
        package let selected: Bool
        package let paused: Bool
        package let switchTo: String?
    }

    private struct Suspension {
        let builtIn: String?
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
                                 microphoneActive: Bool, now: UInt64) -> Decision {
        let defaultChanged = defaultOutput != observedDefault
        observedDefault = defaultOutput
        if var paused = suspension {
            if defaultOutput != paused.builtIn && defaultOutput != driver, let defaultOutput {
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
                let restore = paused.wantsResume && defaultOutput == paused.builtIn && defaultOutput != nil
                return Decision(selected: restore || defaultOutput == driver || driverRunning,
                                paused: false, switchTo: restore ? driver : nil)
            }
            suspension = paused
            return Decision(selected: paused.wantsResume || defaultOutput == driver || driverRunning,
                            paused: true, switchTo: defaultOutput == driver ? builtIn : nil)
        }

        if defaultChanged, let defaultOutput, defaultOutput != driver { previous = defaultOutput }
        if microphoneActive && defaultOutput == driver {
            suspension = Suspension(builtIn: builtIn, wantsResume: true, resumeAt: nil)
            return Decision(selected: true, paused: true, switchTo: builtIn)
        }

        // An app may open the driver without selecting it system-wide. Keep
        // the default route in that case, and still prevent call audio echo.
        if microphoneActive && driverRunning {
            suspension = Suspension(builtIn: builtIn, wantsResume: false, resumeAt: nil)
            return Decision(selected: true, paused: true, switchTo: nil)
        }
        return Decision(selected: defaultOutput == driver || driverRunning, paused: false, switchTo: nil)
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
        let pausedOnBuiltIn = suspension?.wantsResume == true && defaultOutput != nil && defaultOutput == suspension?.builtIn
        guard defaultOutput == driver || pausedOnBuiltIn else { return nil }
        return previous ?? builtIn
    }
}
