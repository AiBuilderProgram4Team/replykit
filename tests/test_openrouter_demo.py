import asyncio
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch

from services.runtime.harness import GenerationInput
from services.runtime.openrouter_demo import create_provider, parse_completion


ROOT = Path(__file__).resolve().parents[1]
EXCHANGE = json.loads((ROOT / "tests/fixtures/contracts/execute.json").read_text())
REQUEST = EXCHANGE["request"]
PROMPT = GenerationInput("reply", REQUEST["intent"], {
    "messages": REQUEST["context"]["messages"], "draft": REQUEST["context"]["draft"],
})
GENERATED = json.dumps({key: EXCHANGE["result"][key] for key in (
    "status", "candidates", "facts", "hypotheses", "limitations",
)})
API_RESPONSE = {
    "model": "openai/gpt-5.4-mini", "provider": "OpenAI",
    "usage": {"prompt_tokens": 250, "completion_tokens": 193, "cost": 0.001056},
    "choices": [{"finish_reason": "stop", "message": {"content": GENERATED}}],
}
TEST_KEY = "sk-or-synthetic-key"


class OpenRouterDemoTests(unittest.IsolatedAsyncioTestCase):
    def test_outer_response_rejects_ambiguous_billing_and_nonfinite_values(self):
        response = json.dumps(API_RESPONSE)
        for raw in (
            response.replace('"cost": 0.001056', '"cost": 0.009, "cost": 0.001056'),
            response.replace('"cost": 0.001056', '"cost": 1e999999999999999999999999'),
            response.replace('"model": "openai/gpt-5.4-mini"', '"model": "unexpected", "model": "openai/gpt-5.4-mini"'),
            response[:-1] + ', "unknown": NaN}',
        ):
            with self.assertRaises(ValueError):
                parse_completion(raw.encode())

    def test_managed_study_billing_requires_provider_attestation(self):
        response = API_RESPONSE | {"usage": API_RESPONSE["usage"] | {"is_byok": False}}
        self.assertEqual(parse_completion(json.dumps(response).encode(), require_managed_billing=True).content, GENERATED.encode())
        for uncertain in (API_RESPONSE, response | {"usage": response["usage"] | {"is_byok": True}}):
            with self.assertRaises(ValueError):
                parse_completion(json.dumps(uncertain).encode(), require_managed_billing=True)

    async def test_one_approved_attempt_is_shared_by_concurrent_and_restarted_providers(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "attempt.started"
            provider = create_provider(TEST_KEY, marker)
            with patch("services.runtime.openrouter_demo._post", new_callable=AsyncMock) as post:
                post.return_value = json.dumps(API_RESPONSE).encode()
                outcomes = await asyncio.gather(
                    provider.generate(PROMPT), provider.generate(PROMPT), return_exceptions=True,
                )
                self.assertEqual(sum(value == GENERATED.encode() for value in outcomes), 1)
                self.assertTrue(marker.exists())
                with self.assertRaises(ValueError):
                    await create_provider(TEST_KEY, marker).generate(PROMPT)
                self.assertEqual(post.await_count, 1)
                key, raw = post.await_args.args
                self.assertEqual(key, TEST_KEY)
                self.assertNotIn(TEST_KEY.encode(), raw)
                wire = json.loads(raw)
                self.assertEqual(wire["model"], "openai/gpt-5.4-mini")
                self.assertEqual(wire["max_tokens"], 256)
                self.assertEqual(wire["provider"]["only"], ["openai"])
                self.assertEqual(wire["provider"]["data_collection"], "deny")
                self.assertEqual(wire["provider"]["max_price"], {"prompt": 0.75, "completion": 4.5, "request": 0})
                self.assertIs(wire["provider"]["allow_fallbacks"], False)
                self.assertIs(wire["provider"]["zdr"], True)
                self.assertNotIn("tools", wire)

    async def test_failed_or_unexpected_provider_attempt_is_never_retried(self):
        for invalid in (
            API_RESPONSE | {"provider": "unexpected"},
            API_RESPONSE | {"usage": API_RESPONSE["usage"] | {"cost": 0.02}},
            API_RESPONSE | {"choices": [{"finish_reason": "length", "message": {"content": GENERATED}}]},
            API_RESPONSE | {"choices": [{"finish_reason": "stop", "message": {"content": GENERATED, "tool_calls": [{}]}}]},
        ):
            with self.subTest(fields=tuple(invalid)), tempfile.TemporaryDirectory() as directory:
                provider = create_provider(TEST_KEY, Path(directory) / "attempt.started")
                with patch("services.runtime.openrouter_demo._post", new_callable=AsyncMock) as post:
                    post.return_value = json.dumps(invalid).encode()
                    with self.assertRaises(ValueError):
                        await provider.generate(PROMPT)
                    with self.assertRaises(ValueError):
                        await provider.generate(PROMPT)
                    self.assertEqual(post.await_count, 1)

    async def test_only_fixed_fixture_can_consume_an_approval(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "attempt.started"
            provider = create_provider(TEST_KEY, marker)
            with patch("services.runtime.openrouter_demo._post", new_callable=AsyncMock) as post:
                for prompt in (GenerationInput("reply", "not the fixed intent", PROMPT.context),
                               GenerationInput("understand", PROMPT.intent, PROMPT.context)):
                    with self.assertRaises(ValueError):
                        await provider.generate(prompt)
                self.assertFalse(marker.exists())
                post.assert_not_awaited()
