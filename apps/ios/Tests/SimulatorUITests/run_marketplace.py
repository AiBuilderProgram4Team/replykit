import json
import os
import plistlib
import secrets
import socket
import subprocess
from dataclasses import asdict
from hashlib import sha256
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import Thread
from time import sleep
from uuid import UUID

import uvicorn

from services.runtime.local_skill_operator import LocalSkillOperator, create_app
from services.runtime.skill_marketplace_reports import MarketplaceReports
from services.runtime.skill_marketplace_withdrawals import SkillMarketplaceWithdrawals
from tests.test_local_skill_marketplace import marketplace, pin_for
from tests.test_local_skill_operator import archive


PROJECT = "apps/ios/CommunicationSpike.xcodeproj"
SCHEME = "CommunicationSpikeMarketplace"


def _write_policy(path: Path, payload: dict) -> None:
    candidate = path.with_suffix(".pending")
    with open(candidate, "x", opener=_private_file) as file:
        json.dump(payload, file)
    candidate.replace(path)


def _private_file(path: str, flags: int) -> int:
    return os.open(path, flags, 0o600)


def _ui_replay(run: Path, destination: str, environment: dict[str, str]) -> None:
    build = run / "Build"
    subprocess.run(["xcodebuild", "-quiet", "-project", PROJECT, "-scheme", SCHEME,
                    "-destination", destination, "-derivedDataPath", str(build),
                    "-parallel-testing-enabled", "NO", "build-for-testing"], check=True)
    test_run, = (build / "Build/Products").glob("*.xctestrun")
    plan = plistlib.loads(test_run.read_bytes())
    if "TestConfigurations" in plan:
        targets = [target for config in plan["TestConfigurations"] for target in config["TestTargets"]]
    else:
        targets = [target for target in plan.values() if isinstance(target, dict) and "TestBundlePath" in target]
    target, = targets
    target.setdefault("EnvironmentVariables", {}).update(environment)
    test_run.chmod(0o600)
    test_run.write_bytes(plistlib.dumps(plan))
    result = run / "Marketplace.xcresult"
    try:
        process = subprocess.run(["xcodebuild", "-quiet", "-xctestrun", str(test_run),
                                  "-destination", destination, "-parallel-testing-enabled", "NO",
                                  "-collect-test-diagnostics", "never", "-resultBundlePath", str(result),
                                  "test-without-building"], check=False)
    finally:
        test_run.unlink()
    summary = json.loads(subprocess.check_output(
        ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", str(result), "--compact"],
    ))
    counts = (summary["passedTests"], summary["failedTests"], summary["skippedTests"])
    print("Marketplace UI tests: %s passed, %s failed, %s skipped" % counts, flush=True)
    for failure in summary.get("testFailures", []):
        print(failure["testIdentifierString"], failure["failureText"], sep="\n  ", flush=True)
    if process.returncode or counts != (3, 0, 0):
        raise ValueError("Marketplace Simulator replay failed")


def _fixture(run: Path, token: str):
    ledger = run / "withdrawals.json"
    reports = run / "reports.json"
    withdrawal_format = "replykit-skill-withdrawals/v1"
    _write_policy(ledger, {"format": withdrawal_format, "pins": []})
    _write_policy(reports, {"format": "replykit-marketplace-reports/v1", "reports": []})
    withdrawn_bundle = archive("clarify-a-meeting")
    reportable_bundle = archive("review-a-boundary")
    withdrawn, reportable = pin_for(withdrawn_bundle), pin_for(reportable_bundle)
    catalog = marketplace((withdrawn, withdrawn_bundle), (reportable, reportable_bundle))
    operator = LocalSkillOperator(withdrawals=SkillMarketplaceWithdrawals(ledger))
    retained_bundle = archive("keep-a-promise")
    removable_bundle = archive("confirm-a-plan", version="2.1.0")
    for bundle in (retained_bundle, removable_bundle):
        review = operator.review(bundle)
        operator.install(UUID(review["review_id"]), review["archive_digest"])
    app = create_app(token, operator, marketplace=catalog, market_reports=MarketplaceReports(reports))

    async def change_policy_after_review(scope, receive, send):
        if scope["type"] != "http" or scope["path"] != "/v1/local-skills/marketplace-review":
            await app(scope, receive, send)
            return
        approved = False

        async def forward(message):
            nonlocal approved
            if message["type"] == "http.response.start":
                approved = message["status"] == 200
            if message["type"] == "http.response.body" and approved:
                _write_policy(ledger, {"format": withdrawal_format, "pins": [asdict(withdrawn)]})
            await send(message)

        await app(scope, receive, forward)

    expected = {"pin": asdict(reportable), "archive_digest": sha256(reportable_bundle).hexdigest(), "reason": "privacy"}
    return change_policy_after_review, operator, expected, reports, pin_for(retained_bundle)


def main() -> None:
    runtime = os.environ.get("SIM_RUNTIME", "com.apple.CoreSimulator.SimRuntime.iOS-26-5")
    device = os.environ.get("SIM_DEVICE_TYPE", "com.apple.CoreSimulator.SimDeviceType.iPhone-17")
    with TemporaryDirectory(prefix="replykit-marketplace-") as directory, socket.socket() as listener:
        run = Path(directory).resolve()
        token = secrets.token_urlsafe()
        app, operator, expected, reports, retained = _fixture(run, token)
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
        server = uvicorn.Server(uvicorn.Config(app, access_log=False, proxy_headers=False, log_level="warning"))
        thread = Thread(target=server.run, kwargs={"sockets": [listener]}, daemon=True)
        simulator = subprocess.check_output(
            ["xcrun", "simctl", "create", "ReplyKit Marketplace Tests", device, runtime], text=True,
        ).strip()
        try:
            subprocess.run(["xcrun", "simctl", "boot", simulator], check=True)
            subprocess.run(["xcrun", "simctl", "bootstatus", simulator, "-b"], check=True)
            thread.start()
            for _ in range(100):
                if server.started:
                    break
                sleep(0.05)
            else:
                raise ValueError("Local Marketplace fixture did not start")
            _ui_replay(run, f"platform=iOS Simulator,id={simulator}", {
                "REPLYKIT_SKILL_OPERATOR_PORT": str(port),
                "REPLYKIT_SKILL_OPERATOR_TOKEN": token,
            })
            entries = json.loads(reports.read_bytes())["reports"]
            if len(entries) != 1 or {key: value for key, value in entries[0].items() if key != "report_id"} != expected:
                raise ValueError("Native workflow did not preserve exact report intent")
            if operator.installed.pins != (retained,):
                raise ValueError("The native workflows changed more than the confirmed removal")
            print("Only the confirmed skill removal and explicitly submitted synthetic report took effect.", flush=True)
        finally:
            server.should_exit = True
            if thread.ident is not None:
                thread.join(timeout=5)
            subprocess.run(["xcrun", "simctl", "shutdown", simulator], check=False)
            subprocess.run(["xcrun", "simctl", "delete", simulator], check=False)


if __name__ == "__main__":
    main()
