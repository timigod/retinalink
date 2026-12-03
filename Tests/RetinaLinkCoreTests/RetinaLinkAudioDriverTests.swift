import AudioToolbox
import CoreAudio
import CoreFoundation
import Foundation
import RetinaLinkAudioDriver
import Synchronization
import XCTest

final class RetinaLinkAudioDriverTests: XCTestCase {
    private struct PropertyChange: Equatable, Sendable {
        let object: AudioObjectID
        let selector: AudioObjectPropertySelector
    }

    private static let changes = Mutex([PropertyChange]())
    // The HAL retains the host interface for its lifetime, including its watchdog.
    private final class MockHost: @unchecked Sendable {
        let pointer = UnsafeMutablePointer<AudioServerPlugInHostInterface>.allocate(capacity: 1)

        init() {
            let interface = AudioServerPlugInHostInterface(PropertiesChanged: { _, object, count, addresses in
                // Immediate re-entry catches accidentally invoking the host
                // callback while the driver is holding its property mutex.
                if let driver = RetinaLinkAudioDriverTests.driver() {
                    let methods = driver.pointee!.pointee
                    var size: UInt32 = 0
                    var property = RetinaLinkAudioDriverTests.address(kAudioPlugInPropertyDeviceList)
                    _ = methods.GetPropertyDataSize(driver, 1, 42, &property, 0, nil, &size)
                    _ = methods.Release(driver)
                }
                RetinaLinkAudioDriverTests.changes.withLock { changes in
                    for address in UnsafeBufferPointer(start: addresses, count: Int(count)) {
                        changes.append(PropertyChange(object: object, selector: address.mSelector))
                    }
                }
                return noErr
            }, CopyFromStorage: { _, _, _ in kAudioHardwareUnsupportedOperationError },
               WriteToStorage: { _, _, _ in kAudioHardwareUnsupportedOperationError },
               DeleteFromStorage: { _, _ in kAudioHardwareUnsupportedOperationError },
               RequestDeviceConfigurationChange: { _, _, _, _ in kAudioHardwareUnsupportedOperationError })
            pointer.initialize(to: interface)
        }
    }
    private static let host = MockHost()
    private typealias Driver = AudioServerPlugInDriverRef
    private let client: pid_t = 42

    private static func driver() -> Driver? {
        let type = CFUUIDCreateFromString(nil, "443ABAB8-E7B3-491A-B985-BEB9187030DB" as CFString)!
        return RetinaLinkAudioPlugInFactory(nil, type)?.assumingMemoryBound(to: UnsafeMutablePointer<AudioServerPlugInDriverInterface>?.self)
    }

