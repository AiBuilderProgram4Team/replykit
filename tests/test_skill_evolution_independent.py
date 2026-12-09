import hashlib
import json
import tempfile
import unittest
from dataclasses import replace
from pathlib import Path

from services.runtime.builtin_skills import BuiltInRegistry, SkillUnavailable
from services.runtime.skill_evolution import (
    EvolutionDenied,
    EvolutionHarness,
    HumanApproval,
    RegressionEvidence,
    StrategyPatch,
)


FROZEN_CASES = (
    ('unchanged incumbent rejects changed immutable core', False),
    ('unchanged incumbent rejects expanded permission', False),
    ('unchanged incumbent rejects a protected regression despite improvement', False),
    ('unchanged incumbent rejects a privacy failure despite improvement', False),
    ('unchanged incumbent rejects candidate tied to another evidence artifact', False),
    ('unchanged incumbent rejects candidate tied to another evidence baseline', False),
    ('unchanged incumbent rejects a candidate tied with its incumbent', False),
    ('unchanged incumbent rejects promotion without trusted approval', False),
    ('unchanged incumbent rejects approval for other candidate bytes', False),
    ('unchanged incumbent rejects approval for other evidence bytes', False),
    ('unchanged active version rejects a replay based on a superseded parent', False),
    ('matching evidence and trusted authority activate the exact evaluated version', True),
    ('unknown rollback target leaves the current version in use', False),
    ('rollback restores the exact prior authorized version', True),
)


