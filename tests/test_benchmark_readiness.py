import contextlib
import io
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from evaluations.benchmark import main


class BenchmarkReadinessTests(unittest.TestCase):
    def run_command(self, command):
        buffer = io.StringIO()
        with contextlib.redirect_stdout(buffer):
            status = main([command])
        return status, json.loads(buffer.getvalue())

    def test_configuration_alone_does_not_clear_live_gate(self):
        with tempfile.TemporaryDirectory() as directory:
            with patch("services.runtime.openrouter_demo._ROOT", Path(directory)), patch.dict(
                os.environ, {"MODEL_API_KEY": "synthetic-secret-marker", "DECISION_API_KEY": "synthetic-secret-marker"},
                clear=True,
            ):
                status, report = self.run_command("check-ready")
        self.assertNotEqual(status, 0)
        self.assertEqual(report["status"], "blocked")
        self.assertTrue(report["inputs"]["provider_key_configured"])
        self.assertIn("human_blinded_ratings", report["missing"])
        self.assertIn("authorized_live_provider_runs", report["missing"])
        self.assertNotIn("synthetic-secret-marker", json.dumps(report))

    def test_checks_study_credential_sources_without_authenticating(self):
        key = "sk-or-synthetic-readiness-marker"
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / ".env").write_text(f"OPENROUTER_API_KEY='{key}'\n", encoding="utf-8")
            with patch("services.runtime.openrouter_demo._ROOT", root), patch("http.client.HTTPSConnection") as network:
                for settings, configured in (({}, True), ({"OPENROUTER_STUDY_API_KEY": key}, True),
                                              ({"OPENROUTER_STUDY_API_KEY": "malformed"}, False)):
                    with self.subTest(configured=configured), patch.dict(os.environ, settings, clear=True):
                        status, report = self.run_command("check-ready")
                        self.assertEqual(status, 1)
                        self.assertEqual(report["inputs"]["openrouter_study_key_configured"], configured)
                        self.assertEqual(report["inputs"]["provider_key_configured"], configured)
                        self.assertEqual(report["inputs"]["decision_key_configured"], configured)
                        self.assertNotIn(key, json.dumps(report))
                network.assert_not_called()

    def test_rehearsal_keeps_holdout_reserved(self):
        status, report = self.run_command("rehearse")
        self.assertEqual(status, 0)
        self.assertEqual(report["origin"], "synthetic_rehearsal")
        self.assertEqual(set(report["case_splits"]), {"smoke", "dev"})
        self.assertGreater(report["pair_count"], 0)
        self.assertEqual(report["model_calls"], 0)
        self.assertEqual(report["human_labels"], 0)
        self.assertFalse(report["release_evidence"])