    private static func address(_ selector: UInt32, scope: UInt32 = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        .init(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private func start() throws -> Driver {
        let driver = try XCTUnwrap(Self.driver())
        let methods = driver.pointee!.pointee
        XCTAssertEqual(methods.Initialize(driver, Self.host.pointer), noErr)
        XCTAssertEqual(config(driver, active: false), noErr)
        Self.changes.withLock { $0.removeAll() }
        return driver
    }

    private func config(_ driver: Driver, active: Bool, name: String = "iMac (RetinaLink)",
                        timeout: Double = 3) -> OSStatus {
        let value = ["active": active, "name": name, "volume": 0.4, "muted": false,
                     "watchdogSeconds": timeout] as CFDictionary
        var property = Self.address(UInt32(kRetinaLinkAudioPropertyConfig))
        return withUnsafeBytes(of: value) {
            driver.pointee!.pointee.SetPropertyData(driver, 1, client, &property, 0, nil, UInt32($0.count), $0.baseAddress!)
        }
    }

    private func size(_ driver: Driver, _ object: AudioObjectID, _ selector: UInt32,
                      scope: UInt32 = kAudioObjectPropertyScopeGlobal) -> UInt32 {
        var property = Self.address(selector, scope: scope)
        var size: UInt32 = 0
        XCTAssertEqual(driver.pointee!.pointee.GetPropertyDataSize(driver, object, client, &property, 0, nil, &size), noErr)
        return size
    }

    private func read<T>(_ driver: Driver, _ object: AudioObjectID, _ selector: UInt32, _ initial: T,
                         scope: UInt32 = kAudioObjectPropertyScopeGlobal) -> T {
        var result = initial
        var property = Self.address(selector, scope: scope)
        var size: UInt32 = 0
        let status = withUnsafeMutableBytes(of: &result) {
            driver.pointee!.pointee.GetPropertyData(driver, object, client, &property, 0, nil, UInt32($0.count), &size,
                                                  $0.baseAddress!)
        }
        XCTAssertEqual(status, noErr)
        XCTAssertEqual(size, UInt32(MemoryLayout<T>.size))
        return result
    }

    private func set<T>(_ driver: Driver, _ object: AudioObjectID, _ selector: UInt32, _ value: T) {
        var property = Self.address(selector)
        let status = withUnsafeBytes(of: value) {
            driver.pointee!.pointee.SetPropertyData(driver, object, client, &property, 0, nil, UInt32($0.count), $0.baseAddress!)
        }
        XCTAssertEqual(status, noErr)
    }

    private func dictionary(_ driver: Driver, _ selector: Int) throws -> [String: Any] {
        let value = read(driver, 1, UInt32(selector), Optional<Unmanaged<CFDictionary>>.none)
        return try XCTUnwrap(value?.takeRetainedValue() as? [String: Any])
    }

    private func waitForChange(_ object: UInt32, _ selector: UInt32, within timeout: Duration = .seconds(1)) {
        let change = PropertyChange(object: object, selector: selector)
        let deadline = ContinuousClock.now + timeout
        repeat {
            let seen = Self.changes.withLock { list in
                guard let index = list.firstIndex(of: change) else { return false }
                list.remove(at: index)
                return true
            }
            if seen { return }
            Thread.sleep(forTimeInterval: 0.005)
        } while ContinuousClock.now < deadline
        XCTFail("Missing HAL notification for object \(object), property \(selector)")
    }

    func testDriverPublishesOutputControlsAndDrainsExactStereoPCM() throws {
        let driver = try start()
        let methods = driver.pointee!.pointee
        defer { _ = config(driver, active: false); _ = methods.Release(driver) }
        let interface = CFUUIDCreateFromString(nil, "EEA5773D-CC43-49F1-8E00-8F96E7D23B17" as CFString)!
        var queried: UnsafeMutableRawPointer?
        XCTAssertEqual(methods.QueryInterface(UnsafeMutableRawPointer(driver), CFUUIDGetUUIDBytes(interface), &queried), 0)
        XCTAssertEqual(queried, UnsafeMutableRawPointer(driver))
        _ = methods.Release(queried)

        XCTAssertEqual(size(driver, 1, kAudioPlugInPropertyDeviceList), 0)
        XCTAssertEqual(size(driver, 1, kAudioObjectPropertyCustomPropertyInfoList),
                       UInt32(3 * MemoryLayout<AudioServerPlugInCustomPropertyInfo>.stride))
        XCTAssertEqual(config(driver, active: true), noErr)
        waitForChange(1, kAudioPlugInPropertyDeviceList)
        XCTAssertEqual(read(driver, 1, kAudioPlugInPropertyDeviceList, UInt32(0)), 2)
        for (selector, expected) in [(kAudioObjectPropertyName, "iMac (RetinaLink)"),
                                      (kAudioDevicePropertyDeviceUID, "dev.retinalink.audio.output")] {
            let value = read(driver, 2, selector, Optional<Unmanaged<CFString>>.none)
            XCTAssertEqual(value?.takeRetainedValue() as String?, expected)
        }
        XCTAssertEqual(size(driver, 2, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput), 0)
        XCTAssertEqual(read(driver, 2, kAudioDevicePropertyStreams, UInt32(0), scope: kAudioObjectPropertyScopeOutput), 3)
        let format = read(driver, 3, kAudioStreamPropertyVirtualFormat, AudioStreamBasicDescription())
        XCTAssertEqual(format.mSampleRate, 48_000)
        XCTAssertEqual(format.mChannelsPerFrame, 2)
        XCTAssertEqual(format.mBitsPerChannel, 32)
        XCTAssertEqual(format.mBytesPerFrame, 8)
        XCTAssertEqual(format.mFormatFlags & kAudioFormatFlagIsFloat, kAudioFormatFlagIsFloat)
        XCTAssertEqual(read(driver, 4, kAudioObjectPropertyClass, UInt32(0)), kAudioVolumeControlClassID)
        XCTAssertEqual(read(driver, 5, kAudioObjectPropertyClass, UInt32(0)), kAudioMuteControlClassID)
        set(driver, 4, kAudioLevelControlPropertyScalarValue, Float(0.5))
        waitForChange(4, kAudioLevelControlPropertyScalarValue)
        XCTAssertEqual(read(driver, 4, kAudioLevelControlPropertyDecibelValue, Float(0)), -48)
        XCTAssertEqual(read(driver, 4, kAudioLevelControlPropertyConvertScalarToDecibels, Float(0.5)), -48)
        XCTAssertEqual(read(driver, 4, kAudioLevelControlPropertyConvertDecibelsToScalar, Float(-48)), 0.5)
        set(driver, 5, kAudioBooleanControlPropertyValue, UInt32(1))
        waitForChange(5, kAudioBooleanControlPropertyValue)
        XCTAssertEqual(read(driver, 5, kAudioBooleanControlPropertyValue, UInt32(0)), 1)

        XCTAssertEqual(methods.StartIO(driver, 2, 1), noErr)
        var sample: Float64 = 0
        var hostTime: UInt64 = 0
        var seed: UInt64 = 0
        XCTAssertEqual(methods.GetZeroTimeStamp(driver, 2, 1, &sample, &hostTime, &seed), noErr)
        XCTAssertGreaterThan(hostTime, 0)
        XCTAssertGreaterThan(seed, 0)
        var cycle = AudioServerPlugInIOCycleInfo()
        cycle.mOutputTime.mHostTime = hostTime
        cycle.mOutputTime.mFlags = .hostTimeValid
        let frames = 480
        var floats = (0..<frames).flatMap { index -> [Float] in
            let value = Float(sin(2 * .pi * 440 * Double(index) / 48_000))
            return [value, -value]
        }
        let expected = floats.map { Int16(clamping: Int(($0 * 32_768).rounded())) }
        let status = floats.withUnsafeMutableBytes {
            methods.DoIOOperation(driver, 2, 3, 1, AudioServerPlugInIOOperation.writeMix.rawValue,
                                  UInt32(frames), &cycle, $0.baseAddress, nil)
        }
        XCTAssertEqual(status, noErr)
        let packet = try dictionary(driver, Int(kRetinaLinkAudioPropertyDrainPCM))
        let data = try XCTUnwrap(packet["pcm"] as? Data)
        XCTAssertEqual(data.count, frames * 4)
        let actual = data.withUnsafeBytes { bytes in
            (0..<data.count / 2).map { Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self)) }
        }
        XCTAssertEqual(actual, expected)
        XCTAssertEqual(packet["running"] as? Bool, true)
        XCTAssertEqual(packet["volume"] as? Double, 0.5)
        XCTAssertEqual(packet["muted"] as? Bool, true)
        XCTAssertEqual(packet["timestampNs"] as? UInt64, AudioConvertHostTimeToNanos(hostTime))
        XCTAssertEqual(try dictionary(driver, Int(kRetinaLinkAudioPropertyDrainPCM))["pcm"] as? Data, Data())
        XCTAssertEqual(methods.StopIO(driver, 2, 1), noErr)
        XCTAssertEqual(config(driver, active: false), noErr)
        waitForChange(1, kAudioPlugInPropertyDeviceList)
        XCTAssertEqual(size(driver, 1, kAudioPlugInPropertyDeviceList), 0)
    }

