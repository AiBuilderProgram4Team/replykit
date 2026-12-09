import json
import tempfile
import unittest
from contextlib import ExitStack, redirect_stderr, redirect_stdout
from decimal import Decimal
from io import StringIO
from pathlib import Path
from stat import S_IMODE
from unittest.mock import AsyncMock, patch
from uuid import uuid4

from evaluations import openrouter_study as study
from evaluations.benchmark_protocol import load_frozen_benchmark


_KEY = "sk-or-decision-fixture"
_RECEIPT = "gen-dec-42-private-fixture"
_MODEL = "typesafe/jev-1.14-20261014"
_COST = Decimal("0.0000105")
_LIMIT = {
    "limit": Decimal("0.01"), "limit_remaining": Decimal("0.01"), "limit_reset": None,
    "include_byok_in_limit": True, "is_free_tier": False, "is_management_key": False,
}


def _cli(*argv):
    stdout = StringIO()
    with patch("sys.argv", ["openrouter_study", *argv]), redirect_stdout(stdout), redirect_stderr(StringIO()):
        try:
            code = study.main()
        except SystemExit as error:
            code = error.code
    raw = stdout.getvalue()
    return code, json.loads(raw) if raw else None


def _decision_reply():
    return json.dumps({
        "id": _RECEIPT, "model": _MODEL, "provider": "TypeSafe",
        "answers": {"assessment": {
            "type": "choice", "choice": "option_01", "probabilities": {"option_01": 0.8, "option_02": 0.2},
        }},
        "usage": {"input_tokens": 250, "output_tokens": 50, "cost": float(_COST)},
    }).encode()


def _billing_reply():
    return json.dumps({"data": {
        "id": _RECEIPT, "model": _MODEL, "provider_name": "TypeSafe", "api_type": "decisions",
        "total_cost": float(_COST), "is_byok": False,
    }}).encode()


