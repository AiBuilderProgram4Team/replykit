#!/bin/bash
set -euo pipefail

ios=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
build=$(mktemp -d -t communication-release-preflight)
trap 'rm -r -- "$build"' EXIT
xcodebuild -quiet -project "$ios/CommunicationSpike.xcodeproj" -scheme CommunicationSpike \
    -configuration Release -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$build" CODE_SIGNING_ALLOWED=NO build

python3 - "$build/Build/Products/Release-iphonesimulator/CommunicationSpike.app" <<'PY'
import plistlib
import sys
from pathlib import Path


def require(condition, reason):
    if not condition:
        raise SystemExit(reason)


app = Path(sys.argv[1])
keyboard = app / "PlugIns/SpikeKeyboard.appex"
app_info = plistlib.loads((app / "Info.plist").read_bytes())
keyboard_info = plistlib.loads((keyboard / "Info.plist").read_bytes())
manifest = plistlib.loads((app / "PrivacyInfo.xcprivacy").read_bytes())
manifest.setdefault("NSPrivacyTrackingDomains", [])
require(app_info["CFBundleSupportedPlatforms"] == ["iPhoneSimulator"], "Expected a Simulator build")
require(app_info["CFBundleIcons"]["CFBundlePrimaryIcon"]["CFBundleIconName"] == "AppIcon", "Missing compiled AppIcon entry")
require((app / "Assets.car").is_file(), "Missing compiled asset catalog")
require(manifest == {
    "NSPrivacyTracking": False,
    "NSPrivacyTrackingDomains": [],
    "NSPrivacyCollectedDataTypes": [],
    "NSPrivacyAccessedAPITypes": [{
        "NSPrivacyAccessedAPIType": "NSPrivacyAccessedAPICategoryUserDefaults",
        "NSPrivacyAccessedAPITypeReasons": ["CA92.1"],
    }],
}, "Privacy manifest differs from the offline candidate's declarations")
require(keyboard_info["NSExtension"]["NSExtensionPointIdentifier"] == "com.apple.keyboard-service", "Missing keyboard extension")
require(keyboard_info["NSExtension"]["NSExtensionAttributes"]["RequestsOpenAccess"] is False, "Keyboard requested Full Access")
for bundle, info in ((app, app_info), (keyboard, keyboard_info)):
    binary = (bundle / info["CFBundleExecutable"]).read_bytes()
    for marker in (b"/demo/reply", b"COMM_MODEL_DEMO_TOKEN", b"Generate practice replies"):
        require(marker not in binary, f"Debug model demo found in {bundle.name}")
print("Release Simulator packaging passed: app icon, privacy manifest, and embedded offline keyboard.")
PY
