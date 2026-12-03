# RetinaLink Architecture Specification

Native macOS display bridge that turns any Mac into a pixel-perfect extended display for another Mac. The sender creates a HiDPI virtual display, captures its native backing raster and streams at the receiver panel's exact native pixel size, and streams it over the best available link (direct Thunderbolt/USB-C cable, wired LAN or Wi-Fi). Motion travels as hardware HEVC; settled content and typing are corrected to bit-exact lossless pixels. This bypasses AirPlay's `3840×2160` 4:2:0 ceiling and its compression blur on text.

## 1. Supported Hardware

- **Sender**: any Mac on macOS 15+ (Apple Silicon or Intel) that can create a `CGVirtualDisplay` and encode HEVC in hardware.
- **Receiver**: any Mac on macOS 15+ with any panel: Retina 4K / 4.5K / 5K / 6K, a HiDPI external monitor, or a standard 1× monitor. Multi-display receivers choose which screen shows the stream.
- **Codec**: sender and receiver negotiate the best of four hardware HEVC profiles both support (see §3.6). Apple Silicon typically lands on HEVC Main 4:4:4 10-bit; older Intel Macs fall back to a 4:2:0 profile, and the lossless settle restores exact pixels either way.
- **Signing**: `scripts/build-and-sign.sh` signs ad hoc by default. Set `SIGN_IDENTITY` to a Developer ID identity so the sender's Screen Recording and System Audio Recording grants survive rebuilds.
- **Bundle IDs** (from `BUNDLE_ID_PREFIX`, default `dev.retinalink`):
  - Sender: `$BUNDLE_ID_PREFIX` (`RetinaLink.app`)
  - Receiver: `$BUNDLE_ID_PREFIX.receiver` (`RetinaLink Receiver.app`), also the receiver LaunchAgent label
  - Speaker: `$BUNDLE_ID_PREFIX.audio` (`RetinaLinkAudio.driver`, optional, installed in `/Library/Audio/Plug-Ins/HAL` on the sender); its output device UID is `dev.retinalink.audio.output`

## 2. Package Layout (Swift Package, macOS 15.0+, Swift 6)

```text
Package.swift
Sources/
  CVirtualDisplay/           # Obj-C shim for CGVirtualDisplayDescriptor/Mode/Settings/Display
  RetinaLinkCore/            # Pure Swift deterministic logic, wire protocol, preset math, link ranker, bitrate controller
  RetinaLinkAudioDriver/     # C11 Core Audio HAL plug-in (AudioServerPlugIn): the sender's "<Receiver> (RetinaLink)" speaker
  RetinaLinkEngine/          # Virtual display, ScreenCaptureKit, VideoToolbox HEVC, lossless settle, Network/Bonjour, cursor, renderer, scanout, coordinators
  RetinaLinkBench/           # CLI harness for live sender/receiver steady-state verification
  RetinaLinkApp/             # Sender menu bar app (LSUIElement, SwiftUI/AppKit)
  RetinaLinkReceiverApp/     # Receiver menu bar app (LSUIElement, SwiftUI/AppKit)
Tests/
  RetinaLinkCoreTests/       # Unit tests for deterministic core modules
scripts/
  build-and-sign.sh          # Release .app and .driver packaging (arm64 / x86_64 / universal), ad hoc or Developer ID signing, verification
  install-receiver.sh        # Install RetinaLink Receiver.app + LaunchAgent locally (--local) or over SSH
  install-audio-driver.sh    # Install (or --uninstall) RetinaLinkAudio.driver in /Library/Audio/Plug-Ins/HAL, restart coreaudiod, confirm it loaded
```

## 3. Core Data & Pipeline Architecture

### 3.1 Display Pipeline (Sender -> Receiver)

