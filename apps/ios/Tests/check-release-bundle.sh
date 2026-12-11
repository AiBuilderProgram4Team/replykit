#!/bin/bash
set -euo pipefail

ios=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
destination='generic/platform=iOS Simulator'
platform=iPhoneSimulator
product=Release-iphonesimulator
policy="${COMMUNICATION_PRIVACY_POLICY_URL:-}"
case "$#:${1:-}" in
    '0:') ;;
    '1:--app-store')
        if [[ -z "$policy" ]]; then
            printf '%s\n' 'Set COMMUNICATION_PRIVACY_POLICY_URL to the approved App Store privacy policy URL.' >&2
            exit 1
        fi
        destination='generic/platform=iOS'
        platform=iPhoneOS
        product=Release-iphoneos
        ;;
    *)
        printf '%s\n' 'Usage: check-release-bundle.sh [--app-store]' >&2
        exit 2
        ;;
esac
build=$(mktemp -d -t communication-release-preflight)
trap 'rm -r -- "$build"' EXIT
if [[ -n "$policy" ]]; then
    cat > "$build/main.swift" <<'SWIFT'
import Foundation

guard PrivacyPolicyLink.url(from: ProcessInfo.processInfo.environment["COMMUNICATION_PRIVACY_POLICY_URL"]) != nil else {
    FileHandle.standardError.write(Data("Privacy policy URL must be an absolute HTTPS address without credentials.\n".utf8))
    exit(1)
}
SWIFT
    xcrun swiftc "$ios/Sources/SpikeCore/PrivacyPolicyLink.swift" "$build/main.swift" -o "$build/check-policy-url"
    COMMUNICATION_PRIVACY_POLICY_URL="$policy" "$build/check-policy-url"
fi
xcodebuild -quiet -project "$ios/CommunicationSpike.xcodeproj" -scheme CommunicationSpike \
    -configuration Release -destination "$destination" -derivedDataPath "$build" \
    CODE_SIGNING_ALLOWED=NO "COMMUNICATION_PRIVACY_POLICY_URL=$policy" build
xcodebuild -project "$ios/CommunicationSpike.xcodeproj" -configuration Release -sdk "${product#Release-}" \
    -alltargets -showBuildSettings -json > "$build/target-settings.json"

python3 - "$build/Build/Products/$product/CommunicationSpike.app" "$platform" "$policy" "$build/target-settings.json" <<'PY'
import json
import plistlib
import subprocess
import sys
from pathlib import Path


def require(condition, reason):
    if not condition:
        raise SystemExit(reason)


app = Path(sys.argv[1])
platform, policy, settings_path = sys.argv[2:]
keyboard = app / "PlugIns/SpikeKeyboard.appex"
screenshot = app / "PlugIns/ReplyKitScreenshot.appex"
app_info = plistlib.loads((app / "Info.plist").read_bytes())
keyboard_info = plistlib.loads((keyboard / "Info.plist").read_bytes())
screenshot_info = plistlib.loads((screenshot / "Info.plist").read_bytes())
manifest = plistlib.loads((app / "PrivacyInfo.xcprivacy").read_bytes())
manifest.setdefault("NSPrivacyTrackingDomains", [])
require(app_info["CFBundleSupportedPlatforms"] == [platform], "Release target platform did not match")
require(set(app_info.get("UISupportedInterfaceOrientations~ipad", [])) == {
    "UIInterfaceOrientationPortrait", "UIInterfaceOrientationPortraitUpsideDown",
    "UIInterfaceOrientationLandscapeLeft", "UIInterfaceOrientationLandscapeRight",
}, "Release app must declare all iPad multitasking orientations")
require("UILaunchScreen" in app_info or "UILaunchStoryboardName" in app_info, "Release app has no launch screen")
if policy:
    require(app_info.get("CommunicationPrivacyPolicyURL") == policy, "Privacy policy URL did not reach the app bundle")
