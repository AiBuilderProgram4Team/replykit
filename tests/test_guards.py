import unittest
from dataclasses import replace
from datetime import datetime, timedelta, timezone
from zoneinfo import ZoneInfo
from starter.guards import ContextBinding, Suggestion, may_insert, may_use_provider, may_read_memory, may_learn_outcome, may_promote_skill


class GuardTests(unittest.TestCase):
    def setUp(self):
        self.now = datetime(2026, 12, 9, tzinfo=timezone.utc)
        self.binding = ContextBinding('A', 'S', 3, 1, True)
        self.suggestion = Suggestion(self.binding, self.now + timedelta(seconds=5))

    def test_verified_insert(self):
        self.assertTrue(may_insert(self.suggestion, self.binding, self.now, True, True))

    def test_other_chat(self):
        self.assertFalse(may_insert(self.suggestion, replace(self.binding, conversation_id='B'), self.now, True, True))

    def test_unknown_recipient(self):
        self.assertFalse(may_insert(self.suggestion, replace(self.binding, recipient_verified=False), self.now, True, True))

    def test_draft_change(self):
        self.assertFalse(may_insert(self.suggestion, replace(self.binding, draft_version=2), self.now, True, True))

    def test_new_session(self):
        self.assertFalse(may_insert(self.suggestion, replace(self.binding, session_id='new'), self.now, True, True))

    def test_old_context_version(self):
        active = replace(self.binding, version=self.binding.version + 1)
        self.assertFalse(may_insert(self.suggestion, active, self.now, True, True))

    def test_missing_conversation_or_session(self):
        for field in ('conversation_id', 'session_id'):
            for missing in ('', ' '):
                with self.subTest(field=field, missing=missing):
                    binding = replace(self.binding, **{field: missing})
                    suggestion = replace(self.suggestion, binding=binding)
                    self.assertFalse(may_insert(suggestion, binding, self.now, True, True))

    def test_expiry(self):
        self.assertFalse(may_insert(self.suggestion, self.binding, self.suggestion.expires_at, True, True))

    def test_untrusted_clock_or_expiry_without_offset(self):
        for now, expires_at in (
            (self.now.replace(tzinfo=None), self.suggestion.expires_at),
            (self.now, self.suggestion.expires_at.replace(tzinfo=None)),
            (self.now.replace(tzinfo=None), self.suggestion.expires_at.replace(tzinfo=None)),
        ):
            with self.subTest(now=now, expires_at=expires_at):
                suggestion = replace(self.suggestion, expires_at=expires_at)
                self.assertFalse(may_insert(suggestion, self.binding, now, True, True))

    def test_expiry_uses_instant_across_offsets(self):
        expires_at = self.suggestion.expires_at.astimezone(timezone(timedelta(hours=8)))
        suggestion = replace(self.suggestion, expires_at=expires_at)
        self.assertTrue(may_insert(suggestion, self.binding, self.now, True, True))
        self.assertFalse(may_insert(suggestion, self.binding, self.suggestion.expires_at, True, True))

    def test_expiry_during_repeated_local_hour(self):
        zone = ZoneInfo('America/New_York')
        now = datetime(2026, 11, 1, 1, 15, tzinfo=zone, fold=1)
        expires_at = datetime(2026, 11, 1, 1, 45, tzinfo=zone, fold=0)
        suggestion = replace(self.suggestion, expires_at=expires_at)
        self.assertFalse(may_insert(suggestion, self.binding, now, True, True))

    def test_explicit_confirmation_and_consent(self):
        self.assertFalse(may_insert(self.suggestion, self.binding, self.now, False, True))
        self.assertFalse(may_insert(self.suggestion, self.binding, self.now, True, False))

    def test_provider_gate(self):
        allowed = frozenset({'approved'})
        self.assertTrue(may_use_provider('approved', allowed, True, True, False))
        self.assertFalse(may_use_provider('unapproved', allowed, True, True, False))
        self.assertFalse(may_use_provider('approved', allowed, False, True, False))
        self.assertFalse(may_use_provider('approved', allowed, True, True, True))

    def test_memory_scope(self):
        self.assertTrue(may_read_memory('A', 'A', True))
        self.assertFalse(may_read_memory('A', 'B', True))
        self.assertFalse(may_read_memory('A', 'A', False))

    def test_missing_memory_scope(self):
        self.assertFalse(may_read_memory('', '', True))
        self.assertFalse(may_read_memory(' ', ' ', True))

    def test_outcome_requires_observed_pair(self):
        self.assertTrue(may_learn_outcome(True, True, True, True))
        for i in range(4):
            args = [True] * 4
            args[i] = False
            self.assertFalse(may_learn_outcome(*args))

    def test_skill_promotion(self):
        old = frozenset({'context'})
        self.assertTrue(may_promote_skill(True, old, old, True, True))
        self.assertFalse(may_promote_skill(True, old, old | {'memory'}, True, True))
        self.assertFalse(may_promote_skill(False, old, old, True, True))
        self.assertFalse(may_promote_skill(True, old, old, False, True))
        self.assertFalse(may_promote_skill(True, old, old, True, False))