```text
CGVirtualDisplay (hiDPI=1, dynamic logical size, stable vendor/product/serial)
  -> ScreenCaptureKit SCStream (virtual backing pixels, .best, 60fps, Display P3, 32BGRA)
  -> Metal-backed LanczosScaler (scaled presets only, output at the receiver's native raster)
  -> Backpressure gate (drop before encode at the RTT-aware limit of 4–6 unacknowledged frames)
  -> VideoToolbox VTCompressionSession (negotiated HW HEVC profile, RealTime=true, LowLatencyRateControl=true, AllowFrameReordering=false)
  -> Lossless settle: 32 hashed tiles with adaptive LZ4/LZFSE during rest, LZ4 dirty rectangles while typing
  -> Network.framework TCP (noDelay=true) over highest-ranked route (Direct Cable > Wired LAN > Wi-Fi)
  -> VideoToolbox VTDecompressionSession (IOSurface + Metal compatible) or a completed lossless staging snapshot
  -> DisplayScanout switches the chosen ReceiverDisplay to its native raster at 1x or 2x
  -> Fullscreen borderless receiver window (direct Display P3 IOSurface on CALayer, AV sample-buffer / Metal alternatives)
  + Parallel 120Hz UDP cursor channel (NSEvent.mouseLocation + NSCursor.currentSystem hash cache -> CALayer cursor overlay)
  + Parallel uncompressed 48 kHz 16-bit stereo PCM audio path (when ReceiverHello.supportsAudio), from one of two sources:
    .outputDevice (RetinaLinkAudio.driver installed; §3.8):
      apps play to "<Receiver> (RetinaLink)" -> HAL plug-in WriteMix -> Int16 lock-free SPSC ring
      -> HALAudioCapturePipeline (RetinaLinkEngine) drains 'RLdr' every 5 ms -> 480-frame 0x0B audioPacket + 0x0C audioControl (same channel below)
    .automaticTap (no driver; requires SenderCoordinator.sendAudio):
      Route gate: built-in speakers are the default output (jack/data-source check rules out wired headphones)
        AND no process has kAudioProcessPropertyIsRunningInput (mic in use) -> otherwise yield, sound stays local
      -> Core Audio tap scoped to the built-in speaker device/stream (CATapDescription, CATapMutedWhenTapped on that stream only)
      -> sender IOProc writes into a lock-free SPSC ring buffer (no locks or allocation on the HAL thread)
      -> band-limited AVAudioConverter to 48 kHz Int16 stereo
      + hardware volume/mute observer on the built-in speaker device (volume sent only when readable)
    Both sources:
      -> 0x0B audioPacket (Int16 LE interleaved) + 0x0C audioControl (active / muted / hasVolume / volume)
      -> dedicated TCP channel to ReceiverHello.audioPort (Network.framework, serviceClass = .interactiveVoice, noDelay=true)
      -> receiver jitter buffer (lock-free SPSC ring) -> AVAudioEngine AVAudioSourceNode render callback on the default output
      + receiver output mute/volume saved on start, mirrored from audioControl, restored on disconnect
```

The media queue handles framing, frame delivery, and ACKs. VideoToolbox encode and
decode each have their own queue. AppKit receives the latest decoded frame for
presentation and publishes sender statistics on a timer. On a 1:1 preset the
capture surface passes through directly. At other sizes, Lanczos scales from
the actual captured buffer into a pooled Display P3 BGRA IOSurface. Dirty
rectangles are mapped in output pixels, expanded for the filter, and clamped.
An ambiguous capture geometry falls back to a motion frame.

The pipeline opens four slots for Thunderbolt below 10 ms RTT, five slots
through 25 ms, and six above 25 ms. RTT samples are smoothed per session.

Audio never shares a socket with video: it travels on its own TCP connection
marked `interactiveVoice`, so a multi-megabyte lossless settle chunk cannot
queue in front of a PCM packet. The receiver plays from a small jitter
buffer.

In `.automaticTap` mode (no driver installed), audio is scoped and yields
instead of fighting the user's audio routing:

- **Built-in speakers only.** The tap covers only the built-in speaker
  device's output stream, never every process on every output. AirPods,
  Bluetooth, USB, HDMI and AirPlay outputs are never tapped or muted, and a
  jack/data-source check treats wired headphones on the built-in device as
  headphones. While another output is selected, audio pauses as
  `pausedForOutputDevice(deviceName:)` and sound stays on that output.
- **Microphone bypass.** If any process reports
  `kAudioProcessPropertyIsRunningInput` (a call, a voice note, dictation),
  the tap is released at once so macOS echo cancellation sees the real
  speaker output, and the status is `pausedForMicrophone(appName:)`. Remote
  audio resumes only after the microphone has been idle for 1.5 s, so a
  call's brief input gaps do not flap the route.
