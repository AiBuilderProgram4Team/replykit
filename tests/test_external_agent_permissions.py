from dataclasses import replace
from datetime import datetime, timedelta, timezone
import unittest

from services.runtime.external_agent_permissions import (
    ExternalAgentGrant,
    ExternalAgentIdentity,
    ExternalTool,
    authorize_external_agent,
)
from services.runtime.harness import Authority, Provider
from starter.guards import ContextBinding


class ExternalAgentPermissionTests(unittest.TestCase):
    def setUp(self):
        self.now = datetime(2026, 12, 10, 6, tzinfo=timezone.utc)
        self.identity = ExternalAgentIdentity("synthetic-owner", "synthetic-agent")
        self.binding = ContextBinding("synthetic-room", "synthetic-session", 3, 2, False)
        self.grant = ExternalAgentGrant(
            identity=self.identity,
            contact_id="synthetic-contact",
            binding=self.binding,
            consent_version="owner-consent-v2",
            expires_at=self.now + timedelta(seconds=20),
            tools=frozenset({ExternalTool.GENERATE_REPLY}),
            local_providers=frozenset({"local-fixture", "grant-only"}),
            context_digest=bytes(32),
        )
        self.authority = Authority(
            owner_id=self.identity.owner_id,
            binding=self.binding,
            consent_version=self.grant.consent_version,
            expires_at=self.now + timedelta(minutes=1),
            allowed_providers=frozenset({"local-fixture", "authority-only"}),
            allow_cloud=True,
            restricted_data=False,
        )
        self.provider = Provider("local-fixture", "fixture-v1", self.reject_dispatch)

    async def reject_dispatch(self, _):
        self.fail("Permission evaluation must not dispatch")

    def authorize(self, **changes):
        arguments = {
            "identity": self.identity,
            "tool": ExternalTool.GENERATE_REPLY,
            "contact_id": self.grant.contact_id,
            "binding": self.binding,
            "context_digest": self.grant.context_digest,
            "grant": self.grant,
            "authority": self.authority,
            "provider": self.provider,
            "now": self.now,
        }
        return authorize_external_agent(**(arguments | changes))

    def test_matching_scope_narrows_provider_cloud_and_expiry(self):
        authorized = self.authorize()
        self.assertEqual(
            authorized,
            replace(
                self.authority,
                allowed_providers=frozenset({"local-fixture"}),
                allow_cloud=False,
                expires_at=self.grant.expires_at,
            ),
        )
        self.assertTrue(self.authority.allow_cloud)
        earlier = self.now + timedelta(seconds=3)
        offset = earlier.astimezone(timezone(timedelta(hours=8)))
        narrowed = self.authorize(authority=replace(self.authority, expires_at=offset))
        self.assertEqual(narrowed.expires_at, earlier)
        self.assertIs(narrowed.expires_at.tzinfo, timezone.utc)

    def test_exact_agent_owner_and_contact_are_required(self):
        for changes in (
            {"identity": replace(self.identity, owner_id="other-owner")},
            {"identity": replace(self.identity, agent_id="other-agent")},
            {"contact_id": "other-contact"},
            {"contact_id": self.binding.conversation_id},
            {"contact_id": " ", "grant": replace(self.grant, contact_id=" ")},
            {"authority": replace(self.authority, owner_id="other-owner")},
        ):
            with self.subTest(changes=changes):
                self.assertIsNone(self.authorize(**changes))

    def test_context_version_matches_current_grant_and_authority(self):
        self.assertIsNone(self.authorize(context_digest=b"unbound"))
        self.assertIsNone(self.authorize(context_digest=b"x" * 32))
        for binding in (
            replace(self.binding, conversation_id="other-room"),
            replace(self.binding, session_id="other-session"),
            replace(self.binding, version=4),
            replace(self.binding, draft_version=3),
            replace(self.binding, recipient_verified=True),
        ):
            with self.subTest(binding=binding):
                self.assertIsNone(self.authorize(binding=binding))
                self.assertIsNone(self.authorize(grant=replace(self.grant, binding=binding)))
                self.assertIsNone(self.authorize(authority=replace(self.authority, binding=binding)))

    def test_unsupported_tasks_and_ungranted_tools_are_denied(self):
        self.assertIsNone(self.authorize(tool=ExternalTool.EVALUATE_REPLY))
        self.assertIsNone(self.authorize(tool="generate_reply"))
        self.assertIsNone(self.authorize(tool="send_message"))
        for tool in (
            ExternalTool.COMPARE_STRATEGIES,
            ExternalTool.EVALUATE_OUTCOME,
            ExternalTool.GET_COMMUNICATION_PREFERENCES,
        ):
            with self.subTest(tool=tool):
                grant = replace(self.grant, tools=frozenset({tool}))
                self.assertIsNone(self.authorize(tool=tool, grant=grant))

    def test_malformed_typed_records_fail_closed(self):
        invalid_binding = replace(self.binding, recipient_verified=0)
        for changes in (
            {"binding": invalid_binding},
            {"provider": replace(self.provider, is_cloud=None)},
            {"authority": replace(self.authority, restricted_data=None)},
            {"grant": replace(self.grant, tools=frozenset({"generate_reply"}))},
            {"grant": replace(self.grant, tools={ExternalTool.GENERATE_REPLY})},
        ):
            with self.subTest(changes=changes):
                self.assertIsNone(self.authorize(**changes))

    def test_revoked_changed_or_missing_scopes_are_denied(self):
        self.assertIsNotNone(self.authorize())
        self.assertIsNone(self.authorize(grant=None))
        self.assertIsNone(self.authorize(authority=None))
        self.assertIsNone(self.authorize(grant=replace(self.grant, consent_version="revised")))
        self.assertIsNone(
            self.authorize(grant=replace(self.grant, tools=frozenset({ExternalTool.UNDERSTAND_CONVERSATION})))
        )

    def test_local_provider_must_be_approved_by_both_scopes(self):
        for changes in (
            {"provider": replace(self.provider, provider_id="authority-only")},
            {"provider": replace(self.provider, provider_id="grant-only")},
            {"provider": replace(self.provider, is_cloud=True)},
            {"authority": replace(self.authority, restricted_data=True)},
        ):
            with self.subTest(changes=changes):
                self.assertIsNone(self.authorize(**changes))

    def test_deadline_is_exclusive_and_requires_an_unambiguous_instant(self):
        self.assertIsNone(self.authorize(now=self.grant.expires_at))
        self.assertIsNone(self.authorize(authority=replace(self.authority, expires_at=self.now)))
        self.assertIsNone(self.authorize(now=self.now.replace(tzinfo=None)))
        self.assertIsNone(self.authorize(grant=replace(self.grant, expires_at=self.grant.expires_at.replace(tzinfo=None))))
        self.assertIsNone(
            self.authorize(authority=replace(self.authority, expires_at=self.authority.expires_at.replace(tzinfo=None)))
        )