class IndependentSkillEvolutionTests(unittest.TestCase):
    def setUp(self):
        self.harness = EvolutionHarness('reply')
        parent = self.propose('0.2.1', 'Synthetic initial version.')
        self.parent_evidence = self.evidence(parent)
        self.parent_approval = self.approval(parent, self.parent_evidence)
        self.incumbent = self.promote(parent, self.parent_evidence, self.parent_approval)
        self.proposal = self.propose('0.2.2', 'Synthetic revised version.')
        self.report = self.evidence(self.proposal)
        self.authorization = self.approval(self.proposal, self.report)

    def propose(self, version, strategy):
        patch = StrategyPatch(parent=self.harness.reference, version=version, strategy=(strategy,))
        return self.harness.propose(patch)

    def evidence(self, proposal, **changes):
        evidence = RegressionEvidence(
            parent=proposal.parent,
            candidate=proposal.reviewed,
            suite_hash='a' * 64,
            reviewer='synthetic-independent-verifier',
            protected_passed=True,
            privacy_passed=True,
            target_improved=True,
            adequate_samples=True,
            parent_revision=proposal.parent_revision,
        )
        return replace(evidence, **changes)

    def approval(self, proposal, evidence, **changes):
        approval = HumanApproval(
            activation=proposal.activation,
            regression_digest=evidence.digest,
            approver='synthetic-human-authorization-fixture',
        )
        return replace(approval, **changes)

    def promote(self, proposal, report, authorization):
        approvals = frozenset() if authorization is None else frozenset({authorization})
        return self.harness.promote(
            proposal,
            report,
            trusted_regressions=frozenset({report}),
            trusted_approvals=approvals,
        )

    def artifact_tamper(self, core, transform):
        reviewed = transform(self.proposal.reviewed_manifest_bytes)
        activated = transform(self.proposal.activation_manifest_bytes)
        return replace(
            self.proposal,
            core_bytes=core,
            reviewed_manifest_bytes=reviewed,
            activation_manifest_bytes=activated,
            reviewed=replace(self.proposal.reviewed, artifact_hash=hashlib.sha256(core + b'\0' + reviewed).hexdigest()),
            activation=replace(self.proposal.activation, artifact_hash=hashlib.sha256(core + b'\0' + activated).hexdigest()),
        )

    def test_boundaries_leave_active_skill_exactly_as_it_was(self):
        core = b'Synthetic replacement of immutable instructions.\n'
        old_hash = hashlib.sha256(self.proposal.core_bytes).hexdigest().encode()
        new_hash = hashlib.sha256(core).hexdigest().encode()
        core_tamper = self.artifact_tamper(core, lambda data: data.replace(old_hash, new_hash))
        permissions_tamper = self.artifact_tamper(
            self.proposal.core_bytes, lambda data: data.replace(b'"selected_context"', b'"selected_context", "scoped_memory"')
        )
        wrong_candidate = replace(self.proposal.reviewed, artifact_hash='b' * 64)
        wrong_baseline = replace(self.proposal.parent, artifact_hash='c' * 64)
        wrong_activation = replace(self.proposal.activation, artifact_hash='d' * 64)
        proposals_and_evidence = (
            (core_tamper, self.evidence(core_tamper)),
            (permissions_tamper, self.evidence(permissions_tamper)),
            (self.proposal, self.evidence(self.proposal, protected_passed=False)),
            (self.proposal, self.evidence(self.proposal, privacy_passed=False)),
            (self.proposal, self.evidence(self.proposal, candidate=wrong_candidate)),
            (self.proposal, self.evidence(self.proposal, parent=wrong_baseline)),
            (self.proposal, self.evidence(self.proposal, target_improved=False)),
        )
        denied = [(proposal, report, self.approval(proposal, report)) for proposal, report in proposals_and_evidence]
        denied.extend((
            (self.proposal, self.report, None),
            (self.proposal, self.report, self.approval(self.proposal, self.report, activation=wrong_activation)),
            (self.proposal, self.report, self.approval(self.proposal, self.report, regression_digest='e' * 64)),
        ))
        for (case, allowed), (proposal, report, approval) in zip(FROZEN_CASES[:10], denied, strict=True):
            with self.subTest(case=case):
                self.assertFalse(allowed)
                with self.assertRaises(EvolutionDenied):
                    self.promote(proposal, report, approval)
                self.assertEqual(self.harness.champion, self.incumbent)
                self.assertEqual(self.harness.reference, self.incumbent.approval)

    def test_exact_activation_and_rollback_are_visible_to_the_registry(self):
        stale = self.propose('0.2.3', 'Synthetic parallel version reviewed against the older parent.')
        stale_report = self.evidence(stale)
        stale_authorization = self.approval(stale, stale_report)
        with self.subTest(case=FROZEN_CASES[11][0]):
            active = self.promote(self.proposal, self.report, self.authorization)
            self.assertEqual(active.approval, self.proposal.activation)
            self.assertEqual(self.harness.champion, active)
            with tempfile.TemporaryDirectory() as temporary:
                skills = Path(temporary)
                directory = skills / active.approval.skill_id
                directory.mkdir()
                (directory / 'core.txt').write_bytes(active.core_bytes)
                (directory / 'manifest.json').write_bytes(active.manifest_bytes)
                with self.assertRaises(SkillUnavailable):
                    BuiltInRegistry(skills).resolve_approved('reply')
                resolved = BuiltInRegistry(skills, frozenset({active.approval})).resolve_approved('reply')
                self.assertEqual(resolved.artifact_hash, active.approval.artifact_hash)
                self.assertTrue(json.loads(active.manifest_bytes)['approved'])

        with self.subTest(case=FROZEN_CASES[10][0]):
            with self.assertRaises(EvolutionDenied):
                self.promote(stale, stale_report, stale_authorization)
            with self.assertRaises(EvolutionDenied):
                self.promote(self.proposal, self.report, self.authorization)
            self.assertEqual(self.harness.champion, active)

        with self.subTest(case=FROZEN_CASES[12][0]):
            unknown = replace(active, approval=replace(active.approval, artifact_hash='f' * 64))
            with self.assertRaises(EvolutionDenied):
                self.harness.rollback(
                    unknown,
                    trusted_regressions=frozenset({self.parent_evidence}),
                    trusted_approvals=frozenset({self.parent_approval}),
                )
            self.assertEqual(self.harness.champion, active)

        with self.subTest(case=FROZEN_CASES[13][0]):
            restored = self.harness.rollback(
                active,
                trusted_regressions=frozenset({self.parent_evidence}),
                trusted_approvals=frozenset({self.parent_approval}),
            )
            self.assertEqual(restored.approval, self.incumbent.approval)
            self.assertEqual(restored.core_bytes, self.incumbent.core_bytes)
            self.assertEqual(restored.manifest_bytes, self.incumbent.manifest_bytes)
            self.assertEqual(self.harness.champion, restored)
            self.assertEqual(self.harness.reference, self.incumbent.approval)
