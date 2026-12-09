import json
import tempfile
import unittest
from dataclasses import replace
from hashlib import sha256
from pathlib import Path

from services.runtime.builtin_skills import BuiltInRegistry, SkillUnavailable
from services.runtime.skill_evolution import (
    EvolutionDenied,
    EvolutionHarness,
    HumanApproval,
    RegressionEvidence,
    StrategyPatch,
)


SUITE = sha256(b"synthetic frozen regression plan").hexdigest()


class SkillEvolutionTests(unittest.TestCase):
    def setUp(self):
        self.harness = EvolutionHarness("reply")
        self.base = self.harness.reference

    def proposal(self, version="synthetic-2", strategy=("Synthetic alternative strategy.",)):
        return self.harness.propose(StrategyPatch(self.harness.reference, version, strategy))

    def evidence(self, proposal, **changes):
        return replace(RegressionEvidence(
            proposal.parent, proposal.reviewed, SUITE, "synthetic independent reviewer",
            True, True, True, True, proposal.parent_revision,
        ), **changes)

    def approval(self, proposal, report):
        return HumanApproval(proposal.activation, report.digest, "synthetic human authority")

    def activate(self, proposal):
        report = self.evidence(proposal)
        approval = self.approval(proposal, report)
        active = self.harness.promote(
            proposal, report, trusted_regressions=frozenset({report}),
            trusted_approvals=frozenset({approval}),
        )
        return active, report, approval

    def test_preview_preserves_core_and_explicitly_binds_enablement(self):
        proposal = self.proposal()
        parent = BuiltInRegistry().preview_candidate("reply")
        reviewed = json.loads(proposal.reviewed_manifest_bytes)
        enabled = json.loads(proposal.activation_manifest_bytes)
        self.assertEqual(proposal.core_bytes, parent.core.encode())
        self.assertEqual(reviewed["core_hash"], parent.core_hash)
        self.assertEqual(reviewed["permissions"], ["selected_context"])
        self.assertEqual(reviewed["rubric_id"], parent.rubric_id)
        self.assertEqual(reviewed["parent_version"], parent.version)
        self.assertEqual(reviewed["strategy"], ["Synthetic alternative strategy."])
        self.assertIs(reviewed["approved"], False)
        self.assertEqual(enabled, reviewed | {"approved": True})
        self.assertNotEqual(proposal.reviewed.artifact_hash, proposal.activation.artifact_hash)
        self.assertIsNone(self.harness.champion)
        self.assertEqual(self.harness.reference, self.base)

    def test_synthetic_activation_bytes_load_through_existing_registry(self):
        proposal = self.proposal()
        active, _, _ = self.activate(proposal)
        self.assertEqual(self.harness.champion, active)
        self.assertEqual(self.harness.reference, proposal.activation)

        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            skill = root / "reply-strategy"
            skill.mkdir()
            (skill / "core.txt").write_bytes(active.core_bytes)
            manifest = skill / "manifest.json"
            manifest.write_bytes(active.manifest_bytes)
            with self.assertRaises(SkillUnavailable):
                BuiltInRegistry(root).resolve_approved("reply")
            registry = BuiltInRegistry(root, frozenset({active.approval}))
            self.assertEqual(registry.resolve_approved("reply").strategy, proposal.strategy)
            manifest.write_bytes(proposal.reviewed_manifest_bytes)
            with self.assertRaises(SkillUnavailable):
                registry.resolve_approved("reply")

    def test_missing_or_inexact_trust_leaves_champion_as_is(self):
        proposal = self.proposal()
        report = self.evidence(proposal)
        approval = self.approval(proposal, report)
        for regressions, approvals in (
            (frozenset(), frozenset({approval})),
            (frozenset({report}), frozenset()),
            (frozenset({report}), frozenset({replace(approval, activation=proposal.reviewed)})),
            (frozenset({report}), frozenset({replace(approval, regression_digest="0" * 64)})),
            (frozenset({report}), frozenset({replace(approval, approver=report.reviewer)})),
        ):
            with self.subTest(regressions=regressions, approvals=approvals), self.assertRaises(EvolutionDenied):
                self.harness.promote(
                    proposal, report, trusted_regressions=regressions, trusted_approvals=approvals,
                )
            self.assertIsNone(self.harness.champion)
            self.assertEqual(self.harness.reference, self.base)

    def test_any_failed_evaluation_keeps_the_prior_version(self):
        active, _, _ = self.activate(self.proposal())
        proposal = self.proposal("synthetic-3", ("Another synthetic strategy.",))
        for changes in (
            {"protected_passed": False}, {"privacy_passed": False}, {"target_improved": False},
            {"adequate_samples": False}, {"parent": self.base}, {"suite_hash": "unversioned"},
        ):
            report = self.evidence(proposal, **changes)
            with self.subTest(changes=changes), self.assertRaises(EvolutionDenied):
                self.harness.promote(
                    proposal, report, trusted_regressions=frozenset({report}),
                    trusted_approvals=frozenset({self.approval(proposal, report)}),
                )
            self.assertEqual(self.harness.champion, active)

    def test_modified_proposal_and_stale_parent_cannot_activate(self):
        proposal = self.proposal()
        branch = self.proposal("synthetic-branch")
        report = self.evidence(proposal)
        for changes in (
            {"core_bytes": b"Altered core."},
            {"reviewed_manifest_bytes": proposal.reviewed_manifest_bytes + b" "},
            {"activation_manifest_bytes": proposal.activation_manifest_bytes + b" "},
            {"strategy": ("Altered strategy.",)},
        ):
            altered = replace(proposal, **changes)
            with self.subTest(changes=changes), self.assertRaises(EvolutionDenied):
                self.harness.promote(
                    altered, report, trusted_regressions=frozenset({report}),
                    trusted_approvals=frozenset({self.approval(proposal, report)}),
                )
        active, _, _ = self.activate(proposal)
        with self.assertRaises(EvolutionDenied):
            self.activate(branch)
        self.assertEqual(self.harness.champion, active)

    def test_rollback_rechecks_prior_authority_and_prevents_stale_transition(self):
        old, report, approval = self.activate(self.proposal())
        newer, _, _ = self.activate(self.proposal("synthetic-3", ("Alternative synthetic strategy.",)))
        regressions = frozenset({report})
        approvals = frozenset({approval})
        for expected, accepted_reports, accepted_approvals in (
            (old, regressions, approvals),
            (newer, frozenset(), approvals),
            (newer, regressions, frozenset()),
        ):
            with self.assertRaises(EvolutionDenied):
                self.harness.rollback(
                    expected, trusted_regressions=accepted_reports, trusted_approvals=accepted_approvals,
                )
            self.assertEqual(self.harness.champion, newer)
        restored = self.harness.rollback(
            newer, trusted_regressions=regressions, trusted_approvals=approvals,
        )
        self.assertEqual(restored, replace(old, revision=restored.revision))
        self.assertGreater(restored.revision, newer.revision)
        self.assertIsNone(self.harness.rollback(restored))
        self.assertEqual(self.harness.reference, self.base)
        with self.assertRaises(EvolutionDenied):
            self.proposal()

    def test_a_restored_parent_does_not_revive_an_old_proposal(self):
        waiting = self.proposal("synthetic-waiting")
        active, _, _ = self.activate(self.proposal())
        self.assertIsNone(self.harness.rollback(active))
        self.assertEqual(self.harness.reference, waiting.parent)
        with self.assertRaises(EvolutionDenied):
            self.activate(waiting)
        fresh = self.proposal("synthetic-waiting")
        enabled, _, _ = self.activate(fresh)
        self.assertEqual(self.harness.champion, enabled)

    def test_delayed_rollback_cannot_target_a_restored_activation(self):
        older, report, approval = self.activate(self.proposal())
        newer, _, _ = self.activate(self.proposal("synthetic-3", ("Newer synthetic strategy.",)))
        restored = self.harness.rollback(
            newer, trusted_regressions=frozenset({report}),
            trusted_approvals=frozenset({approval}),
        )
        with self.assertRaises(EvolutionDenied):
            self.harness.rollback(older)
        self.assertEqual(self.harness.champion, restored)

    def test_regenerating_a_proposal_cannot_reuse_old_evidence_or_human_approval(self):
        pending = self.proposal("synthetic-waiting")
        old_report = self.evidence(pending)
        old_approval = self.approval(pending, old_report)
        active, _, _ = self.activate(self.proposal())
        self.assertIsNone(self.harness.rollback(active))
        replacement = self.proposal("synthetic-waiting")
        self.assertEqual(replacement.reviewed, pending.reviewed)
        self.assertEqual(replacement.activation, pending.activation)
        with self.assertRaises(EvolutionDenied):
            self.harness.promote(
                replacement, old_report, trusted_regressions=frozenset({old_report}),
                trusted_approvals=frozenset({old_approval}),
            )
        self.assertIsNone(self.harness.champion)
        fresh_report = self.evidence(replacement)
        with self.assertRaises(EvolutionDenied):
            self.harness.promote(
                replacement, fresh_report, trusted_regressions=frozenset({fresh_report}),
                trusted_approvals=frozenset({old_approval}),
            )
        self.assertIsNone(self.harness.champion)
        self.activate(replacement)

    def test_equal_but_wrongly_typed_trusted_receipt_does_not_authorize(self):
        proposal = self.proposal()
        report = self.evidence(proposal)
        integer_receipt = replace(report, protected_passed=1)
        self.assertEqual(report, integer_receipt)
        self.assertNotEqual(report.digest, integer_receipt.digest)
        with self.assertRaises(EvolutionDenied):
            self.harness.promote(
                proposal, report, trusted_regressions=frozenset({integer_receipt}),
                trusted_approvals=frozenset({self.approval(proposal, report)}),
            )
        self.assertIsNone(self.harness.champion)

    def test_bool_revisions_do_not_match_integer_revisions(self):
        proposal = self.proposal()
        report = self.evidence(proposal)
        approval = self.approval(proposal, report)
        with self.assertRaises(EvolutionDenied):
            self.harness.promote(
                replace(proposal, parent_revision=False), report,
                trusted_regressions=frozenset({report}), trusted_approvals=frozenset({approval}),
            )
        with self.assertRaises(EvolutionDenied):
            self.harness.promote(
                proposal, report, trusted_regressions=frozenset({replace(report, parent_revision=False)}),
                trusted_approvals=frozenset({approval}),
            )
        active, _, _ = self.activate(proposal)
        self.assertEqual(active.revision, 1)
        with self.assertRaises(EvolutionDenied):
            self.harness.rollback(replace(active, revision=True))
        self.assertEqual(self.harness.champion, active)

    def test_invalid_strategy_never_creates_an_artifact(self):
        for strategy in ((), (" ",), ("\ud800",), ("界" * 6_000,), ("a",) * 10_000):
            with self.subTest(strategy_kind=len(strategy)), self.assertRaises(EvolutionDenied):
                self.proposal(strategy=strategy)
        self.assertEqual(self.harness.reference, self.base)
        self.assertIsNone(self.harness.champion)
