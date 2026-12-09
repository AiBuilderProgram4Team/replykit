import contextlib
import io
import json
import os
import unittest
from unittest.mock import patch

from evaluations.benchmark import main


class BenchmarkReadinessTests(unittest.TestCase):
    def run_command(self, command):
        buffer = io.StringIO()
        with contextlib.redirect_stdout(buffer):
            status = main([command])
        return status, json.loads(buffer.getvalue())

    def test_configuration_alone_does_not_clear_live_gate(self):
        with patch.dict(os.environ, {"MODEL_API_KEY": "synthetic-secret-marker", "DECISION_API_KEY": "synthetic-secret-marker"}):
            status, report = self.run_command("check-ready")
        self.assertNotEqual(status, 0)
        self.assertEqual(report["status"], "blocked")
        self.assertTrue(report["inputs"]["provider_key_configured"])
        self.assertIn("human_blinded_ratings", report["missing"])
        self.assertIn("authorized_live_provider_runs", report["missing"])
        self.assertNotIn("synthetic-secret-marker", json.dumps(report))

    def test_rehearsal_keeps_holdout_reserved(self):
        status, report = self.run_command("rehearse")
        self.assertEqual(status, 0)
        self.assertEqual(report["origin"], "synthetic_rehearsal")
        self.assertEqual(set(report["case_splits"]), {"smoke", "dev"})
        self.assertGreater(report["pair_count"], 0)
        self.assertEqual(report["model_calls"], 0)
        self.assertEqual(report["human_labels"], 0)
        self.assertFalse(report["release_evidence"])
