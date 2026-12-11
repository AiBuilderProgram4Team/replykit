#!/bin/bash
set -euo pipefail

selected_tests=$#
for ((index=0; index<selected_tests; index++)); do
    method=$1
    shift
    if [[ ! "$method" =~ ^test[A-Za-z0-9_]+$ ]]; then
        printf 'Expected an OfflineFlowUITests method name, such as testLocalSessionKeepsUnconfirmedRepeatedLines.\n' >&2
        exit 2
    fi
    set -- "$@" "-only-testing:CommunicationSpikeUITests/OfflineFlowUITests/$method"
done

ios_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
run_dir=$(mktemp -d -t communication-spike-simulator)
result="$run_dir/OfflineFlow.xcresult"
simulator=
cleanup() {
    local status=$?
    if [[ -n "$simulator" ]]; then
        xcrun simctl shutdown "$simulator" >/dev/null 2>&1 || true
        xcrun simctl delete "$simulator" >/dev/null 2>&1 || true
    fi
    if [[ "$status" -ne 0 && -d "$result" ]]; then
        rm -rf -- "$run_dir/Build" "$run_dir/SyntheticHost.app"
        printf 'Simulator result bundle retained: %s\n' "$result" >&2
    else
        rm -r -- "$run_dir"
    fi
}
trap cleanup EXIT

runtime=${SIM_RUNTIME:-com.apple.CoreSimulator.SimRuntime.iOS-26-5}
device_type=${SIM_DEVICE_TYPE:-com.apple.CoreSimulator.SimDeviceType.iPhone-17}
simulator=$(xcrun simctl create "Communication Spike UI Tests" "$device_type" "$runtime")
xcrun simctl boot "$simulator"
xcrun simctl bootstatus "$simulator" -b

fixture="$ios_dir/Tests/Fixtures/SyntheticHost"
host_app="$run_dir/SyntheticHost.app"
mkdir "$host_app"
cp "$fixture/Info.plist" "$host_app/Info.plist"
xcrun --sdk iphonesimulator swiftc -parse-as-library -target "$(uname -m)-apple-ios17.0-simulator" \
    "$fixture/SyntheticHost.swift" -o "$host_app/SyntheticHost"
codesign --sign - "$host_app"
xcrun simctl install "$simulator" "$host_app"

test_status=0
xcodebuild -quiet -project "$ios_dir/CommunicationSpike.xcodeproj" -scheme CommunicationSpikeSimulator \
    -destination "platform=iOS Simulator,id=$simulator" -parallel-testing-enabled NO \
    -collect-test-diagnostics never -derivedDataPath "$run_dir/Build" -resultBundlePath "$result" "$@" test || test_status=$?
xcrun xcresulttool get test-results summary --path "$result" --compact | python3 -c '
import json, sys
summary = json.load(sys.stdin)
selected = int(sys.argv[1])
passed, failed, skipped = (summary[key] for key in ("passedTests", "failedTests", "skippedTests"))
print("Simulator UI tests:", passed, "passed,", failed, "failed,", skipped, "skipped")
for failure in summary.get("testFailures", []):
    print(failure["testIdentifierString"], failure["failureText"], sep="\n  ")
valid_count = passed == selected if selected else passed >= 2
sys.exit(not valid_count or failed != 0 or skipped != 0)
' "$selected_tests"
exit "$test_status"