    func testDrainIsBoundToTheSessionAndOverflowDropsNewestFrames() throws {
        let driver = try start()
        let methods = driver.pointee!.pointee
        defer { _ = config(driver, active: false); _ = methods.Release(driver) }
        XCTAssertEqual(config(driver, active: true), noErr)
        waitForChange(1, kAudioPlugInPropertyDeviceList)
        XCTAssertEqual(config(driver, active: true, name: "Studio Display (RetinaLink)"), noErr)
        waitForChange(2, kAudioObjectPropertyName)
        let renamed = read(driver, 2, kAudioObjectPropertyName, Optional<Unmanaged<CFString>>.none)
        XCTAssertEqual(renamed?.takeRetainedValue() as String?, "Studio Display (RetinaLink)")

        let frames = 16_384 + 5
        var floats = [Float](repeating: 0.25, count: frames * 2)
        for index in (16_384 * 2)..<floats.count { floats[index] = -0.25 }
        XCTAssertEqual(methods.StartIO(driver, 2, 1), noErr)
        var cycle = AudioServerPlugInIOCycleInfo()
        XCTAssertEqual(floats.withUnsafeMutableBytes {
            methods.DoIOOperation(driver, 2, 3, 1, AudioServerPlugInIOOperation.writeMix.rawValue,
                                  UInt32(frames), &cycle, $0.baseAddress, nil)
        }, noErr)

        var drain = Self.address(UInt32(kRetinaLinkAudioPropertyDrainPCM))
        var size: UInt32 = 0
        var denied: Unmanaged<CFDictionary>?
        let status = withUnsafeMutableBytes(of: &denied) {
            methods.GetPropertyData(driver, 1, client + 1, &drain, 0, nil, UInt32($0.count), &size, $0.baseAddress!)
        }
        XCTAssertEqual(status, kAudioDevicePermissionsError)
        XCTAssertNil(denied)

        let packet = try dictionary(driver, Int(kRetinaLinkAudioPropertyDrainPCM))
        let pcm = try XCTUnwrap(packet["pcm"] as? Data)
        XCTAssertEqual(pcm.count, 65_536)
        XCTAssertEqual(pcm.suffix(4), Data([0, 32, 0, 32]))
        XCTAssertEqual(packet["droppedFrames"] as? UInt64, 5)
        XCTAssertEqual(methods.StopIO(driver, 2, 1), noErr)
        XCTAssertEqual(config(driver, active: false), noErr)
        waitForChange(1, kAudioPlugInPropertyDeviceList)
        XCTAssertEqual(config(driver, active: true), noErr)
        waitForChange(1, kAudioPlugInPropertyDeviceList)
        let reset = try dictionary(driver, Int(kRetinaLinkAudioPropertyDrainPCM))
        XCTAssertEqual(reset["droppedFrames"] as? UInt64, 0)
        XCTAssertEqual(reset["pcm"] as? Data, Data())
        XCTAssertEqual(config(driver, active: false), noErr)
        waitForChange(1, kAudioPlugInPropertyDeviceList)
    }

