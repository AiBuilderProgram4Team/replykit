import io
import runpy
import sys
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import Mock, call, patch


ROOT = Path(__file__).resolve().parents[1]
DEV = runpy.run_path(str(ROOT / "dev"))


def unit(unit_id, *depends_on):
    return {
        "id": unit_id,
        "title": unit_id,
        "file": f"units/{unit_id}.md",
        "depends_on": list(depends_on),
    }


class UnitPlanningTests(unittest.TestCase):
    def test_ready_is_derived_only_from_completed_dependencies(self):
        units = [unit("base"), unit("open", "base"), unit("measured", "base"), unit("waiting", "measured")]
        state = {
            "base": {"state": "DONE"},
            "open": {"state": "NOT_STARTED"},
            "measured": {"state": "VERIFIED"},
            "waiting": {"state": "NOT_STARTED"},
        }
        inventory = DEV["plan_units"](units, state)
        self.assertEqual([item["state"] for item in inventory], ["DONE", "READY", "VERIFIED", "NOT_STARTED"])
        self.assertEqual(inventory[-1]["waiting_for"], ["measured"])

    def test_external_blocker_does_not_hide_an_independent_ready_unit(self):
        units = [unit("blocked"), unit("dependent", "blocked"), unit("independent")]
        state = {
            "blocked": {"state": "BLOCKED", "reason": "Device unavailable"},
            "dependent": {"state": "NOT_STARTED"},
            "independent": {"state": "NOT_STARTED"},
        }
        inventory = DEV["plan_units"](units, state)
        self.assertEqual(inventory[0]["reason"], "Device unavailable")
        self.assertEqual(inventory[1]["waiting_for"], ["blocked"])
        self.assertEqual([item["id"] for item in inventory if item["state"] == "READY"], ["independent"])

    def test_external_verification_blocker_keeps_local_work_resumable(self):
        reason = "Signed-device lock-state check is pending."
        state = {"active": {"state": "IN_PROGRESS", "external_blockers": [reason]}}
        units = [unit("active")]
        inventory = DEV["plan_units"](units, state)
        self.assertEqual(inventory[0]["state"], "IN_PROGRESS")
        self.assertEqual(inventory[0]["external_blockers"], [reason])
        output = io.StringIO()
        status = DEV["unit_status"]
        with patch.dict(status.__globals__, load_units=lambda: inventory), redirect_stdout(output):
            status(False)
        self.assertIn(f"External verification BLOCKED: {reason}", output.getvalue())
        state["active"]["state"] = "DONE"
        with self.assertRaisesRegex(ValueError, "active.*external verification"):
            DEV["plan_units"](units, state)

    def test_next_displays_resumable_work_when_no_new_unit_is_ready(self):
        inventory = DEV["plan_units"]([unit("active"), unit("review"), unit("waiting", "review")], {
            "active": {"state": "IN_PROGRESS"},
            "review": {"state": "IN_REVIEW"},
            "waiting": {"state": "IN_PROGRESS"},
        })
        output = io.StringIO()
        next_unit = DEV["next_unit"]
        with patch.dict(next_unit.__globals__, load_units=lambda: inventory), redirect_stdout(output):
            next_unit(["--all"])
        self.assertIn("IN_PROGRESS active active units/active.md", output.getvalue())
        self.assertIn("IN_REVIEW review review units/review.md", output.getvalue())
        self.assertNotIn("waiting", output.getvalue())
        output = io.StringIO()
        with patch.dict(next_unit.__globals__, load_units=lambda: inventory), redirect_stdout(output):
            next_unit(["--json"])
        self.assertEqual(output.getvalue().strip(), "[]")

    def test_ios_simulator_verification_runs_only_the_three_simulator_gates(self):
        cli = DEV["main"]
        run = Mock()
        with patch("sys.argv", ["./dev", "verify", "ios-simulator"]), patch.dict(cli.__globals__, run=run):
            cli()
        self.assertEqual(run.call_args_list, [
            call("swift", "test", "--package-path", "apps/ios"),
            call("apps/ios/Tests/SimulatorUITests/run.sh"),
            call("apps/ios/Tests/check-release-bundle.sh"),
        ])

    def test_ios_simulator_case_replays_named_methods_without_running_the_release_gate(self):
        cli = DEV["main"]
        run = Mock()
        methods = [
            "testSessionCustomRectangleDisclosesBoundsAndExcludesOutsideText",
            "testPeopleCanCreateAContactAndOrganizeWithExplicitConsent",
        ]
        with patch("sys.argv", ["./dev", "verify", "ios-simulator-case", *methods]), patch.dict(cli.__globals__, run=run):
            cli()
        run.assert_called_once_with("apps/ios/Tests/SimulatorUITests/run.sh", *methods)

    def test_gateway_and_self_host_verification_run_synthetic_routes(self):
        checks = {
            "gateway": [
                call(sys.executable, "-m", "services.runtime.smoke_gateway"),
                call(sys.executable, "-m", "services.runtime.smoke_gateway", "--limited-fixture"),
            ],
            "self-host": [call(sys.executable, "-m", "deploy.fixture.verify")],
            "ios-marketplace": [call(sys.executable, "-m", "apps.ios.Tests.SimulatorUITests.run_marketplace")],
        }
        cli = DEV["main"]
        for gate, expected in checks.items():
            with self.subTest(gate=gate):
                run = Mock()
                with patch("sys.argv", ["./dev", "verify", gate]), patch.dict(cli.__globals__, run=run):
                    cli()
                self.assertEqual(run.call_args_list, expected)

    def test_rejects_invalid_graph_state_and_unexplained_blockers(self):
        with self.assertRaisesRegex(ValueError, "unknown or out-of-order dependency"):
            DEV["plan_units"]([unit("a", "unknown")], {"a": {"state": "NOT_STARTED"}})
        with self.assertRaisesRegex(ValueError, "unknown or out-of-order dependency"):
            DEV["plan_units"]([unit("a", "b"), unit("b", "a")], {
                "a": {"state": "NOT_STARTED"},
                "b": {"state": "NOT_STARTED"},
            })
        with self.assertRaisesRegex(ValueError, "blocker reason"):
            DEV["plan_units"]([unit("a")], {"a": {"state": "BLOCKED"}})
        with self.assertRaisesRegex(ValueError, "exactly the indexed units"):
            DEV["plan_units"]([unit("a")], {})

    def test_repository_inventory_has_each_full_product_unit(self):
        inventory = DEV["load_units"]()
        by_id = {item["id"]: item for item in inventory}
        for index in range(14, 50):
            self.assertIn(f"U{index:02}", by_id)
        self.assertEqual(by_id["I01"]["state"], "DONE")
        self.assertIn("U13", by_id["U43"]["depends_on"])

    def test_external_agent_foundation_can_start_without_waiting_for_release(self):
        inventory = {item["id"]: item for item in DEV["load_units"]()}
        for unit_id in ("U44", "U46"):
            self.assertEqual(inventory[unit_id]["waiting_for"], [])
        self.assertEqual(set(inventory["U45"]["depends_on"]), {"U44", "U46"})
        self.assertTrue({"U44", "U45", "U46"} <= set(inventory["U48"]["depends_on"]))
        self.assertNotIn("U43", inventory["U49"]["depends_on"])
