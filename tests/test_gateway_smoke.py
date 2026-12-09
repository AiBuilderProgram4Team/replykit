import json
import unittest
from datetime import datetime
from pathlib import Path

from services.runtime.smoke_gateway import verify_reply


class SyntheticReplyTests(unittest.TestCase):
    def setUp(self):
        fixture = Path(__file__).parent / "fixtures" / "contracts" / "execute.json"
        exchange = json.loads(fixture.read_text(encoding="utf-8"))
        self.request = exchange["request"]
        self.result = exchange["result"]
        self.now = datetime.fromisoformat("2026-01-01T12:04:01Z")

    def test_active_unknown_recipient_reply_allows_preview(self):
        verify_reply(self.request, self.result, self.now)

    def test_wrong_scope_or_expiry_rejects_schema_valid_reply(self):
        for field, value in (
            ("status", "abstain"),
            ("request_id", "another-request"),
            ("conversation_id", "another-conversation"),
            ("session_id", "another-session"),
            ("context_version", 5),
            ("draft_version", 3),
            ("expires_at", "2026-01-01T12:04:01Z"),
            ("expires_at", "2026-01-01T12:05:01Z"),
        ):
            with self.subTest(field=field, value=value):
                with self.assertRaisesRegex(RuntimeError, "does not match the active request"):
                    verify_reply(self.request, self.result | {field: value}, self.now)

    def test_verified_recipient_is_outside_this_copy_only_probe(self):
        request = self.request | {"context": self.request["context"] | {"recipient_verified": True}}
        with self.assertRaisesRegex(RuntimeError, "unexpectedly permits insertion"):
            verify_reply(request, self.result, self.now)
