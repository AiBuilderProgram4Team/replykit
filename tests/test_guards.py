import unittest
from dataclasses import replace
from datetime import datetime, timedelta, timezone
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

    def test_expiry(self):
        self.assertFalse(may_insert(self.suggestion, self.binding, self.suggestion.expires_at, True, True))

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