- **Silent denial detection.** macOS can deny System Audio Recording without
  an error and deliver silence. If the tap delivers 2 s of all-zero samples
  while the built-in speakers are playing, the status becomes
  `permissionRequired`. The sender retries when it becomes active again,
  for example on return from System Settings.

Audio is non-fatal: if System Audio Recording is denied or the tap fails,
video keeps streaming, `SenderCoordinator.audioStatus` says why and
`SenderCoordinator.audioError` carries the message. Toggling `sendAudio`
applies live while connected, or on the next connection. `.outputDevice` mode
needs no System Audio Recording grant and ignores `sendAudio`: the user's
choice of output is the switch.

### 3.2 Dynamic HiDPI Sizing (`HiDPIPreset`)

The receiver reports its exact physical panel pixel dimensions `(panelPixelWidth, panelPixelHeight)` and whether the panel is HiDPI in `ReceiverHello`.
`HiDPIPreset.ladder(forPanelWidth:height:isHiDPI:)` generates an ordered list of even-dimension presets matched to that aspect ratio. Each preset carries a `scaleFactor`: `2` for HiDPI panels and `1` for standard 1× monitors, where the native preset maps one logical point to one panel pixel.

For a `4480 × 2520` (4.5K 16:9) HiDPI panel:
1. `1600 × 900` — "Larger" (`3200×1800` backing)
2. `1920 × 1080` — "Large" (`3840×2160` backing)
3. `2048 × 1152` — "Medium" (`4096×2304` backing)
4. `2240 × 1260` — "Default" (`4480×2520` backing, `isNativeDefault = true`)
5. `2560 × 1440` — "Compact" (`5120×2880` backing, GPU-downscaled by Lanczos to `4480×2520`)
6. `2880 × 1620` — "More Space" (`5760×3240` backing, GPU-downscaled by Lanczos to `4480×2520`)

The sender remembers the chosen preset per receiver and restores it on the next connection.

Changing preset updates `CGVirtualDisplay.applySettings(...)` and `SCStream.updateConfiguration` in place. The stream captures the new native backing raster. The encoder and receiver continue at `panelPixelWidth × panelPixelHeight`.

### 3.3 Wire Protocol (`WireProtocol.swift`)

TCP frame envelope (16-byte big-endian header):
- `0..3`: `magic = 0x524C4E4B` (`"RLNK"`)
- `4`: `messageType: UInt8`
- `5`: `flags: UInt8`
- `6..7`: `reserved: UInt16`
- `8..11`: `payloadLength: UInt32` (max 32 MiB)
- `12..15`: `sequence: UInt32`

Message types:
- `0x01 receiverHello` (UTF-8 JSON `ReceiverHello`)
- `0x02 senderConfig` (UTF-8 JSON `SenderConfig`)
- `0x03 videoFrame` (Binary: `frameID: UInt64`, `captureTimeNs: UInt64`, `frameFlags: UInt32` [bit 0 = keyframe, bit 1 = hasHvcC], `width: UInt16`, `height: UInt16`, `hvcCLength: UInt32`, `hvcC bytes`, `HVCC length-prefixed NALU payload`)
- `0x04 frameAck` (Binary 24B: `frameID: UInt64`, `captureTimeNs: UInt64`, `decodeUs: UInt32`, `receivedBytes: UInt32`)
- `0x05 cursorImage` (Binary: `cursorHash: UInt64`, `width: UInt16`, `height: UInt16`, `hotSpotX: Float32`, `hotSpotY: Float32`, `scale: Float32`, `pngBytes`)
- `0x06 cursorPosition` (Binary 24B, UDP preferred / TCP fallback: `magic: UInt32 (0x524C4350 "RLCP")`, `seq: UInt32`, `cursorHash: UInt64`, `normX: Float32`, `normY: Float32`. The sign bit of `normX` is set for hidden and clear for visible, leaving the magnitude as the nonnegative X coordinate)
- `0x07 heartbeat` (Binary 16B: `timestampNs: UInt64`, `isReply: UInt8`, `pad: 7B`)
- `0x08 requestKeyframe` (empty)
- `0x09 disconnect` (UTF-8 JSON `DisconnectReason`)
- `0x0A losslessFrame` (big-endian `frameID: UInt64`, `captureTimeNs: UInt64`, `baseFrameID: UInt64`, `width: UInt16`, `height: UInt16`, `flags: UInt8`, `patchCount: UInt8`). Flag bit 0 presents the completed staging image and bit 1 starts a new staging image with base ID zero. Other chunks name the preceding staging frame ID. Each of 1–64 patches contains `x: UInt16`, `y: UInt16`, `width: UInt16`, `height: UInt16`, `algorithm: UInt8` (0 LZ4, 1 LZFSE), `length: UInt32`, and the compressed packed BGRA bytes. Patches are nonempty, disjoint, and lie inside the negotiated dimensions.
  - The receiver advertises `losslessVersion: 2` in `ReceiverHello`. Peers without that version continue over HEVC.
  - **Progressive settle.** After 100 ms without a new capture, hash an 8×4 grid. Compress each changed tile with LZ4, also testing LZFSE if LZ4 exceeds 120,000 bytes and keeping the smaller result. Chunks are at most 3,500,000 bytes each including the wire header, with at most 28,000,000 bytes per settle. There is one outstanding chunk. The receiver ACKs each chunk and presents only the final snapshot, after all 32 tiles have arrived for a fresh settle.
  - **Cached resync.** HEVC motion leaves the last acknowledged staging snapshot intact. Settle sends only tiles whose hashes differ. An unchanged image can be presented again using one pixel from its staging base. A new capture cancels unsent chunks. The sender starts fresh after an aborted partial transfer, route change, or lossless rejection.
  - **Typing.** While exact content is presented, LZ4 patches can carry dirty rectangles covering up to 15% of the frame and 1.8 million pixels. The compressed patch budget is 512,000 bytes. Touched tiles with partially updated data are conservatively refreshed on the next cached settle.
