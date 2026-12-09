import unittest

from starter.contracts import ContractViolation, validate_payload


class ContextCoverageContractTests(unittest.TestCase):
    def setUp(self):
        self.coverage = {
            "conversation_id": "contact-fixture",
            "session_id": "session-fixture",
            "version": 2,
            "history_complete": False,
            "source_mode": "session",
            "observations": [
                {"message_id": "a", "source_ref": "fixture:a", "certainty": "confirmed"},
                {"message_id": "b", "source_ref": "fixture:b", "certainty": "ocr_uncertain"},
            ],
            "gaps": [
                {"location": "before_selection", "reason": "outside_selection"},
                {"location": "between_messages", "reason": "missing_frames",
                 "after_message_id": "a", "before_message_id": "b"},
            ],
        }

    def test_accepts_uncertain_observation_and_bounded_gap(self):
        validate_payload("context-coverage.schema.json", self.coverage)

    def test_rejects_completeness_claim_or_implicit_gaps(self):
        for invalid in ({"history_complete": True}, {"gaps": []}):
            with self.subTest(invalid=invalid), self.assertRaises(ContractViolation):
                validate_payload("context-coverage.schema.json", {**self.coverage, **invalid})

    def test_rejects_unknown_anchor_raw_content_and_hypotheses(self):
        invalid = [
            {"gaps": [{"location": "between_messages", "reason": "missing_frames", "after_message_id": "a"}]},
            {"gaps": [{"location": "unknown", "reason": "unobserved", "before_message_id": "b"}]},
            {"observations": [{"message_id": "a", "source_ref": "fixture:a", "certainty": "hypothesis"}]},
            {"raw_frame": "synthetic frame data"},
        ]
        for change in invalid:
            with self.subTest(change=change), self.assertRaises(ContractViolation):
                validate_payload("context-coverage.schema.json", {**self.coverage, **change})