class OpenRouterDecisionProbeTests(unittest.TestCase):
    def setUp(self):
        self.resources = self.enterContext(ExitStack())
        for target in ("http.client.HTTPSConnection", "asyncio.create_subprocess_exec"):
            self.resources.enter_context(patch(target, side_effect=AssertionError("real network or process launch")))
        self.key = self.resources.enter_context(patch.object(study, "configured_study_key", return_value=_KEY))
        self.details = self.resources.enter_context(patch.object(study, "_read_key_details", return_value=_LIMIT))
        self.post = self.resources.enter_context(patch.object(study, "_post", new_callable=AsyncMock,
                                                                return_value=_decision_reply()))
        self.lookup = self.resources.enter_context(patch.object(study, "get_decision_billing", new_callable=AsyncMock,
                                                                  return_value=_billing_reply()))

    def _prepare_run(self):
        code, plan = _cli("plan-decision")
        self.assertEqual(code, 0)
        batch = study.study_plan(load_frozen_benchmark(), "dev")
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.resources.enter_context(patch.object(study, "_ROOT", root))
        self.resources.enter_context(patch.object(study, "decision_probe_plan", return_value=plan))
        self.resources.enter_context(patch.object(study, "study_plan", return_value=batch))
        return root, plan, batch

    def _run(self, output, digest, approval):
        return _cli("run-decision", str(output), "--approval-id", approval, "--approved-plan-digest", digest,
                    "--max-usd", "0.01", "--retention-confirmed")

    def test_plan_seals_only_frozen_reply_decision_without_reading_credentials(self):
        code, plan = _cli("plan-decision")
        self.assertEqual(code, 0)
        self.assertEqual(plan["purpose"], "decision_billing_probe")
        self.assertEqual((plan["case_id"], plan["split"], plan["task"]), ("S01", "dev", "reply"))
        self.assertEqual(plan["max_attempts"], {"generation": 0, "decision": 1})
        self.assertEqual(plan["estimated_ceiling_usd"], "0.000172032")
        self.assertRegex(plan["digest"], r"^[0-9a-f]{64}$")
        self.assertNotEqual(plan["digest"], study.study_plan(load_frozen_benchmark(), "dev")["digest"])
        self.assertEqual(_cli("plan-decision"), (0, plan))
        self.key.assert_not_called()
        self.details.assert_not_called()
        self.post.assert_not_awaited()
        self.lookup.assert_not_awaited()

    def test_only_decision_is_dispatched_and_authorization_cannot_be_reused_by_batch(self):
        root, plan, batch = self._prepare_run()
        approval = str(uuid4())
        output = root / "probe"
        code, summary = self._run(output, plan["digest"], approval)
        self.assertEqual(code, 0)
        self.assertEqual(summary["origin"], "measured_decision_probe")
        self.assertIs(summary["decision_accepted"], True)
        self.assertEqual(Decimal(summary["confirmed_total_usd"]), _COST)
        self.assertIs(summary["release_evidence"], False)
        self.post.assert_awaited_once()
        fake_key, body = self.post.await_args.args
        self.assertEqual(fake_key, _KEY)
        self.assertEqual(self.post.await_args.kwargs, {"path": "/api/alpha/decisions"})
        request = json.loads(body)
        self.assertEqual(request["model"], "typesafe/jev-1.14")
        self.assertEqual(request["provider"]["only"], ["typesafe/zdr"])
        self.assertIs(request["provider"]["allow_fallbacks"], False)
        self.assertIs(request["provider"]["zdr"], True)
        state = json.loads(request["state"])
        frozen = next(case for case in load_frozen_benchmark().cases if case.case_id == "S01")
        self.assertEqual((state["action"], state["intent"]), (frozen.task, frozen.effective_intent))
        self.assertEqual([(row["speaker"], row["text"]) for row in state["context"]["messages"]], list(frozen.messages))
        self.assertEqual(state["context"]["draft"], frozen.draft or "")
        self.lookup.assert_awaited_once_with(_KEY, _RECEIPT)
        archived_file = output / "decision-probe.json"
        self.assertEqual(S_IMODE(output.stat().st_mode), 0o700)
        self.assertEqual(S_IMODE(archived_file.stat().st_mode), 0o600)
        self.assertEqual({path.name for path in output.iterdir()}, {"plan.json", "decision-probe.json"})
        archived = json.dumps(json.loads(archived_file.read_bytes()), ensure_ascii=False)
        for private in (_KEY, _RECEIPT, frozen.messages[0][1], "option_01", "probabilities"):
            self.assertNotIn(private, archived)
            self.assertNotIn(private, json.dumps(summary, ensure_ascii=False))

        self.details.return_value = _LIMIT | {"limit": Decimal("0.05"), "limit_remaining": Decimal("0.05")}
        reused_code, reused_summary = _cli(
            "run", "dev", str(root / "batch"), "--approval-id", approval, "--approved-plan-digest", batch["digest"],
            "--max-usd", "0.05", "--retention-confirmed", "--skill-preview-approved",
        )
        self.assertNotEqual(reused_code, 0)
        self.assertIsNone(reused_summary)
        self.key.assert_called_once()
        self.details.assert_called_once_with(_KEY)
        self.post.assert_awaited_once()

    def test_unverified_receipt_archives_unknown_amount_without_retry(self):
        root, plan, _ = self._prepare_run()
        self.lookup.side_effect = ValueError("fixture receipt unavailable")
        approval = str(uuid4())
        output = root / "probe"
        code, summary = self._run(output, plan["digest"], approval)
        self.assertEqual(code, 1)
        self.assertIs(summary["decision_accepted"], False)
        self.assertIsNone(summary["confirmed_total_usd"])
        self.assertIs(summary["release_evidence"], False)
        self.assertEqual({path.name for path in output.iterdir()}, {"plan.json", "decision-probe.json"})
        rejected_code, _ = self._run(root / "retry", plan["digest"], approval)
        self.assertNotEqual(rejected_code, 0)
        self.post.assert_awaited_once()
        self.lookup.assert_awaited_once()

    def test_mismatched_plan_or_unbounded_key_cannot_dispatch(self):
        root, plan, batch = self._prepare_run()
        output = root / "probe"
        rejected_code, _ = self._run(output, batch["digest"], str(uuid4()))
        self.assertNotEqual(rejected_code, 0)
        rejected_code, _ = _cli("run-decision", str(output), "--approval-id", str(uuid4()),
                                "--approved-plan-digest", plan["digest"], "--max-usd", "0.01")
        self.assertNotEqual(rejected_code, 0)
        self.key.assert_not_called()
        self.details.assert_not_called()

        self.details.return_value = _LIMIT | {"limit": None}
        rejected_code, _ = self._run(output, plan["digest"], str(uuid4()))
        self.assertNotEqual(rejected_code, 0)
        self.assertFalse(output.exists())
        self.key.assert_called_once()
        self.details.assert_called_once_with(_KEY)
        self.post.assert_not_awaited()
        self.lookup.assert_not_awaited()