- `0x0B audioPacket` (Binary 24B header: `sequence: UInt64`, `timestampNs: UInt64`, `sampleRate: UInt32`, `channels: UInt8`, `format: UInt8` [0 = Int16 LE interleaved], `reserved: UInt16`, then `pcmBytes`). Sent only on the audio channel.
- `0x0C audioControl` (Binary 8B: `flags: UInt8` [bit 0 = active, bit 1 = muted, bit 2 = hasVolume], `reserved: UInt8`, `reserved2: UInt16`, `volume: Float32`). Mirrors the sender's hardware volume and mute keys to the receiver's output. `volume` is applied only when `hasVolume` is set; when the sender cannot read its source volume it clears the bit and the receiver leaves its own volume untouched, rather than defaulting to 100%.
  - The receiver advertises `supportsAudio: Bool` and `audioPort: UInt16` in `ReceiverHello`. Peers without `supportsAudio` stream video only.

### 3.4 Multi-Interface Discovery & Wired/Wireless Auto-Switch (`EndpointRanker.swift`, `LinkDiscovery.swift`)

- Receiver listens on all interfaces (`NWListener`, TCP port `58420` with ephemeral fallback) and advertises `_retinalink._tcp` via Bonjour.
- Receiver embeds all active non-loopback local IPv4 addresses + link tags into the Bonjour TXT record (`addrs=tb:...,eth:...,wifi:...;port=...;w=4480;h=2520;name=...`) AND refreshes the TXT record whenever `NWPathMonitor` detects interface changes (e.g., Thunderbolt cable plugged/unplugged).
- Sender browses `_retinalink._tcp` (`includePeerToPeer = true`) and monitors local paths with `NWPathMonitor`.
- Sender probes all advertised candidates in parallel (TCP connect + single `heartbeat` RTT) and selects strictly by:
  1. `LinkKind.thunderbolt`, shown as "Direct Cable" (priority 3, target 180 Mbps, range 40–250 Mbps; target 65 Mbps, range 25–85 Mbps when the direct cable's link speed is ≤ 200 Mbps, i.e. USB 2.0). Covers Thunderbolt Bridge and direct USB-C networking.
  2. `LinkKind.wiredEthernet`, shown as "Wired LAN" (priority 2, target 100 Mbps, range 40–150 Mbps)
  3. `LinkKind.wifi`, shown as "Wi-Fi" (priority 1, target 65 Mbps, range 25–100 Mbps)
  4. Lowest measured RTT within the same tier.
- **Link-speed detection**: the sender reads the negotiated speed of the active interface and publishes it as `StreamStats.linkSpeedMbps`. A direct cable at USB 2.0 speed (≤ 200 Mbps, typical of charging cables) is flagged in the sender's link tooltip with a hint to use a USB 3 or Thunderbolt cable.
- **Hot-swap upgrade/failover**: If a higher-priority link (e.g. Thunderbolt) becomes reachable while connected, sender opens the new session in the background, sends `senderConfig` + keyframe, and swaps transports cleanly without tearing down `CGVirtualDisplay`. If the active link drops (e.g. cable unplugged), sender retains `CGVirtualDisplay` for a 5-second reconnect grace window and reconnects automatically over Ethernet/Wi-Fi.

### 3.5 Codec Negotiation

`ReceiverHello` lists the HEVC profiles the receiver can decode in hardware; the sender intersects that with what it can encode and picks the best of four, in order: 4:4:4 10-bit, 4:4:4 8-bit, 4:2:0 10-bit, 4:2:0 8-bit. The chosen profile travels in `SenderConfig.profile`, both ends validate the `hvcC` against it, and `StreamStats.codecLabel` names it in the sender's footer. Whatever the motion profile, the lossless settle (`0x0A`) makes static content bit-exact, and the footer reads `Lossless` once `StreamStats.isLosslessSettled` is true.

### 3.6 Receiver Displays & Native Scanout (`ReceiverDisplay`, `DisplayScanout`)

- `ReceiverCoordinator.availableDisplays` lists every connected screen as a `ReceiverDisplay` (ID, name, native pixel size, HiDPI or 1×, main or not). The receiver advertises the selected display's panel, and the receiver popover shows a display picker only when there is more than one.
- While streaming, `DisplayScanout` switches the selected display to a mode whose pixel raster equals its native panel (2× for HiDPI panels, 1× for standard monitors), so every streamed pixel lands on exactly one physical pixel. The previous mode is restored on disconnect, socket loss, triple-`Esc` and quit.
- **Wake and screen saver.** When the overlay opens, the receiver declares user activity (held until dismiss) to wake the display, and `ScreensaverController.interruptIfRunning()` stops a running screen saver through `SACScreenSaverIsRunning` / `SACScreenSaverStopNow`, resolved at runtime from the private `login` framework and skipped if a future macOS drops them. `loginwindow` still enforces Screen Lock: an unlocked screen saver simply ends, while a password-protected one shows the macOS lock screen and is never bypassed. While the overlay is up, `ScreensaverController` observes both `com.apple.screensaver.didstop` and `com.apple.screenIsUnlocked` and brings it back to the front; it only reacts after macOS has ended the screen saver or the user has unlocked, and never bypasses Screen Lock.

### 3.7 Coordinator Contracts for UI Apps (`RetinaLinkEngine`)

Both UI apps bind exclusively to these `@MainActor` `ObservableObject` coordinators:

```swift
public enum LinkKind: String, Codable, Sendable, Equatable, Comparable {
    case wifi
    case wiredEthernet
    case thunderbolt
    public var displayName: String { ... } // "Wi-Fi", "Wired LAN", "Direct Cable"
}

public struct DiscoveredPeer: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let panelPixelWidth: Int
    public let panelPixelHeight: Int
    public let panelIsHiDPI: Bool
    public let candidates: [EndpointCandidate]
    public let bestKnownLink: LinkKind
}

public enum SenderConnectionState: Equatable, Sendable {
    case searching
    case ready(peerName: String)
    case connecting(peerName: String)
    case connected(peerName: String, linkKind: LinkKind)
    case reconnecting(peerName: String)
    case permissionRequired
    case error(String)
}

public struct StreamStats: Equatable, Sendable {
    public var pixelWidth: Int = 0
    public var pixelHeight: Int = 0
    public var logicalWidth: Int = 0
    public var logicalHeight: Int = 0
    public var fps: Double = 0
    public var rttMs: Double = 0
    public var encodeMs: Double = 0
    public var decodeMs: Double = 0
    public var bitrateMbps: Double = 0
    public var linkKind: LinkKind = .wifi
    public var codecLabel: String = "HEVC 4:4:4"
    public var isLosslessSettled: Bool = false
    public var linkSpeedMbps: Int?
    public var isAudioStreaming: Bool = false  // footer shows "Audio · " while true
}

public enum AudioRoutingMode: Equatable, Sendable {
    case outputDevice   // RetinaLinkAudio.driver installed: "<Peer> (RetinaLink)" appears in macOS Sound output
    case automaticTap   // driver not installed: scoped tap on the built-in speakers (needs System Audio Recording)
}

public enum AudioRoutingStatus: Equatable, Sendable {
    case off                                        // Sound switch off, or not streaming
    case readyToSelect(deviceName: String)          // .outputDevice: "<Peer> (RetinaLink)" is in Sound output but not selected
    case connecting
    case streaming                                  // playing on the receiver (.outputDevice: the speaker is selected)
    case pausedForMicrophone(appName: String?)      // an app is using the mic; sound stays on this Mac
    case pausedForOutputDevice(deviceName: String)  // AirPods/headphones/another output selected; sound stays there
    case permissionRequired                         // System Audio Recording denied (including silent denial)
    case unavailable(String)                        // e.g. receiver has no audio, audio connection closed
}

public struct HiDPIPreset: Codable, Hashable, Identifiable, Sendable {
    public let logicalWidth: Int
    public let logicalHeight: Int
    public let label: String
    public let isNativeDefault: Bool
    public let scaleFactor: Int        // 2 on HiDPI panels, 1 on standard monitors
    public var pixelWidth: Int { get }  // logicalWidth * scaleFactor
    public var pixelHeight: Int { get }
    public static func ladder(forPanelWidth: Int, height: Int, isHiDPI: Bool = true) -> [HiDPIPreset]
}

@MainActor
public final class SenderCoordinator: ObservableObject {
    @Published public private(set) var state: SenderConnectionState
    @Published public private(set) var peers: [DiscoveredPeer]
    @Published public private(set) var selectedPeerID: String?
    @Published public private(set) var presets: [HiDPIPreset]
    @Published public private(set) var selectedPresetIndex: Int
    @Published public private(set) var stats: StreamStats
    @Published public var autoConnect: Bool
    @Published public var launchAtLogin: Bool
    @Published public private(set) var hasScreenRecordingPermission: Bool
    @Published public var sendAudio: Bool                       // default true, persisted in UserDefaults, applies live
    @Published public private(set) var audioError: String?     // non-fatal; video keeps streaming
    @Published public private(set) var audioStatus: AudioRoutingStatus  // where sound is playing right now; drives the Sound row
    @Published public private(set) var audioRoutingMode: AudioRoutingMode  // follows kAudioHardwarePropertyPlugInList live
    @Published public private(set) var audioDeviceName: String?           // e.g. "iMac (RetinaLink)" while the speaker exists
    @Published public private(set) var isRetinaLinkAudioSelected: Bool    // the speaker is the default output or in use by an app

    public init()
    public func start()
    public func connect(to peerID: String? = nil)
    public func disconnect()
    public func selectPreset(at index: Int)
    public func refreshPermissionStatus()
    public func requestScreenRecordingPermission()
    public func openScreenRecordingSettings()
    public func openAudioCaptureSettings()
    public func setRetinaLinkAudioSelected(_ selected: Bool)  // .outputDevice: make the speaker (or the previous output) the default
    public func shutdown()
}

public struct ReceiverDisplay: Identifiable, Hashable, Sendable {
    public let id: CGDirectDisplayID
    public let name: String
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let isHiDPI: Bool
    public let isMain: Bool
}

public enum ReceiverConnectionState: Equatable, Sendable {
    case starting
    case listening(hostName: String, linkSummary: String)
    case streaming(senderName: String, linkKind: LinkKind, resolutionLabel: String)
    case error(String)
}

@MainActor
public final class ReceiverCoordinator: ObservableObject {
    @Published public private(set) var state: ReceiverConnectionState
    @Published public var launchAtLogin: Bool
    @Published public private(set) var activeAddresses: [EndpointCandidate]
    @Published public private(set) var availableDisplays: [ReceiverDisplay]
    @Published public private(set) var selectedDisplayID: CGDirectDisplayID

    public init()
    public func start()
    public func selectDisplay(_ displayID: CGDirectDisplayID)
    public func dismissOverlay()
    public func shutdown()
}
```

### 3.8 RetinaLink Speaker (`RetinaLinkAudioDriver`, `RetinaLinkAudio.driver`)

An optional, output-only Core Audio HAL plug-in (`AudioServerPlugInDriverInterface`, plain C11, original code against Apple's public `CoreAudio/AudioServerPlugIn.h`). `scripts/build-and-sign.sh` compiles `Sources/RetinaLinkAudioDriver/RetinaLinkAudioDriver.c` per architecture with `-Wall -Wextra -Werror -bundle`, joins slices with `lipo`, and packages `dist/RetinaLinkAudio.driver` (`CFBundlePackageType = BNDL`, factory `RetinaLinkAudioPlugInFactory` with UUID `7E9A4B2C-3F61-4D8E-9A1B-5C8D2E4F6A01` registered for `kAudioServerPlugInTypeUUID` `443ABAB8-E7B3-491A-B985-BEB9187030DB`). `scripts/install-audio-driver.sh` copies it to `/Library/Audio/Plug-Ins/HAL` as `root:wheel`, restarts `coreaudiod` with `launchctl kickstart -kp system/com.apple.audio.coreaudiod`, and confirms the plug-in loaded through `kAudioHardwarePropertyTranslateBundleIDToPlugIn` (the device itself is hidden until RetinaLink connects). `--uninstall` removes it and restarts `coreaudiod`.

- **Dynamic device list.** The plug-in object (`kAudioObjectPlugInObject`) publishes its one device in `kAudioPlugInPropertyDeviceList` only while the sender has activated it, and calls `Host->PropertiesChanged` (never while holding its state lock) when the list or name changes. The device is output-only: 48 kHz stereo Float32, one output stream, zero input streams, transport `kAudioDeviceTransportTypeVirtual`, with native master volume and mute controls so the keyboard volume keys and HUD work normally.
- **Custom properties** on the plug-in object, all `CFPropertyList`:
  - `'RLcf'` (config, read/write): `active` (show or hide the device), `name` (e.g. `"iMac (RetinaLink)"`), optional `volume`, `muted`, `watchdogSeconds`.
  - `'RLdr'` (drain, read): `pcm` (Int16 LE interleaved stereo bytes), `timestampNs` of the first drained frame, `running` (an IO client is active), `droppedFrames`, `volume`, `muted`.
  - `'RLhb'` (heartbeat, read): `active`, `running`, `volume`, `muted`.
- **Process-bound lease.** Activating the device through `'RLcf'` binds it to the calling process (`owner == client`, the PID the HAL passes in). An idle driver accepts the first local caller; while a lease is active, `'RLcf'` writes and `'RLdr'` drains from any other PID fail with `kAudioDevicePermissionsError`, so another app cannot drain the selected audio. This assumes a single-user local Mac: it keeps other processes from stealing the stream, not a hostile local user from racing an idle driver.
- **Real-time path.** `DoIOOperation(WriteMix)` quantizes the mix to clamped Int16 at unity gain (volume is applied on the receiver) and pushes it into a preallocated lock-free C11 `<stdatomic.h>` SPSC ring of 16,384 frames. No locks, allocation or system calls on the IO thread; overflow drops the newest frames and counts them.
- **3 s crash watchdog.** Every `'RLcf'`, `'RLdr'` or `'RLhb'` access refreshes a client heartbeat. If the sender stops touching the plug-in for `watchdogSeconds` (default 3 s) while active, the plug-in hides the device itself, so a crash or force quit never leaves a dead speaker in Sound.
- **Sender side.** `HALAudioDriverClient` finds the plug-in (`TranslateBundleIDToPlugIn` for `<sender bundle ID>.audio` and `dev.retinalink.audio`, falling back to scanning `kAudioHardwarePropertyPlugInList` for `'RLcf'`). On connect `HALAudioCapturePipeline` (in `RetinaLinkEngine`, not `SenderAudioStream`) activates the device as `"<Peer> (RetinaLink)"` without changing the default output, then drains `'RLdr'` from the plug-in every 5 ms while an app plays to it and polls `'RLhb'` every 500 ms otherwise. A network handoff to the same receiver (Wi-Fi ↔ Direct Cable) keeps the lease and the speaker selection alive instead of deactivating the device. `audioStatus` is `.streaming` while the speaker is selected (default output or in use by an app) and `.readyToSelect(deviceName:)` otherwise. `setRetinaLinkAudioSelected(true)` saves the current output and makes the speaker the default; `false`, disconnect, sleep and quit put the saved output (or the built-in speakers) back before the device is deactivated.
- **Echo-safe microphone switch.** If the speaker is the default output and any app starts using the microphone (idle `com.apple.CoreSpeech` excepted), the sender switches the default output to the built-in speakers so macOS echo cancellation hears the real output, and reports `.pausedForMicrophone(appName:)`. 1.5 s after the microphone goes idle it switches back, unless the user picked another output (such as AirPods) during the call.
- **Zero TCC.** Apps hand the speaker their sound directly, so this mode needs no System Audio Recording or microphone permission.

## 4. Reliability & Safety Guarantees

1. **Zero ghost virtual displays**: `VirtualDisplayController` destroys `CGVirtualDisplay` immediately on user Disconnect, `applicationWillTerminate`, `SIGTERM`/`SIGINT`, and `NSWorkspace.willSleepNotification`.
2. **Receiver safety**:
   - Auto-presents borderless fullscreen window only after receiving a valid `SenderConfig` on the TCP connection and decoding its first keyframe. The protocol uses plain TCP and UDP on trusted local networks.
   - Auto-dismisses immediately on `disconnect`, socket EOF, or 3-second heartbeat timeout.
   - Triple-press `Esc` on the receiver's keyboard ALWAYS dismisses the overlay locally and restores the display mode.
   - Prevents receiver display sleep only while actively streaming; releases IOPMAssertion immediately on disconnect.
   - Wakes the receiver display and ends an unlocked screen saver on connect; a password-protected Screen Lock is always left to macOS.
   - Restores the receiver output's saved mute state and volume on disconnect and triple-`Esc`.
3. **No stuck local mute, no hijacked calls or headphones on the sender**:
   - `.outputDevice` mode never mutes anything: the user chooses the speaker like any other output, the 3 s watchdog removes it if the sender dies, and the sender restores the previous output before removing it on disconnect.
   - The sender's built-in speakers are muted only by the Core Audio tap scoped to that device's stream (`CATapDescription` + `CATapMutedWhenTapped`), never by changing the device's mute or volume. The HAL owns the tap's lifetime, so a disconnect, a disabled Sound switch, a crash or a force quit releases it and the speakers play again at once.
   - Other outputs (AirPods, Bluetooth, USB, HDMI, AirPlay, wired headphones detected by jack/data-source) are never tapped; selecting one yields audio to it (`pausedForOutputDevice`).
   - Conservative microphone bypass: any process with `kAudioProcessPropertyIsRunningInput` releases the tap immediately (`pausedForMicrophone`), so calls keep native macOS echo cancellation; streaming resumes only after no app has used the microphone for 1.5 s.
   - Real-time safety: the sender IOProc and the receiver render callback only touch lock-free single-producer/single-consumer ring buffers; rate conversion uses a band-limited `AVAudioConverter` off the real-time thread.
   - Unknown source volume (`hasVolume` clear) leaves the receiver's volume untouched instead of playing at 100%.
   - Silent System Audio Recording denial (2 s of all-zero samples while the speakers are playing) surfaces as `permissionRequired`, and the sender retries on return from System Settings.
4. **Zero TCC prompts for Receiver; minimal TCC for Sender**:
   - Receiver requires **zero** TCC permissions (no Screen Recording, no Accessibility, no microphone or audio capture).
   - Sender requires Screen Recording (once, tied to its signed bundle ID). With `RetinaLinkAudio.driver` installed, sound needs no further permission; without it, sound needs a one-time System Audio Recording prompt (`NSAudioCaptureUsageDescription`). Sign with a stable `SIGN_IDENTITY` so both grants survive rebuilds. Declining audio leaves video unaffected. The microphone bypass only reads whether a process is using audio input; RetinaLink never opens the microphone. Cursor tracking uses `NSEvent.mouseLocation` + `NSCursor.currentSystem` without Accessibility permission.
5. **Near-zero video traffic when idle**: When no screen pixels change, ScreenCaptureKit stops emitting frames -> encoder and video network traffic drop to 0 fps / ~0% CPU. Audio is separate: while it is actively streaming, uncompressed PCM uses about 1.54 Mbps (48,000 × 16 bit × 2 channels) on the dedicated voice-priority channel. Paused or switched-off audio sends nothing.
6. **Trusted local networks only**: video, cursor and audio travel as unencrypted TCP and UDP. Use a direct cable or a trusted LAN.
