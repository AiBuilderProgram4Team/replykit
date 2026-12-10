import json
import unittest
from dataclasses import asdict, replace
from datetime import timedelta
from hashlib import sha256

from services.runtime.communication_intelligence import API_VERSION, execute_external
from services.runtime.external_agent_consent import LocalAgentConsent
from services.runtime.external_agent_permissions import (
    ExternalAgentGrant, ExternalAgentIdentity, ExternalTool, fingerprint_context,
)
from services.runtime.harness import Authority, Failure, Provider
from starter.guards import ContextBinding
from test_runtime import FIXTURE, NOW, OUTPUT_FIELDS, OWNER, wire


class LocalAgentConsentTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        exchange = json.loads(FIXTURE.read_text(encoding="utf-8"))
        self.request = exchange["request"]
        self.output = {field: exchange["result"][field] for field in OUTPUT_FIELDS}
        self.binding = ContextBinding("synthetic-conversation-1", "synthetic-session-1", 4, 2, False)
        self.scope = Authority(OWNER, self.binding, "synthetic-consent-1", NOW + timedelta(minutes=1),
                               frozenset({"synthetic"}), False, False)
        self.now = NOW
        self.template = ExternalAgentGrant(
            ExternalAgentIdentity(OWNER, "synthetic-agent"), "synthetic-contact", self.binding,
            self.scope.consent_version, NOW + timedelta(seconds=15), frozenset({ExternalTool.GENERATE_REPLY}),
            self.scope.allowed_providers, context_digest=fingerprint_context(self.request["context"]),
        )
        self.registry = LocalAgentConsent(OWNER, max_grants=1, max_audit_events=2, clock=lambda: self.now)

    def reader(self, grant):
        return self.registry.grant_reader(
            identity=grant.identity, contact_id=grant.contact_id, binding=grant.binding,
            context_digest=grant.context_digest,
        )

    def test_scope_is_exact_and_revoke_matches_generation(self):
        issued = self.registry.issue(self.template)
        self.assertIsNotNone(issued)
        self.assertNotEqual(issued.generation, self.template.generation)
        read = self.reader(issued)
        for altered in (
            replace(issued, identity=replace(issued.identity, owner_id="another-owner")),
            replace(issued, identity=replace(issued.identity, agent_id="another-agent")),
            replace(issued, contact_id="another-contact"),
            replace(issued, binding=replace(self.binding, draft_version=9)),
            replace(issued, context_digest=sha256(b"another synthetic context").digest()),
        ):
            with self.subTest(altered=altered):
                self.assertIsNone(self.reader(altered)())
                self.assertFalse(self.registry.revoke(altered))
                self.assertEqual(read(), issued)
        reissued = self.registry.issue(issued)
        self.assertNotEqual(reissued.generation, issued.generation)
        self.assertFalse(self.registry.revoke(issued))
        self.assertEqual(read(), reissued)
        self.assertTrue(self.registry.revoke(reissued))
        self.assertIsNone(read())

    def test_capacity_fails_closed_and_expired_entries_release_capacity(self):
        first = self.registry.issue(self.template)
        second = replace(self.template, identity=replace(self.template.identity, agent_id="second-agent"))
        self.assertIsNone(self.registry.issue(second))
        self.assertEqual(self.reader(first)(), first)
        self.now = first.expires_at
        self.assertIsNone(self.reader(first)())
        self.assertIsNone(self.registry.issue(second))
        second = replace(second, expires_at=self.now + timedelta(seconds=10))
        self.assertIsNotNone(self.registry.issue(second))
        self.assertIsNone(self.reader(first)())

    def test_observed_clock_rollback_cannot_restore_an_expired_grant(self):
        issued = self.registry.issue(self.template)
        self.assertIsNotNone(issued)
        read = self.reader(issued)
        unrelated = replace(issued, identity=replace(issued.identity, agent_id="another-agent"))

        self.now = issued.expires_at
        self.assertIsNone(self.reader(unrelated)())
        self.now = issued.expires_at - timedelta(seconds=1)
        self.assertIsNone(read())
        self.assertIsNone(self.registry.issue(self.template))

        self.now = issued.expires_at
        self.assertIsNone(read())
        renewed = self.registry.issue(replace(self.template, expires_at=self.now + timedelta(seconds=10)))
        self.assertIsNotNone(renewed)
        self.assertNotEqual(renewed.generation, issued.generation)
        self.assertEqual(read(), renewed)

    def test_wrong_owner_and_ambient_invalid_grants_cannot_be_issued(self):
        for altered in (
            replace(self.template, identity=replace(self.template.identity, owner_id="other-owner")),
            replace(self.template, context_digest=b""),
            replace(self.template, tools=frozenset({ExternalTool.GET_COMMUNICATION_PREFERENCES})),
            replace(self.template, expires_at=self.now.replace(tzinfo=None)),
        ):
            self.assertIsNone(self.registry.issue(altered))
        self.assertIsNotNone(self.registry.issue(self.template))

    def test_audit_is_bounded_and_excludes_identifiers(self):
        first = self.registry.issue(self.template)
        self.assertTrue(self.registry.revoke(first))
        second = self.registry.issue(self.template)
        self.assertNotEqual(first.generation, second.generation)
        recorded = [asdict(event) for event in self.registry.audit_snapshot()]
        self.assertEqual(recorded, [
            {"action": "revoked", "at": NOW}, {"action": "issued", "at": NOW},
        ])
        self.now = None
        self.assertTrue(self.registry.revoke(second))
        self.now = NOW
        self.assertIsNone(self.reader(self.template)())
        self.assertEqual(asdict(self.registry.audit_snapshot()[-1]), {"action": "revoked", "at": None})

    async def test_revocation_and_reissue_in_flight_blocks_old_runtime_result(self):
        first = self.registry.issue(self.template)
        read = self.reader(first)
        calls = []

        async def generate(prompt):
            calls.append(prompt.task)
            if len(calls) == 1:
                self.assertTrue(self.registry.revoke(first))
                self.assertIsNotNone(self.registry.issue(self.template))
            return wire(self.output)

        raw = wire({"version": API_VERSION, "operation": ExternalTool.GENERATE_REPLY, "request": self.request})
        options = {
            "identity": first.identity, "contact_id": first.contact_id, "grant_reader": read,
            "authority_reader": lambda: self.scope, "provider": Provider("synthetic", "fixture", generate),
            "clock": lambda: self.now,
        }
        self.assertEqual(await execute_external(raw, **options), Failure.POLICY_BLOCKED)
        self.assertEqual((await execute_external(raw, **options))["status"], "ok")
        self.assertEqual(calls, ["reply", "reply"])

    async def test_clock_rollback_discards_in_flight_result_and_keeps_revocation_available(self):
        issued = self.registry.issue(self.template)
        self.assertIsNotNone(issued)
        self.now = NOW + timedelta(seconds=5)
        read = self.reader(issued)
        calls = []

        async def generate(prompt):
            calls.append(prompt.task)
            self.now -= timedelta(seconds=1)
            return wire(self.output)

        raw = wire({"version": API_VERSION, "operation": ExternalTool.GENERATE_REPLY, "request": self.request})
        options = {
            "identity": issued.identity, "contact_id": issued.contact_id, "grant_reader": read,
            "authority_reader": lambda: self.scope, "provider": Provider("synthetic", "fixture", generate),
            "clock": lambda: self.now,
        }
        self.assertEqual(await execute_external(raw, **options), Failure.POLICY_BLOCKED)
        self.assertEqual(await execute_external(raw, **options), Failure.POLICY_BLOCKED)
        self.assertEqual(calls, ["reply"])
        self.assertTrue(self.registry.revoke(issued))
        self.assertIsNone(self.registry.audit_snapshot()[-1].at)
        self.now = NOW + timedelta(seconds=5)
        self.assertIsNone(read())