require("CommunicationPrivacyPolicyURL" not in keyboard_info, "Privacy link belongs only to the containing app")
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
screenshot_extension = screenshot_info["NSExtension"]
require(screenshot_extension["NSExtensionPointIdentifier"] == "com.apple.ui-services", "Missing screenshot action")
require(screenshot_extension["NSExtensionAttributes"]["NSExtensionActivationRule"] == {
    "NSExtensionActivationSupportsImageWithMaxCount": 3,
}, "Screenshot action should accept at most three selected images")
require(screenshot_info["MinimumOSVersion"] == app_info["MinimumOSVersion"], "Screenshot action changed iOS support")
keyboard_group = "group.local.communication.spike"
people_group = "group.local.communication.spike.people"
target_settings = {item["target"]: item["buildSettings"] for item in json.loads(Path(settings_path).read_text())}
for target, groups in (
    ("CommunicationSpike", {keyboard_group, people_group}),
    ("SpikeKeyboard", {keyboard_group}),
    ("ReplyKitScreenshot", {people_group}),
):
    settings = target_settings[target]
    entitlements = plistlib.loads((Path(settings["SRCROOT"]) / settings["CODE_SIGN_ENTITLEMENTS"]).read_bytes())
    group_key = "com.apple.security.application-groups"
    require(set(entitlements) == {group_key} and set(entitlements[group_key]) == groups
            and len(entitlements[group_key]) == len(groups), f"{target} App Group entitlements differ from policy")
for bundle, info in ((app, app_info), (keyboard, keyboard_info), (screenshot, screenshot_info)):
    binary = (bundle / info["CFBundleExecutable"]).read_bytes()
    for marker in (b"/demo/reply", b"COMM_MODEL_DEMO_TOKEN", b"Generate practice replies"):
        require(marker not in binary, f"Debug model demo found in {bundle.name}")
    for marker in (b"v1/local-skills", b"REPLYKIT_SKILL_OPERATOR_TOKEN", b"replykit-skill-pairing.json",
                   b"skillArchiveChoose", b"skillActivationConfirm", b"installedSkillRun",
                   b"skillMarketplaceLoad", b"marketplace-review", b"installedSkillStatus", b"skill_withdrawn",
                   b"skillMarketplaceReport", b"marketplace-report", b"skillRemovalReview", b"removal-review"):
        require(marker not in binary, f"Debug skill import found in {bundle.name}")
    for marker in (b"personMemoryManagedReview", b"personMemoryManagedConfirm", b"replykit-managed-test.json",
                   b"ReplyKitManagedEnrollment",
                   b"memory-review", b"memory-reply", b"workspaceManagedModelPicker"):
        require(marker not in binary, f"Debug managed memory review found in {bundle.name}")
    require(b"127.0.0.1:8765/healthz" not in binary, f"Debug gateway probe found in {bundle.name}")
    require(b"--synthetic-openrouter-reply-flow" not in binary, f"Synthetic OpenRouter reply found in {bundle.name}")
    if bundle != app:
        require(b"https://openrouter.ai" not in binary and b"kSecClassGenericPassword" not in binary,
                f"{bundle.name} includes cloud model or credential access")
    if bundle == screenshot:
        require(b"URLSession" not in binary, "Screenshot action includes network access")
        strings = subprocess.check_output(("strings", "-a", bundle / info["CFBundleExecutable"])).splitlines()
        require({line for line in strings if line.startswith(keyboard_group.encode())} == {people_group.encode()},
                "Screenshot action must address only the dedicated People App Group")
        loads = subprocess.check_output(("otool", "-l", bundle / info["CFBundleExecutable"]), text=True)
        require(any("LC_LOAD_WEAK_DYLIB" in section and "/FoundationModels.framework/" in section
                    for section in loads.split("Load command ")),
                "Screenshot action must weak-link its optional on-device model")
print(f"Release {platform} packaging passed: app icon, privacy manifest, embedded keyboard and screenshot action.")
if policy:
    print("Privacy policy URL reached the containing app bundle.")
PY
