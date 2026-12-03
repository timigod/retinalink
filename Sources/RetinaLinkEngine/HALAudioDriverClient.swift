import CoreAudio
import Foundation
import RetinaLinkAudioDriver

struct HALAudioDriverClient {
    struct HeartbeatState {
        let active: Bool
        let running: Bool
        let volume: Float
        let muted: Bool
    }

    struct DrainedAudio {
        let pcm: Data
        let timestampNs: UInt64
        let running: Bool
        let droppedFrames: UInt64
        let volume: Float
        let muted: Bool
    }

    static let deviceUID = RETINALINK_AUDIO_DEVICE_UID
    private static let config = AudioOutputDevice.address(UInt32(kRetinaLinkAudioPropertyConfig))
    private let plugIn: AudioObjectID

    init?(plugIn: AudioObjectID? = Self.findPlugInID()) {
        guard let plugIn else { return nil }
        self.plugIn = plugIn
    }

    static func findPlugInID() -> AudioObjectID? {
        let ids = [Bundle.main.bundleIdentifier.map { "\($0).audio" }, "dev.retinalink.audio"].compactMap { $0 }
        for value in ids {
            let bundleID = value as CFString
            var property = AudioOutputDevice.address(kAudioHardwarePropertyTranslateBundleIDToPlugIn)
            var size = UInt32(MemoryLayout<AudioObjectID>.size)
            var id = AudioObjectID(kAudioObjectUnknown)
            let result = withUnsafeBytes(of: bundleID) {
                AudioObjectGetPropertyData(AudioOutputDevice.system, &property, UInt32($0.count),
                                           $0.baseAddress, &size, &id)
            }
            if result == noErr, exposesConfig(id) {
                return id
            }
        }
        return AudioActivityMonitor.objectIDs(AudioOutputDevice.plugInListProperty)?.first(where: exposesConfig)
    }

    static var isInstalled: Bool { findPlugInID() != nil }

    private static func exposesConfig(_ id: AudioObjectID) -> Bool {
        var property = config
        return id != kAudioObjectUnknown && AudioObjectHasProperty(id, &property)
    }

    func configure(active: Bool, name: String, volume: Float?, muted: Bool?) -> Bool {
        var dictionary: [String: Any] = ["active": active, "name": String(name.prefix(100))]
        if let volume { dictionary["volume"] = Double(volume) }
        if let muted { dictionary["muted"] = muted }
        let value = dictionary as CFDictionary
        var address = Self.config
        return withUnsafeBytes(of: value) {
            AudioObjectSetPropertyData(plugIn, &address, 0, nil, UInt32($0.count), $0.baseAddress!) == noErr
        }
    }

    func drainPCM() -> DrainedAudio? {
        guard let dictionary = read(UInt32(kRetinaLinkAudioPropertyDrainPCM)),
              let status = status(dictionary), status.active,
              let pcm = dictionary["pcm"] as? Data, pcm.count <= 65_536, pcm.count.isMultiple(of: 4),
              let timestamp = dictionary["timestampNs"] as? UInt64,
              let dropped = dictionary["droppedFrames"] as? UInt64 else { return nil }
        return DrainedAudio(pcm: pcm, timestampNs: timestamp, running: status.running, droppedFrames: dropped,
                            volume: status.volume, muted: status.muted)
    }

    func heartbeat() -> HeartbeatState? {
        read(UInt32(kRetinaLinkAudioPropertyHeartbeat)).flatMap(status)
    }

    private func read(_ selector: UInt32) -> [String: Any]? {
        let value = AudioOutputDevice.read(plugIn, AudioOutputDevice.address(selector), Optional<Unmanaged<CFDictionary>>.none)
        return (value ?? nil)?.takeRetainedValue() as? [String: Any]
    }

    private func status(_ dictionary: [String: Any]) -> HeartbeatState? {
        guard let active = dictionary["active"] as? Bool, let running = dictionary["running"] as? Bool,
              let volume = dictionary["volume"] as? Double, (0...1).contains(volume),
              let muted = dictionary["muted"] as? Bool else { return nil }
        return HeartbeatState(active: active, running: running, volume: Float(volume), muted: muted)
    }
}
