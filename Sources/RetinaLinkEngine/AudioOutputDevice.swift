import AudioToolbox
import CoreAudio
import Foundation

struct AudioOutputDevice: Equatable {
    let id: AudioDeviceID

    static let system = AudioObjectID(kAudioObjectSystemObject)
    static var defaultProperty: AudioObjectPropertyAddress { address(kAudioHardwarePropertyDefaultOutputDevice) }

    static var current: Self? {
        guard let id = read(system, defaultProperty, AudioDeviceID(0)), id != kAudioObjectUnknown else { return nil }
        return Self(id: id)
    }

    private static let virtualVolume = kAudioHardwareServiceDeviceProperty_VirtualMainVolume
    private static var volumeProperties: [AudioObjectPropertyAddress] {
        [output(kAudioDevicePropertyVolumeScalar), output(virtualVolume),
         output(kAudioDevicePropertyVolumeScalar, 1), output(kAudioDevicePropertyVolumeScalar, 2)]
    }
    private static var muteProperties: [AudioObjectPropertyAddress] {
        (0...2).map { output(kAudioDevicePropertyMute, $0) }
    }

    var properties: [AudioObjectPropertyAddress] { Self.volumeProperties + Self.muteProperties }

    var volume: Float {
        let settings = Self.volumeProperties.map { Self.read(id, $0, Float32(0)) }
        let channels = settings.dropFirst(2).compactMap { $0 }
        return settings[0] ?? settings[1] ?? (channels.isEmpty ? 1 : channels.reduce(0, +) / Float(channels.count))
    }

    var muted: Bool {
        let settings = Self.muteProperties.map { Self.read(id, $0, UInt32(0)) }
        let channels = settings.dropFirst().compactMap { $0 }
        return settings[0].map { $0 != 0 } ?? (!channels.isEmpty && channels.allSatisfy { $0 != 0 })
    }

    struct Snapshot {
        let device: AudioOutputDevice
        private let volumes: [(AudioObjectPropertyAddress, Float32)]
        private let mutes: [(AudioObjectPropertyAddress, UInt32)]

        init(device: AudioOutputDevice) {
            self.device = device
            volumes = Self.values(device, AudioOutputDevice.volumeProperties, Float32(0))
            mutes = Self.values(device, AudioOutputDevice.muteProperties, UInt32(0))
        }

        /// Mixer fallback is used when a hardware setting is unavailable or fails.
        func apply(volume: Float, muted: Bool) -> Float {
            let hardwareVolume = Self.apply(device, volumes, value: volume)
            let hardwareMute = Self.apply(device, mutes, value: muted ? 1 : 0)
            if muted && !hardwareMute { return 0 }
            return hardwareVolume ? 1 : volume
        }

        func restore() {
            // Restore virtual/master first, then per-channel values so any
            // preexisting balance or independent mute values return exactly.
            for (property, value) in volumes { _ = AudioOutputDevice.write(device.id, property, value) }
            for (property, value) in mutes { _ = AudioOutputDevice.write(device.id, property, value) }
        }

        private static func values<T>(_ device: AudioOutputDevice, _ properties: [AudioObjectPropertyAddress], _ zero: T)
            -> [(AudioObjectPropertyAddress, T)] {
            properties.compactMap { property in
                guard AudioOutputDevice.isSettable(device.id, property),
                      let value = AudioOutputDevice.read(device.id, property, zero) else { return nil }
                return (property, value)
            }
        }

        private static func apply<T>(_ device: AudioOutputDevice, _ controls: [(AudioObjectPropertyAddress, T)],
                                     value: T) -> Bool {
            for (property, _) in controls where property.mElement == kAudioObjectPropertyElementMain {
                if AudioOutputDevice.write(device.id, property, value) { return true }
            }
            var changed = false
            for (property, _) in controls where property.mElement != kAudioObjectPropertyElementMain {
                let set = AudioOutputDevice.write(device.id, property, value)
                changed = changed || set
            }
            return changed
        }
    }

    static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func output(_ selector: AudioObjectPropertySelector, _ element: UInt32 = 0) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeOutput, mElement: element)
    }

    static func read<T>(_ id: AudioObjectID, _ property: AudioObjectPropertyAddress, _ initial: T) -> T? {
        var property = property
        guard AudioObjectHasProperty(id, &property) else { return nil }
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutableBytes(of: &value) {
            AudioObjectGetPropertyData(id, &property, 0, nil, &size, $0.baseAddress!)
        }
        return status == noErr ? value : nil
    }

    private static func isSettable(_ id: AudioObjectID, _ property: AudioObjectPropertyAddress) -> Bool {
        var property = property
        var settable = DarwinBoolean(false)
        return AudioObjectIsPropertySettable(id, &property, &settable) == noErr && settable.boolValue
    }

    private static func write<T>(_ id: AudioObjectID, _ property: AudioObjectPropertyAddress, _ value: T) -> Bool {
        var property = property
        return withUnsafeBytes(of: value) {
            AudioObjectSetPropertyData(id, &property, 0, nil, UInt32($0.count), $0.baseAddress!) == noErr
        }
    }
}

// Each registration retains the exact queue, property, and block for removal.
struct AudioPropertyObservation {
    private let id: AudioObjectID
    private let property: AudioObjectPropertyAddress
    private let queue: DispatchQueue
    private let block: AudioObjectPropertyListenerBlock

    init?(id: AudioObjectID, property: AudioObjectPropertyAddress, queue: DispatchQueue,
          changed: @escaping @Sendable () -> Void) {
        var address = property
        let block: AudioObjectPropertyListenerBlock = { _, _ in changed() }
        guard AudioObjectHasProperty(id, &address),
              AudioObjectAddPropertyListenerBlock(id, &address, queue, block) == noErr else { return nil }
        self.id = id
        self.property = property
        self.queue = queue
        self.block = block
    }

    func remove() {
        var address = property
        AudioObjectRemovePropertyListenerBlock(id, &address, queue, block)
    }
}