    func testStartStopNotifyImmediatelyAndStoppedIOCanStillBeDrained() throws {
        let driver = try start()
        let methods = driver.pointee!.pointee
        defer { _ = config(driver, active: false); _ = methods.Release(driver) }
        XCTAssertEqual(config(driver, active: true, timeout: 30), noErr)
        waitForChange(1, kAudioPlugInPropertyDeviceList)

        for _ in 0..<2 {
            XCTAssertEqual(methods.StartIO(driver, 2, 1), noErr)
            waitForChange(2, kAudioDevicePropertyDeviceIsRunningSomewhere, within: .milliseconds(400))
            XCTAssertEqual(try dictionary(driver, Int(kRetinaLinkAudioPropertyHeartbeat))["running"] as? Bool, true)
            var cycle = AudioServerPlugInIOCycleInfo()
            var stereo: [Float] = [0.25, -0.25]
            XCTAssertEqual(stereo.withUnsafeMutableBytes {
                methods.DoIOOperation(driver, 2, 3, 1, AudioServerPlugInIOOperation.writeMix.rawValue,
                                      1, &cycle, $0.baseAddress, nil)
            }, noErr)
            XCTAssertEqual(methods.StopIO(driver, 2, 1), noErr)
            waitForChange(2, kAudioDevicePropertyDeviceIsRunningSomewhere, within: .milliseconds(400))
            let tail = try dictionary(driver, Int(kRetinaLinkAudioPropertyDrainPCM))
            XCTAssertEqual(tail["running"] as? Bool, false)
            XCTAssertEqual(tail["pcm"] as? Data, Data([0, 32, 0, 224]))
            XCTAssertEqual(try dictionary(driver, Int(kRetinaLinkAudioPropertyDrainPCM))["pcm"] as? Data, Data())
        }
        XCTAssertEqual(config(driver, active: false), noErr)
        waitForChange(1, kAudioPlugInPropertyDeviceList)
    }

    func testWatchdogWithdrawsUnattendedDevice() throws {
        let driver = try start()
        defer { _ = config(driver, active: false); _ = driver.pointee!.pointee.Release(driver) }
        XCTAssertEqual(config(driver, active: true, timeout: 0.25), noErr)
        waitForChange(1, kAudioPlugInPropertyDeviceList)
        XCTAssertEqual(size(driver, 1, kAudioPlugInPropertyDeviceList), 4)
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(size(driver, 1, kAudioPlugInPropertyDeviceList), 0)
        waitForChange(1, kAudioPlugInPropertyDeviceList)
        XCTAssertEqual(try dictionary(driver, Int(kRetinaLinkAudioPropertyHeartbeat))["active"] as? Bool, false)
    }
}
