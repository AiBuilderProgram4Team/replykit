#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)
python=${MODEL_DEMO_PYTHON:-"$root/.venv/bin/python"}
run_dir=$(mktemp -d -t communication-model-demo)
simulator=
gateway=
cleanup() {
    if [[ -n "$gateway" ]]; then
        kill "$gateway" >/dev/null 2>&1 || true
        wait "$gateway" >/dev/null 2>&1 || true
    fi
    if [[ -n "$simulator" ]]; then
        xcrun simctl delete "$simulator" >/dev/null 2>&1 || true
    fi
    rm -r -- "$run_dir"
}
trap cleanup EXIT
cd "$root"

runtime=${SIM_RUNTIME:-com.apple.CoreSimulator.SimRuntime.iOS-26-5}
device_type=${SIM_DEVICE_TYPE:-com.apple.CoreSimulator.SimDeviceType.iPhone-17}
simulator=$(xcrun simctl create "Communication Model Demo Tests" "$device_type" "$runtime")
xcrun simctl boot "$simulator"
xcrun simctl bootstatus "$simulator" -b

export COMM_MODEL_DEMO_TOKEN
export COMM_MODEL_DEMO_PORT
COMM_MODEL_DEMO_TOKEN=$("$python" -c 'import secrets; print(secrets.token_urlsafe())')
COMM_MODEL_DEMO_PORT=$("$python" -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
"$python" -m services.runtime.model_demo >/dev/null 2>&1 &
gateway=$!
"$python" - <<'PY'
import os
import socket
import time

for _ in range(100):
    try:
        with socket.create_connection(("127.0.0.1", int(os.environ["COMM_MODEL_DEMO_PORT"])), timeout=0.1):
            break
    except OSError:
        time.sleep(0.05)
else:
    raise SystemExit("Synthetic model demo gateway did not start")
PY

destination="platform=iOS Simulator,id=$simulator"
xcodebuild -quiet -project apps/ios/CommunicationSpike.xcodeproj -scheme CommunicationSpikeModelDemo \
    -destination "$destination" -derivedDataPath "$run_dir/Build" build-for-testing
test_run=("$run_dir/Build/Build/Products/"*.xctestrun)
"$python" - "${test_run[@]}" <<'PY'
import os
import plistlib
import sys
from pathlib import Path

if len(sys.argv) != 2:
    raise SystemExit("Expected one model demo test run file")
path = Path(sys.argv[1])
run = plistlib.loads(path.read_bytes())
if "TestConfigurations" in run:
    targets = [target for config in run["TestConfigurations"] for target in config["TestTargets"]]
else:
    targets = [target for target in run.values() if isinstance(target, dict) and "TestBundlePath" in target]
if len(targets) != 1:
    raise SystemExit("Expected one model demo test target")
environment = targets[0].setdefault("EnvironmentVariables", {})
for name in ("COMM_MODEL_DEMO_TOKEN", "COMM_MODEL_DEMO_PORT"):
    environment[name] = os.environ[name]
path.chmod(0o600)
path.write_bytes(plistlib.dumps(run))
PY
unset COMM_MODEL_DEMO_TOKEN

result="$run_dir/ModelDemo.xcresult"
xcodebuild -quiet -xctestrun "${test_run[0]}" -destination "$destination" -parallel-testing-enabled NO \
    -collect-test-diagnostics never -resultBundlePath "$result" test-without-building
xcrun xcresulttool get test-results summary --path "$result" --compact | "$python" -c '
import json, sys
summary = json.load(sys.stdin)
passed, failed, skipped = (summary[key] for key in ("passedTests", "failedTests", "skippedTests"))
print("Model demo UI tests:", passed, "passed,", failed, "failed,", skipped, "skipped")
sys.exit(passed != 1 or failed != 0 or skipped != 0)
'
