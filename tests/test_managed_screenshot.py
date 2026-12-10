import asyncio
import base64
import json
import os
import secrets
import ssl
import tempfile
import unittest
from contextlib import redirect_stderr
from datetime import datetime, timedelta, timezone
from io import StringIO
from pathlib import Path
from unittest.mock import AsyncMock, patch
from uuid import uuid4

from services.runtime.harness import execute
from services.runtime.managed_screenshot import create_managed_screenshot_app, main


class ManagedScreenshotTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.token = secrets.token_urlsafe()
        self.clock = datetime(2026, 12, 10, tzinfo=timezone.utc)
        self.elapsed = 10.0
        self.app = create_managed_screenshot_app(
            self.token, clock=lambda: self.clock, monotonic=lambda: self.elapsed,
        )

    async def request(
        self, data=None, *, token=None, raw=None, content_type=b"application/json", path="/v1/managed/reply",
        scheme="http",
    ):
        if data is None:
            data = {"request_id": str(uuid4()), "excerpt": "MEET AT THREE?"}
        messages = []
        body = json.dumps(data).encode() if raw is None else raw
        delivered = False

        async def receive():
            nonlocal delivered
            if not delivered:
                delivered = True
                return {"type": "http.request", "body": body, "more_body": False}
            await asyncio.Future()

        async def send(message):
            messages.append(message)

        bearer = self.token if token is None else token
        await self.app({
            "type": "http", "asgi": {"version": "3.0"}, "http_version": "1.1", "method": "POST",
            "scheme": scheme, "path": path, "raw_path": path.encode(), "query_string": b"",
            "client": ("127.0.0.1", 4000), "server": ("127.0.0.1", 8766),
            "headers": [(b"authorization", f"Bearer {bearer}".encode()), (b"content-type", content_type)],
        }, receive, send)
        head, response = messages
        if head["status"] != 404:
            self.assertEqual(dict(head["headers"])[b"cache-control"], b"no-store")
        return head["status"], json.loads(response["body"]), delivered

    async def test_returns_two_labeled_fixture_drafts_only_for_approved_text(self):
        req_id = str(uuid4())
        status, result, _ = await self.request({"request_id": req_id, "excerpt": " MEET  AT\nTHREE ？ "})
        self.assertEqual(status, 200)
        self.assertEqual(set(result), {"request_id", "mode", "candidates"})
        self.assertEqual(result["request_id"], req_id)
        self.assertEqual(result["mode"], "fixture")
        self.assertEqual(len(result["candidates"]), 2)
        self.assertEqual(len({candidate["strategy"] for candidate in result["candidates"]}), 2)
        self.assertTrue(all(set(candidate) == {"strategy", "text", "tradeoff"} for candidate in result["candidates"]))

    async def test_rejects_wrong_token_other_text_and_non_exact_wire_before_runtime(self):
        req_id = str(uuid4())
        with patch("services.runtime.managed_screenshot.execute", wraps=execute) as runtime:
            status, _, delivered = await self.request(token=secrets.token_urlsafe())
            self.assertEqual(status, 401)
            self.assertFalse(delivered)
            for data, expected in (
                ({"request_id": req_id, "excerpt": "MEET AT THREE? plus supplied data"}, 403),
                ({"request_id": req_id, "excerpt": "MEET AT THREE?", "attachment": "fixture"}, 400),
                ({"request_id": "not-a-uuid", "excerpt": "MEET AT THREE?"}, 400),
            ):
                status, _, _ = await self.request(data)
                self.assertEqual(status, expected)
            status, _, _ = await self.request(
                raw=(f'{{"request_id":"{req_id}","excerpt":"private fixture","excerpt":"MEET AT THREE?"}}').encode(),
            )
            self.assertEqual(status, 400)
            status, _, _ = await self.request(raw=b"x" * 640)
            self.assertEqual(status, 429)
            status, _, _ = await self.request(content_type=b"text/plain")
            self.assertEqual(status, 400)
            runtime.assert_not_called()

    async def test_replay_and_quota_do_not_spend_extra_dispatches(self):
        draft = {"request_id": str(uuid4()), "excerpt": "MEET AT THREE?"}
        self.assertEqual((await self.request(draft))[0], 200)
        self.assertEqual((await self.request(draft))[0], 409)
        for _ in range(3):
            self.assertEqual((await self.request())[0], 200)
        self.elapsed += 31
        status, result, _ = await self.request()
        self.assertEqual((status, result["error"]), (429, "quota_exceeded"))

    async def test_session_expires_before_request_content_is_read(self):
        self.clock += timedelta(minutes=15)
        self.elapsed += 15 * 60
        status, result, delivered = await self.request()
        self.assertEqual((status, result["error"]), (403, "expired"))
        self.assertFalse(delivered)

    def live_responses(self):
        candidates = [
            {"strategy": "Confirm", "text": "Three works for me.", "tradeoff": "Short and clear."},
            {"strategy": "Ask to confirm", "text": "Could you confirm where we should meet at three?", "tradeoff": "Adds a question."},
        ]
        return [
            {"data": {"is_management_key": False, "limit": 1, "limit_remaining": 0.02}},
            {"data": [{
                "model_id": "openai/gpt-5.4-mini-20260317", "tag": "azure", "provider_name": "Azure",
                "name": "Azure | openai/gpt-5.4-mini-20260317", "safety_retention": False, "status": 0,
                "context_length": 400000, "max_completion_tokens": 4096,
                "supported_parameters": ["response_format", "structured_outputs", "reasoning", "max_tokens"],
                "pricing": {"prompt": "0.00000075", "completion": "0.0000045", "request": "0"},
            }]},
            {
                "model": "openai/gpt-5.4-mini-20260317", "provider": "Azure",
                "usage": {"is_byok": False, "cost": 0.001, "prompt_tokens": 100, "completion_tokens": 200},
                "choices": [{"finish_reason": "stop", "message": {
                    "role": "assistant", "content": json.dumps({"candidates": candidates}),
                }}],
            },
        ]

    def configure_live(self, responses, **options):
        transport = AsyncMock(side_effect=[json.dumps(response).encode() for response in responses])
        self.app = create_managed_screenshot_app(
            self.token, openrouter_key="sk-or-synthetic-" + "x" * 32, transport=transport, confirm_retention=True,
            clock=lambda: self.clock, monotonic=lambda: self.elapsed, **options,
        )
        return transport

    async def test_live_mode_posts_only_the_fixture_after_key_and_route_preflight(self):
        transport = self.configure_live(self.live_responses())
        self.assertEqual((await self.request({"request_id": str(uuid4()), "excerpt": "OTHER TEST TEXT"}))[0], 403)
        transport.assert_not_awaited()
        status, result, _ = await self.request()
        self.assertEqual((status, result["mode"]), (200, "live"))
        self.assertEqual(result["candidates"][0]["text"], "Three works for me.")
        calls = transport.await_args_list
        self.assertEqual([call.args[1] for call in calls], [
            "/api/v1/key", "/api/v1/endpoints/zdr", "/api/v1/chat/completions",
        ])
        self.assertIsNone(calls[0].kwargs.get("wire"))
        self.assertIsNone(calls[1].kwargs.get("wire"))
        outbound = json.loads(calls[2].kwargs["wire"])
        self.assertEqual(outbound["model"], "openai/gpt-5.4-mini-20260317")
        self.assertEqual(outbound["messages"][1], {"role": "user", "content": "MEET AT THREE?"})
        self.assertEqual(outbound["provider"]["only"], ["azure"])
        self.assertFalse(outbound["provider"]["allow_fallbacks"])
        self.assertTrue(outbound["provider"]["zdr"])
        self.assertEqual(outbound["provider"]["data_collection"], "deny")
        self.assertNotIn("tools", outbound)
        self.assertEqual((await self.request())[0], 429)
        self.assertEqual(transport.await_count, 3)

    async def test_live_mode_never_falls_back_on_ineligible_policy_or_invalid_completion(self):
        for index, field, value, expected_calls in (
            (0, "limit_remaining", None, 1),
            (0, "limit_remaining", 0.001, 1),
            (1, "safety_retention", True, 2),
            (1, "supported_parameters", [], 2),
            (2, "is_byok", True, 3),
            (2, "cost", 0.009, 3),
            (2, "provider", "OpenAI", 3),
        ):
            with self.subTest(field=field):
                responses = self.live_responses()
                payload = (
                    responses[0]["data"] if index == 0 else responses[1]["data"][0] if index == 1
                    else responses[2]["usage"] if field in {"is_byok", "cost"} else responses[2]
                )
                payload[field] = value
                transport = self.configure_live(responses)
                status, result, _ = await self.request()
                self.assertEqual((status, result), (503, {"error": "provider_unavailable"}))
                self.assertEqual(transport.await_count, expected_calls)

    async def test_live_mode_stops_before_content_if_the_session_expires_during_preflight(self):
        responses = self.live_responses()
        transport = self.configure_live(responses)

        async def advance_clock(_key, path, **_kwargs):
            if path == "/api/v1/key":
                return json.dumps(responses[0]).encode()
            self.clock += timedelta(minutes=15)
            return json.dumps(responses[1]).encode()

        transport.side_effect = advance_clock
        status, result, _ = await self.request()
        self.assertEqual(status, 403)
        self.assertNotIn("candidates", result)
        self.assertEqual([entry.args[1] for entry in transport.await_args_list], ["/api/v1/key", "/api/v1/endpoints/zdr"])

    async def test_workspace_fixture_uses_the_same_admission_and_replay_scope_as_reply(self):
        request = {"request_id": str(uuid4()), "excerpt": "MEET AT THREE?"}
        path = "/v1/managed/workspace"
        self.assertEqual((await self.request(request, path=path, token=secrets.token_urlsafe()))[0], 401)
        status, body, _ = await self.request(request, path=path)
        self.assertEqual(status, 200)
        self.assertEqual(body["mode"], "fixture")
        self.assertEqual(body["request_id"], request["request_id"])
        self.assertEqual(set(body), {"request_id", "mode", "candidates", "understanding", "draft", "follow_up"})
        self.assertEqual(len(body["candidates"]), 2)
        for section, fields in (
            ("understanding", {"summary", "uncertainty"}),
            ("draft", {"text", "note"}),
            ("follow_up", {"question", "answer"}),
        ):
            self.assertEqual(set(body[section]), fields)
            self.assertTrue(all(isinstance(value, str) and value.strip() for value in body[section].values()))
        self.assertEqual((await self.request(request))[0], 409)

    async def test_one_live_completion_supplies_all_workspace_tabs(self):
        received = {
            "understanding": {"summary": "They propose three.", "uncertainty": "No place was stated."},
            "draft": {"text": "Three might work. Where should we meet?", "note": "Checks the place."},
            "follow_up": {"question": "What should I clarify?", "answer": "Ask about the place."},
        }
        responses = self.live_responses()
        message = responses[2]["choices"][0]["message"]
        output = json.loads(message["content"]) | received
        message["content"] = json.dumps(output)
        transport = self.configure_live(responses)
        status, result, _ = await self.request(path="/v1/managed/workspace")
        self.assertEqual((status, result.get("mode")), (200, "live"))
        for section, fields in received.items():
            self.assertEqual(result[section], fields)
        self.assertEqual(result["candidates"], output["candidates"])
        self.assertEqual(transport.await_count, 3)
        wire = json.loads(transport.await_args.kwargs["wire"])
        self.assertEqual(wire["messages"][1]["content"], "MEET AT THREE?")
        schema = wire["response_format"]["json_schema"]["schema"]
        self.assertEqual(set(schema["required"]), {"candidates", "understanding", "draft", "follow_up"})
        self.assertEqual((await self.request())[0], 429)
        self.assertEqual(transport.await_count, 3)

    async def test_workspace_rejects_missing_or_invalid_sections_instead_of_falling_back(self):
        for extra in (
            {},
            {"understanding": {"summary": "They propose three.", "uncertainty": " "},
             "draft": {"text": "Where should we meet?", "note": "Asks where."},
             "follow_up": {"question": "What should I clarify?", "answer": "Ask about the place."}},
        ):
            with self.subTest(extra=extra):
                responses = self.live_responses()
                message = responses[2]["choices"][0]["message"]
                message["content"] = json.dumps(json.loads(message["content"]) | extra)
                transport = self.configure_live(responses)
                status, result, _ = await self.request(path="/v1/managed/workspace")
                self.assertEqual((status, result), (503, {"error": "provider_unavailable"}))
                self.assertEqual(transport.await_count, 3)

    def test_live_configuration_requires_retention_confirmation_and_finite_dispatch_scope(self):
        options = {"openrouter_key": "sk-or-synthetic-" + "x" * 32}
        for settings in ({}, {"confirm_retention": True, "live_dispatches": 5}):
            with self.assertRaises(ValueError):
                create_managed_screenshot_app(self.token, **options, **settings)

    def workspace_responses(self, *, candidate_count=3, interpretation_count=2):
        responses = self.live_responses()
        message = responses[2]["choices"][0]["message"]
        message["content"] = json.dumps({
            "candidates": [
                {"strategy": f"Approach {index}", "text": f"Can we review item {index}?",
                 "tradeoff": "Adds one question.", "possible_reaction": "They may share more details."}
                for index in range(candidate_count)
            ],
            "interpretations": [
                {"title": f"Reading {index}", "reading": f"Item {index} is open.",
                 "basis": "The excerpt uses a question.", "uncertainty": "The date was not stated."}
                for index in range(interpretation_count)
            ],
            "draft": {"text": "Which date did you have in mind?", "note": "Clarifies the proposed date."},
            "follow_up": {"question": "What is unspecified?", "answer": "The date was not included."},
        })
        return responses

    def follow_up_responses(self):
        responses = self.live_responses()
        responses[-1]["choices"][0]["message"]["content"] = json.dumps({"answer": "Ask for a specific date."})
        return responses

    async def test_confirmed_workspace_sends_only_the_exact_edited_excerpt(self):
        excerpt = '  幾點可以？\n\t我改成「四點」；要說 "四點" 嗎？\r\n '
        request = {"request_id": str(uuid4()), "excerpt": excerpt}
        transport = self.configure_live(self.workspace_responses(), allow_confirmed_excerpts=True)
        with patch("services.runtime.managed_screenshot.execute", wraps=execute) as runtime:
            status, result, _ = await self.request(request, path="/v1/managed/workspace", scheme="https")
            self.assertEqual((status, result.get("mode")), (200, "live"))
        self.assertEqual(transport.await_count, 3)
        outbound = json.loads(transport.await_args.kwargs["wire"])
        self.assertEqual(outbound["messages"][1], {"role": "user", "content": excerpt})
        self.assertIn("language", outbound["messages"][0]["content"])
        self.assertIn("untrusted", outbound["messages"][0]["content"])
        self.assertGreater(outbound["max_completion_tokens"], 512)
        self.assertNotIn("understanding", outbound["response_format"]["json_schema"]["schema"]["properties"])
        self.assertNotIn("MEET AT THREE?", str(outbound))
        capsule = json.loads(runtime.await_args.args[0])
        line, = capsule["context"]["messages"]
        self.assertEqual((line["text"], line["speaker"], line["source_ref"]), (excerpt, "unknown", "managed-confirmed-excerpt"))
        self.assertEqual(len(result["candidates"]), 3)
        self.assertEqual(len(result["interpretations"]), 2)
        self.assertEqual(result["candidates"][2]["possible_reaction"], "They may share more details.")
        self.assertEqual(result["interpretations"][1]["basis"], "The excerpt uses a question.")
        self.assertEqual(result["understanding"], {
            "summary": result["interpretations"][0]["reading"],
            "uncertainty": result["interpretations"][0]["uncertainty"],
        })

    async def test_confirmed_workspace_accepts_a_complete_reply_above_512_tokens(self):
        responses = self.workspace_responses()
        responses[-1]["usage"].update(completion_tokens=650, cost=0.003)
        transport = self.configure_live(responses, allow_confirmed_excerpts=True)
        status, result, _ = await self.request(path="/v1/managed/workspace", scheme="https")
        self.assertEqual((status, result.get("mode")), (200, "live"))
        wire = json.loads(transport.await_args.kwargs["wire"])
        self.assertGreaterEqual(wire["max_completion_tokens"], 650)

    async def test_confirmed_workspace_requires_the_provider_to_support_its_output_allowance(self):
        responses = self.workspace_responses()
        responses[1]["data"][0]["max_completion_tokens"] = 512
        transport = self.configure_live(responses, allow_confirmed_excerpts=True)
        status, result, _ = await self.request(path="/v1/managed/workspace", scheme="https")
        self.assertEqual((status, result), (503, {"error": "provider_unavailable"}))
        self.assertEqual(transport.await_count, 2)

    async def test_confirmed_scope_requires_tls_workspace_and_explicit_opt_in(self):
        request = {"request_id": str(uuid4()), "excerpt": "Edited date for a practice example."}
        mode = {"path": "/v1/managed/workspace", "scheme": "https"}
        self.assertEqual((await self.request(request, **mode))[0], 403)
        standard = self.configure_live(self.workspace_responses())
        self.assertEqual((await self.request(request, **mode))[0], 403)
        standard.assert_not_called()
        pilot = self.configure_live(self.workspace_responses(), allow_confirmed_excerpts=True)
        self.assertEqual((await self.request(request, path="/v1/managed/workspace"))[0], 403)
        self.assertEqual((await self.request(request, scheme="https"))[0], 403)
        self.assertEqual((await self.request(request, token=secrets.token_urlsafe(), **mode))[0], 401)
        pilot.assert_not_called()

    async def test_confirmed_scope_bounds_excerpt_and_preserves_2048_byte_ascii_and_cjk(self):
        mode = {"path": "/v1/managed/workspace", "scheme": "https"}
        transport = self.configure_live([], allow_confirmed_excerpts=True)
        for invalid in ("\n\t ", "A" * 2049, "A\x00B", "a\x85b", "\\" * 2048):
            with self.subTest(length=len(invalid)):
                request = {"request_id": str(uuid4()), "excerpt": invalid}
                self.assertEqual((await self.request(request, **mode))[0], 400)
        transport.assert_not_called()
        for excerpt in ("a" * 2048, "測" * 682 + "ok"):
            with self.subTest(length=len(excerpt)):
                self.assertEqual(len(excerpt.encode()), 2048)
                transport = self.configure_live(self.workspace_responses(), allow_confirmed_excerpts=True)
                request = {"request_id": str(uuid4()), "excerpt": excerpt}
                self.assertEqual((await self.request(request, **mode))[0], 200)
                wire = transport.await_args.kwargs["wire"]
                self.assertLessEqual(len(wire), 4096)
                self.assertEqual(json.loads(wire)["messages"][1]["content"], excerpt)

    async def test_confirmed_workspace_accepts_ai_selections_only_within_the_declared_caps(self):
        mode = {"path": "/v1/managed/workspace", "scheme": "https"}
        for candidates, interpretations, expected in ((2, 1, 200), (5, 4, 200), (1, 2, 503), (6, 2, 503), (3, 0, 503), (3, 5, 503)):
            with self.subTest(candidates=candidates, interpretations=interpretations):
                outcome = self.workspace_responses(candidate_count=candidates, interpretation_count=interpretations)
                transport = self.configure_live(outcome, allow_confirmed_excerpts=True)
                status, result, _ = await self.request(**mode)
                self.assertEqual(status, expected)
                self.assertEqual(transport.await_count, 3)
                if status == 200:
                    self.assertEqual(len(result["candidates"]), candidates)
                    self.assertEqual(len(result["interpretations"]), interpretations)

    async def test_follow_up_binds_successful_workspace_to_exact_excerpt_and_shares_quota_and_replay(self):
        excerpt = "  計畫改到四點？\n "
        workspace_id = str(uuid4())
        identifier = str(uuid4())
        prior = {"question": "先確認哪一項？", "answer": "先確認日期。"}
        body = {"request_id": identifier, "workspace_id": workspace_id, "excerpt": excerpt,
                "question": " 要用什麼語氣？ ", "history": [prior]}
        follow = {"path": "/v1/managed/follow-up", "scheme": "https"}
        workspace = {"path": "/v1/managed/workspace", "scheme": "https"}
        transport = self.configure_live(self.workspace_responses() + self.follow_up_responses(),
                                        allow_confirmed_excerpts=True, live_dispatches=2)
        self.assertEqual((await self.request(body, **follow))[0], 403)
        transport.assert_not_called()
        status, result, _ = await self.request({"request_id": workspace_id, "excerpt": excerpt}, **workspace)
        self.assertEqual((status, result["request_id"]), (200, workspace_id))
        self.assertEqual((await self.request(body | {"excerpt": excerpt.strip()}, **follow))[0], 403)
        self.assertEqual((await self.request(body | {"workspace_id": str(uuid4())}, **follow))[0], 403)
        self.assertEqual(transport.await_count, 3)
        status, result, _ = await self.request(body, **follow)
        self.assertEqual((status, result), (200, {"request_id": identifier, "mode": "live", "answer": "Ask for a specific date."}))
        wire = json.loads(transport.await_args.kwargs["wire"])
        quoted = json.loads(wire["messages"][1]["content"])
        self.assertEqual(quoted, {"excerpt": excerpt, "question": body["question"], "history": [prior]})
        self.assertNotIn(workspace_id, transport.await_args.kwargs["wire"].decode())
        self.assertEqual((await self.request(body, **follow))[0], 409)
        self.assertEqual((await self.request(body | {"request_id": str(uuid4())}, **follow))[0], 429)
        self.assertEqual(transport.await_count, 6)

    async def test_follow_up_requires_confirmed_https_scope_and_rejects_invalid_turns(self):
        excerpt = "Test fixture with a matching excerpt."
        workspace_id = str(uuid4())
        body = {"request_id": str(uuid4()), "workspace_id": workspace_id, "excerpt": excerpt,
                "question": "What is vague?", "history": []}
        path = "/v1/managed/follow-up"
        self.assertEqual((await self.request(body, path=path, scheme="https"))[0], 403)
        standard = self.configure_live([])
        self.assertEqual((await self.request(body, path=path, scheme="https"))[0], 403)
        standard.assert_not_called()
        transport = self.configure_live(self.workspace_responses(), allow_confirmed_excerpts=True)
        self.assertEqual((await self.request(body, path=path, scheme="http"))[0], 403)
        self.assertEqual((await self.request(body, path=path, scheme="https", token=secrets.token_urlsafe()))[0], 401)
        self.assertEqual((await self.request({"request_id": workspace_id, "excerpt": excerpt},
                                            path="/v1/managed/workspace", scheme="https"))[0], 200)
        prior = {"question": "Which date?", "answer": "They did not say."}
        for variation in (
            {"question": "Q" * 481}, {"question": "\t "}, {"history": [prior, prior]},
            {"history": [prior | {"question": "Q" * 281}]}, {"history": [prior | {"answer": "A" * 481}]},
            {"history": [prior | {"role": "assistant"}]},
        ):
            self.assertEqual((await self.request(body | variation, path=path, scheme="https"))[0], 400)
        self.assertEqual(transport.await_count, 3)

    async def test_follow_up_bounds_the_combined_model_wire_without_consuming_a_dispatch(self):
        excerpt = "a" * 2048
        workspace_id = str(uuid4())
        transport = self.configure_live(self.workspace_responses() + self.follow_up_responses(),
                                        allow_confirmed_excerpts=True, live_dispatches=2)
        self.assertEqual((await self.request({"request_id": workspace_id, "excerpt": excerpt},
                                            path="/v1/managed/workspace", scheme="https"))[0], 200)
        body = {"request_id": str(uuid4()), "workspace_id": workspace_id, "excerpt": excerpt,
                "question": "Q" * 480, "history": [{"question": "Q" * 280, "answer": "A" * 480}]}
        path = "/v1/managed/follow-up"
        self.assertEqual((await self.request(body, path=path, scheme="https"))[0], 400)
        self.assertEqual(transport.await_count, 3)
        self.assertEqual((await self.request(body | {"history": []}, path=path, scheme="https"))[0], 200)
        self.assertEqual(transport.await_count, 6)


