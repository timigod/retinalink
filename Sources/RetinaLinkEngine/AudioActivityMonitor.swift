import AppKit
import CoreAudio
import Foundation

/// Core Audio process properties include helper processes and non-default
/// devices. Nothing here opens an input, an output, or a tap.
final class AudioActivityMonitor: @unchecked Sendable {
    struct Activity {
        let inputPID: pid_t?
        let inputActive: Bool
        let outputActive: Bool
        let readable: Bool
    }

    private static let list = AudioOutputDevice.address(kAudioHardwarePropertyProcessObjectList)
    private static let pid = AudioOutputDevice.address(kAudioProcessPropertyPID)
    private static let input = AudioOutputDevice.address(kAudioProcessPropertyIsRunningInput)
    private static let output = AudioOutputDevice.address(kAudioProcessPropertyIsRunningOutput)
    private let queue: DispatchQueue
    private let changed: @Sendable () -> Void
    private let localPID = getpid()
    private var listObservation: AudioPropertyObservation?
    private var observations: [AudioObjectID: [AudioPropertyObservation]] = [:]
    private var processIDs: [AudioObjectID]?
    private let ownObjectID: AudioObjectID?

    init(queue: DispatchQueue, changed: @escaping @Sendable () -> Void) {
        self.queue = queue
        self.changed = changed
        ownObjectID = Self.ownProcessObject()
        listObservation = AudioPropertyObservation(id: AudioOutputDevice.system, property: Self.list, queue: queue) {
            [weak self] in
            self?.refresh()
            self?.changed()
        }
        refresh()
    }

    func refresh() {
        processIDs = Self.objectIDs(Self.list)
        let peers = Set((processIDs ?? []).filter {
            $0 != ownObjectID && AudioOutputDevice.read($0, Self.pid, pid_t(0)) != localPID
        })
        for object in observations.keys.filter({ !peers.contains($0) }) {
            observations.removeValue(forKey: object)?.forEach { $0.remove() }
        }
        for object in peers where observations[object] == nil {
            observations[object] = [Self.input, Self.output].compactMap { property in
                AudioPropertyObservation(id: object, property: property, queue: queue, changed: changed)
            }
        }
    }

    func read() -> Activity {
        var inputPID: pid_t?
        var inputActive = false
        var outputActive = false
        var readable = processIDs != nil
        for object in (processIDs ?? []) where object != ownObjectID {
            let pid = AudioOutputDevice.read(object, Self.pid, pid_t(0))
            if pid == localPID { continue }
            if let input = AudioOutputDevice.read(object, Self.input, UInt32(0)) {
                if input != 0 {
                    inputActive = true
                    if inputPID == nil { inputPID = pid }
                }
            } else {
                readable = false
            }
            if let output = AudioOutputDevice.read(object, Self.output, UInt32(0)), output != 0 {
                outputActive = true
            }
        }
        return Activity(inputPID: inputPID, inputActive: inputActive, outputActive: outputActive, readable: readable)
    }

    static func appName(for pid: pid_t?) -> String? {
        pid.flatMap { NSRunningApplication(processIdentifier: $0)?.localizedName }
    }

    static func ownProcessObject() -> AudioObjectID? {
        var pid = getpid()
        var address = AudioOutputDevice.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let result = AudioObjectGetPropertyData(AudioOutputDevice.system, &address, UInt32(MemoryLayout<pid_t>.size),
                                               &pid, &size, &object)
        return result == noErr && object != kAudioObjectUnknown ? object : nil
    }

    static func objectIDs(_ address: AudioObjectPropertyAddress) -> [AudioObjectID]? {
        let system = AudioOutputDevice.system
        var address = address
        var bytes: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &bytes) == noErr else { return nil }
        let stride = MemoryLayout<AudioObjectID>.stride
        guard bytes > 0 else { return [] }
        guard Int(bytes) % stride == 0 else { return nil }
        var objects = [AudioObjectID](repeating: 0, count: Int(bytes) / stride)
        let status = objects.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(system, &address, 0, nil, &bytes, $0.baseAddress!)
        }
        guard status == noErr, Int(bytes) / stride <= objects.count else { return nil }
        return Array(objects.prefix(Int(bytes) / stride))
    }

    deinit {
        listObservation?.remove()
        for group in observations.values { group.forEach { $0.remove() } }
    }
}
