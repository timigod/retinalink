import AudioToolbox
import CoreAudio
import Foundation
import RetinaLinkCore

package struct AudioOutputDevice: Equatable {
    let id: AudioDeviceID

    static let system = AudioObjectID(kAudioObjectSystemObject)
    static var defaultProperty: AudioObjectPropertyAddress { address(kAudioHardwarePropertyDefaultOutputDevice) }

    package static var current: Self? {
        guard let id = read(system, defaultProperty, AudioDeviceID(0)), id != kAudioObjectUnknown else { return nil }
        return Self(id: id)
    }

    static let devicesListProperty = address(kAudioHardwarePropertyDevices)
    static let plugInListProperty = address(kAudioHardwarePropertyPlugInList)

    static func allOutputDevices() -> [Self] {
        (AudioActivityMonitor.objectIDs(devicesListProperty) ?? [])
            .map { Self(id: $0) }
            .filter(\.hasOutputStreams)
    }

    static func find(uid: String) -> Self? {
        if let device = allOutputDevices().first(where: { $0.uid == uid }) { return device }
        let qualifier = uid as CFString
        var property = address(kAudioHardwarePropertyTranslateUIDToDevice)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var id = AudioDeviceID(kAudioObjectUnknown)
        let result = withUnsafeBytes(of: qualifier) {
            AudioObjectGetPropertyData(system, &property, UInt32($0.count), $0.baseAddress, &size, &id)
        }
        guard result == noErr, id != kAudioObjectUnknown else { return nil }
        let device = Self(id: id)
        return device.hasOutputStreams ? device : nil
    }

    static var builtInSpeakers: Self? { allOutputDevices().first(where: \.isBuiltInSpeakers) }

    static func setDefault(_ device: Self) -> Bool { write(system, defaultProperty, device.id) }

    var isRunningSomewhere: Bool {
        (Self.read(id, Self.address(kAudioDevicePropertyDeviceIsRunningSomewhere), UInt32(0)) ?? 0) != 0
    }

    private var hasOutputStreams: Bool {
        var streams = Self.output(kAudioDevicePropertyStreams)
        var bytes: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &bytes) == noErr && bytes > 0
    }

    private static let virtualVolume = kAudioHardwareServiceDeviceProperty_VirtualMainVolume
    private static var volumeProperties: [AudioObjectPropertyAddress] {
        [output(kAudioDevicePropertyVolumeScalar), output(virtualVolume),
         output(kAudioDevicePropertyVolumeScalar, 1), output(kAudioDevicePropertyVolumeScalar, 2)]
    }
    private static var muteProperties: [AudioObjectPropertyAddress] {
        (0...2).map { output(kAudioDevicePropertyMute, $0) }
    }

    var name: String { Self.string(id, kAudioObjectPropertyName) ?? "Audio output" }
    var uid: String? { Self.string(id, kAudioDevicePropertyDeviceUID) }
    var transportType: UInt32? { Self.read(id, Self.address(kAudioDevicePropertyTransportType), 0) }

    private static let jack = output(kAudioDevicePropertyJackIsConnected)
    private static let dataSource = output(kAudioDevicePropertyDataSource)

    var isBuiltInSpeakers: Bool {
        func jackConnected(_ element: UInt32) -> Bool {
            (Self.read(id, Self.output(kAudioDevicePropertyJackIsConnected, element), UInt32(0)) ?? 0) != 0
        }
        guard transportType == kAudioDeviceTransportTypeBuiltIn, hasOutputStreams else { return false }
        return AudioGuardState.isBuiltInSpeakers(
            builtIn: true,
            uid: uid ?? "", jackConnected: (0...2).contains(where: jackConnected),
            dataSource: Self.read(id, Self.dataSource, UInt32(0))
        )
    }

    var properties: [AudioObjectPropertyAddress] {
        Self.volumeProperties + Self.muteProperties + [Self.jack, Self.dataSource,
            Self.output(kAudioDevicePropertyJackIsConnected, 1), Self.output(kAudioDevicePropertyJackIsConnected, 2)]
    }

    static func string(_ id: AudioObjectID, _ selector: UInt32) -> String? {
        read(id, address(selector), Optional<CFString>.none).flatMap { $0 as String? }
    }

    package var volume: Float? {
        let settings = Self.volumeProperties.map {
            Self.read(id, $0, Float32(0)).flatMap { $0.isFinite && (0...1).contains($0) ? $0 : nil }
        }
        let channels = settings.dropFirst(2).compactMap { $0 }
        return settings[0] ?? settings[1] ?? (channels.isEmpty ? nil : channels.reduce(0, +) / Float(channels.count))
    }

    var muted: Bool? {
        let settings = Self.muteProperties.map { Self.read(id, $0, UInt32(0)) }
        let channels = settings.dropFirst().compactMap { $0 }
        return settings[0].map { $0 != 0 } ?? (channels.isEmpty ? nil : channels.allSatisfy { $0 != 0 })
    }

    package final class Snapshot {
        let device: AudioOutputDevice
        private let volumes: [(AudioObjectPropertyAddress, Float32)]
        private let mutes: [(AudioObjectPropertyAddress, UInt32)]
        private var changedVolume = false
        private var changedMute = false

        package init(device: AudioOutputDevice) {
            self.device = device
            volumes = Self.values(device, AudioOutputDevice.volumeProperties, Float32(0))
            mutes = Self.values(device, AudioOutputDevice.muteProperties, UInt32(0))
        }

        /// HAL scalars and mute flags are both four bytes. The optional
        /// writer lets the loopback verify which controls would be touched.
        package func apply(volume: Float?, muted: Bool, fallbackGain: Float,
                           write: ((AudioObjectPropertyAddress, UInt32) -> Bool)? = nil) -> Float {
            let write = write ?? { AudioOutputDevice.write(self.device.id, $0, $1) }
            let hardwareVolume = volume.map { value in
                Self.apply(volumes.map { $0.0 }, value: value.bitPattern, write: write)
            } ?? false
            let hardwareMute = Self.apply(mutes.map { $0.0 }, value: muted ? 1 : 0, write: write)
            changedVolume = changedVolume || hardwareVolume
            changedMute = changedMute || hardwareMute
            return hardwareVolume ? 1 : (volume ?? fallbackGain)
        }

        func restore() {
            // Restore virtual/master first, then per-channel values so any
            // preexisting balance or independent mute values return exactly.
            if changedVolume {
                for (property, value) in volumes { _ = AudioOutputDevice.write(device.id, property, value) }
            }
            if changedMute {
                for (property, value) in mutes { _ = AudioOutputDevice.write(device.id, property, value) }
            }
        }

        private static func values<T>(_ device: AudioOutputDevice, _ properties: [AudioObjectPropertyAddress], _ zero: T)
            -> [(AudioObjectPropertyAddress, T)] {
            properties.compactMap { property in
                guard AudioOutputDevice.isSettable(device.id, property),
                      let value = AudioOutputDevice.read(device.id, property, zero) else { return nil }
                return (property, value)
            }
        }

        private static func apply(_ controls: [AudioObjectPropertyAddress], value: UInt32,
                                  write: (AudioObjectPropertyAddress, UInt32) -> Bool) -> Bool {
            for property in controls where property.mElement == kAudioObjectPropertyElementMain {
                if write(property, value) { return true }
            }
            var changed = false
            for property in controls where property.mElement != kAudioObjectPropertyElementMain {
                let set = write(property, value)
                changed = changed || set
            }
            return changed
        }
    }

    static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    static func output(_ selector: AudioObjectPropertySelector, _ element: UInt32 = 0) -> AudioObjectPropertyAddress {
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

// Immutable registration. Its block only calls the supplied Sendable callback.
struct AudioPropertyObservation: @unchecked Sendable {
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