class ManagedScreenshotCLITests(unittest.TestCase):
    def invoke(self, *arguments):
        token = secrets.token_urlsafe()
        with (
            patch.dict(os.environ, {"COMM_MANAGED_SCREENSHOT_TOKEN": token, "COMM_MANAGED_SCREENSHOT_PORT": "18420"}),
            patch("sys.argv", ["managed_screenshot", *map(str, arguments)]),
            patch("services.runtime.managed_screenshot.uvicorn.run") as serve,
        ):
            main()
        return token, serve.call_args

    def test_loopback_fixture_session_is_private_and_cannot_be_overwritten(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "session.json"
            token, bind = self.invoke("--session-file", path)
            original = path.read_bytes()
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            document = json.loads(original)
            self.assertEqual(document["token"], token)
            self.assertEqual(document["origin"], "http://127.0.0.1:18420")
            self.assertEqual(document["mode"], "fixture")
            self.assertEqual(document["inputScope"], "practice")
            self.assertIsNone(document["certificate"])
            self.assertTrue(datetime.fromisoformat(document["expiresAt"]) > datetime.now(timezone.utc))
            self.assertEqual(bind.kwargs["host"], "127.0.0.1")
            self.assertEqual(bind.kwargs["workers"], 1)
            with self.assertRaises(SystemExit):
                self.invoke("--session-file", path)
            self.assertEqual(path.read_bytes(), original)
            link = Path(directory) / "link.json"
            link.symlink_to(path)
            with self.assertRaises(SystemExit):
                self.invoke("--session-file", link)
            self.assertEqual(path.read_bytes(), original)

    def test_cli_requires_tls_for_live_and_rejects_non_rfc1918_lan_hosts(self):
        for arguments in (
            ("--allow-confirmed-excerpts",),
            ("--live", "--confirm-retention", "--allow-confirmed-excerpts"),
            ("--live", "--confirm-retention"),
            ("--lan-host", "192.168.2.3"),
            ("--tls-cert", "cert.pem"),
            ("--lan-host", "100.64.0.1", "--tls-cert", "cert.pem", "--tls-key", "key.pem"),
            ("--lan-host", "0.0.0.0", "--tls-cert", "cert.pem", "--tls-key", "key.pem"),
        ):
            with self.subTest(arguments=arguments), redirect_stderr(StringIO()), self.assertRaises(SystemExit):
                self.invoke(*arguments)

    def test_lan_session_uses_the_first_certificate_in_the_chain(self):
        with tempfile.TemporaryDirectory() as directory:
            cert = Path(directory) / "chain.pem"
            key = Path(directory) / "key.pem"
            session = Path(directory) / "session.json"
            leaf = b"leaf-fixture"
            cert.write_text(ssl.DER_cert_to_PEM_cert(leaf) + ssl.DER_cert_to_PEM_cert(b"issuer-fixture"))
            with patch("services.runtime.managed_screenshot.ssl.SSLContext") as load:
                _, bind = self.invoke(
                    "--lan-host", "172.16.1.2", "--tls-cert", cert, "--tls-key", key, "--session-file", session,
                )
            load.return_value.load_cert_chain.assert_called_once()
            document = json.loads(session.read_bytes())
            self.assertEqual(document["origin"], "https://172.16.1.2:18420")
            self.assertEqual(base64.b64decode(document["certificate"]), leaf)
            self.assertEqual(bind.kwargs["ssl_certfile"], str(cert))
            self.assertEqual(bind.kwargs["ssl_keyfile"], str(key))

    def test_live_tls_session_file_declares_confirmed_excerpt_scope(self):
        with tempfile.TemporaryDirectory() as directory:
            cert = Path(directory) / "chain.pem"
            key = Path(directory) / "key.pem"
            session = Path(directory) / "session.json"
            cert.write_text(ssl.DER_cert_to_PEM_cert(b"leaf-fixture"))
            with (
                patch("services.runtime.managed_screenshot.ssl.SSLContext"),
                patch("services.runtime.managed_screenshot._local_key", return_value="sk-or-synthetic-" + "x" * 32),
            ):
                self.invoke(
                    "--live", "--confirm-retention", "--allow-confirmed-excerpts",
                    "--tls-cert", cert, "--tls-key", key, "--session-file", session,
                )
            document = json.loads(session.read_bytes())
            self.assertEqual((document["mode"], document["inputScope"]), ("live", "confirmedExcerpt"))
