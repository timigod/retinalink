#!/usr/bin/env bash
# Installs the RetinaLink speaker on the sender Mac, so "<Receiver> (RetinaLink)" shows up in
# Control Center > Sound, System Settings > Sound and app speaker menus while RetinaLink is connected.
#
# Usage: scripts/install-audio-driver.sh [--uninstall]
#   (no option)   install dist/RetinaLinkAudio.driver into /Library/Audio/Plug-Ins/HAL,
#                 building it with scripts/build-and-sign.sh first if missing
#   --uninstall   remove it; RetinaLink falls back to sending the built-in speakers' sound
# Asks for your password (sudo) and restarts Core Audio, which interrupts sound for a moment.
# Environment:
#   SIGN_IDENTITY     passed through to scripts/build-and-sign.sh when it builds
#   BUNDLE_ID_PREFIX  passed through to scripts/build-and-sign.sh; the speaker's bundle ID is
#                     $BUNDLE_ID_PREFIX.audio (default: dev.retinalink)
set -euo pipefail

usage() { sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; }

UNINSTALL=0
case "${1:-}" in
  "") ;;
  --uninstall) UNINSTALL=1 ;;
  -h|--help) usage; exit 0 ;;
  *) echo "Unknown option: $1" >&2; usage >&2; exit 64 ;;
esac
(( $# <= 1 )) || { echo "Too many arguments." >&2; usage >&2; exit 64; }

if [[ "$(uname -s)" != Darwin ]]; then
  echo "install-audio-driver.sh must run on macOS." >&2
  exit 1
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export BUNDLE_ID_PREFIX="${BUNDLE_ID_PREFIX:-dev.retinalink}"
DRIVER="$ROOT/dist/RetinaLinkAudio.driver"
HAL_DIR="/Library/Audio/Plug-Ins/HAL"
TARGET="$HAL_DIR/RetinaLinkAudio.driver"

restart_core_audio() {
  echo "==> Restarting Core Audio"
  # Some macOS releases refuse kickstart for coreaudiod; launchd relaunches it after a plain exit too.
  sudo launchctl kickstart -kp system/com.apple.audio.coreaudiod >/dev/null 2>&1 || sudo killall coreaudiod
  sleep 1
  for _ in $(seq 1 10); do
    pgrep -x coreaudiod >/dev/null && return 0
    sleep 1
  done
  echo "coreaudiod did not come back; restart this Mac to restore sound." >&2
  exit 1
}

if (( UNINSTALL )); then
  if [[ ! -e "$TARGET" ]]; then
    echo "RetinaLink speaker is not installed."
    exit 0
  fi
  echo "==> Removing $TARGET"
  sudo rm -rf "$TARGET"
  restart_core_audio
  echo "==> Done. RetinaLink sends the built-in speakers' sound instead (needs System Audio Recording)."
  exit 0
fi

if [[ ! -d "$DRIVER" ]]; then
  echo "==> No RetinaLinkAudio.driver in dist/; building it"
  "$ROOT/scripts/build-and-sign.sh"
fi
if [[ ! -d "$DRIVER" ]]; then
  echo "scripts/build-and-sign.sh did not produce $DRIVER (is Sources/RetinaLinkAudioDriver present?)." >&2
  exit 1
fi

echo "==> Checking the driver's signature"
codesign --verify --deep --strict "$DRIVER"
PLUGIN_ID="$(plutil -extract CFBundleIdentifier raw -o - "$DRIVER/Contents/Info.plist")"

echo "==> Installing $TARGET (asks for your password)"
sudo -v
sudo mkdir -p "$HAL_DIR"
sudo rm -rf "$TARGET"
sudo ditto "$DRIVER" "$TARGET"
sudo chown -R root:wheel "$TARGET"
sudo chmod -R u=rwX,go=rX "$TARGET"
sudo chmod 0755 "$TARGET" "$TARGET/Contents/MacOS/RetinaLinkAudio"
codesign --verify --deep --strict "$TARGET"

restart_core_audio

if ! command -v swift >/dev/null; then
  echo "==> Installed. Swift is not available to confirm Core Audio loaded it; connect RetinaLink and check Sound."
  exit 0
fi

# The speaker itself stays hidden until RetinaLink connects, so ask Core Audio for the plug-in instead.
CHECK="$(mktemp -d)"
trap 'rm -rf "$CHECK"' EXIT
cat > "$CHECK/check.swift" <<'SWIFT'
import CoreAudio
import Foundation

var qualifier = CommandLine.arguments[1] as CFString
var address = AudioObjectPropertyAddress(
    mSelector: kAudioHardwarePropertyTranslateBundleIDToPlugIn,
    mScope: kAudioObjectPropertyScopeGlobal,
    mElement: kAudioObjectPropertyElementMain
)
var plugIn = AudioObjectID(kAudioObjectUnknown)
var size = UInt32(MemoryLayout<AudioObjectID>.size)
let status = withUnsafePointer(to: &qualifier) { qualifierPointer in
    AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address,
        UInt32(MemoryLayout<CFString>.size), qualifierPointer, &size, &plugIn
    )
}
guard status == noErr, plugIn != AudioObjectID(kAudioObjectUnknown) else { exit(1) }
address.mSelector = kAudioPlugInPropertyBundleID
var reportedID: Unmanaged<CFString>?
size = UInt32(MemoryLayout.size(ofValue: reportedID))
let identityStatus = withUnsafeMutableBytes(of: &reportedID) {
    AudioObjectGetPropertyData(plugIn, &address, 0, nil, &size, $0.baseAddress!)
}
guard identityStatus == noErr, let reportedID else { exit(1) }
exit(reportedID.takeRetainedValue() as String == CommandLine.arguments[1] ? 0 : 1)
SWIFT

echo "==> Checking that Core Audio loaded $PLUGIN_ID"
for _ in $(seq 1 10); do
  if swift "$CHECK/check.swift" "$PLUGIN_ID" 2>/dev/null; then
    echo "==> Done. Connect RetinaLink, then choose \"<Receiver> (RetinaLink)\" in Control Center > Sound"
    echo "    or turn on Sound in RetinaLink's menu."
    exit 0
  fi
  sleep 1
done
echo "Core Audio did not load $PLUGIN_ID. Recent Core Audio messages:" >&2
log show --last 2m --style compact --predicate 'process == "coreaudiod" AND eventMessage CONTAINS[c] "RetinaLink"' >&2 || true
exit 1
