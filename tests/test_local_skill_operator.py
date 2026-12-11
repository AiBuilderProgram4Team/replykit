import asyncio
import http.client
import json
import os
import secrets
import socket
import stat
import subprocess
import sys
from datetime import datetime, timezone
from hashlib import sha256
from ipaddress import IPv4Address
from pathlib import Path
from tempfile import TemporaryDirectory
from time import monotonic, sleep
from types import SimpleNamespace
import unittest
from unittest.mock import patch
from uuid import UUID, uuid4

from services.runtime.local_skill_marketplace import SkillMarketplace
from services.runtime.local_skill_operator import LocalSkillOperator, create_app
from services.runtime.skill_exchange import SkillExchangeRejected, _archive_bytes
from services.runtime.skill_package import SkillPackagePin


def archive(name="synthetic-skill", version="1.0.0", permissions=("selected_context",), capabilities=("reply",),
            dependencies=()):
    guidance = f"---\nname: {name}\ndescription: Synthetic guidance.\n---\nAsk about the missing date.\n".encode()
    manifest = json.dumps({
        "name": name, "version": version, "format": "replykit-skill/v1", "runtime": "replykit-runtime/v1",
        "capabilities": capabilities, "permissions": permissions, "context_requirements": [], "dependencies": dependencies,
        "provenance": {"source": "synthetic/source", "revision": "a" * 40, "license": "MIT"},
        "integrity": {"SKILL.md": sha256(guidance).hexdigest()},
    }).encode()
    return _archive_bytes(name, (("SKILL.md", guidance), ("manifest.yaml", manifest)))


class LocalSkillOperatorTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.token = secrets.token_urlsafe()
        self.now = 120.0
        self.operator = LocalSkillOperator(clock=lambda: self.now)
        self.app = create_app(self.token, self.operator)

    async def post(self, path, body, *, token=None, media_type=b"application/json", peer="127.0.0.1",
                   method="POST",
                   host=b"127.0.0.1:8767", scheme="http", when_read=None):
        emitted = []
        reads = 0

        async def receive():
            nonlocal reads
            reads += 1
            if reads == 1:
                if when_read is not None:
                    when_read()
                return {"type": "http.request", "body": body, "more_body": False}
            await asyncio.Future()

        async def send(message):
            emitted.append(message)

        await self.app({
            "type": "http", "asgi": {"version": "3.0"}, "http_version": "1.1", "method": method,
            "scheme": scheme, "path": path, "raw_path": path.encode(), "query_string": b"",
            "client": (peer, 12345), "server": ("127.0.0.1", 8767),
            "headers": [(b"host", host), (b"content-type", media_type),
                        (b"authorization", b"Bearer " + (self.token if token is None else token).encode())],
        }, receive, send)
        headers, response = emitted
        self.assertIn((b"cache-control", b"no-store"), headers["headers"])
        return headers["status"], json.loads(response["body"]), reads

    async def review(self, data):
        return await self.post("/v1/local-skills/review", data, media_type=b"application/zip")

    async def confirm(self, review, **changed):
        exact = {key: review[key] for key in ("review_id", "archive_digest")}
        return await self.post("/v1/local-skills/install", json.dumps(exact | changed).encode())

    async def install_skill(self, data):
        status, reviewed, _ = await self.review(data)
        self.assertEqual(status, 200)
        status, receipt, _ = await self.confirm(reviewed)
        self.assertEqual(status, 200)
        return reviewed["package"], receipt

    async def activation_review(self, package, receipt, *, action="reply", **transport):
        return await self.post("/v1/local-skills/activation-review", json.dumps({
            "generation": receipt["generation"], "pin": package["pin"], "action": action,
        }).encode(), **transport)

    async def activation_command(self, command, ticket, id_key, **transport):
        return await self.post(f"/v1/local-skills/{command}", json.dumps({
            id_key: ticket[id_key], "generation": ticket["generation"],
        }).encode(), **transport)

    async def removal_review(self, pin, generation, **transport):
        body = json.dumps({"pin": pin, "generation": generation}).encode()
        return await self.post("/v1/local-skills/removal-review", body, **transport)

    async def test_removal_review_publishes_one_exact_removal_and_requires_fresh_reinstallation(self):
        bundle = archive("synthetic-removable")
        removable, _ = await self.install_skill(bundle)
        retained, receipt = await self.install_skill(archive("synthetic-keep"))
        generation = receipt["generation"]
        original = self.operator.installed

        candidate = removable["pin"] | {"digest": "f" * 64}
        self.assertEqual((await self.removal_review(candidate, generation))[:2],
                         (409, {"error": "removal_unavailable"}))
        status, review, _ = await self.removal_review(removable["pin"], generation)
        self.assertEqual(status, 200)
        self.assertEqual(review, {"review_id": review["review_id"], "generation": generation, "current": removable})
        self.assertEqual(self.operator.installed, original)
        self.assertEqual((await self.activation_command("remove", review | {"review_id": str(uuid4())}, "review_id"))[:2],
                         (409, {"error": "review_stale"}))

        status, updated, _ = await self.activation_command("remove", review, "review_id")
        self.assertEqual(status, 200)
        self.assertEqual(updated["pins"], [retained["pin"]])
        self.assertNotEqual(updated["generation"], generation)
        self.assertEqual((await self.activation_command("remove", review, "review_id"))[0], 409)
        self.assertEqual((await self.removal_review(removable["pin"], generation))[:2],
                         (409, {"error": "review_stale"}))

        other, _ = await self.install_skill(archive("synthetic-after"))
        self.assertCountEqual([pin.name for pin in self.operator.installed.pins],
                              [retained["pin"]["name"], other["pin"]["name"]])
        self.assertEqual((await self.review(archive("synthetic-removable", version="2.0.0")))[0], 400)
        status, reinstall, _ = await self.review(bundle)
        self.assertEqual(status, 200)
        self.assertIsNone(reinstall["previous_version"])
        self.assertNotIn(SkillPackagePin(**removable["pin"]), self.operator.installed.pins)
        self.assertEqual((await self.confirm(reinstall))[0], 200)
        self.assertIn(SkillPackagePin(**removable["pin"]), self.operator.installed.pins)

    async def test_removal_never_cascades_dependencies_and_revokes_the_old_activation(self):
        base, _ = await self.install_skill(archive("synthetic-removal-base"))
        child, receipt = await self.install_skill(archive("synthetic-removal-child", dependencies=[base["pin"]]))
        original = self.operator.installed
        status, preview, _ = await self.activation_review(base, receipt)
        self.assertEqual(status, 200)
        status, lease, _ = await self.activation_command("activate", preview, "review_id")
        self.assertEqual(status, 200)
        self.assertEqual((await self.removal_review(base["pin"], receipt["generation"]))[:2],
                         (409, {"error": "removal_unavailable"}))
        self.assertEqual(self.operator.installed, original)

        status, removal, _ = await self.removal_review(child["pin"], receipt["generation"])
        self.assertEqual(status, 200)
        status, updated, _ = await self.activation_command("remove", removal, "review_id")
        self.assertEqual(status, 200)
        self.assertEqual(updated["pins"], [base["pin"]])
        self.assertEqual((await self.activation_command("activation-status", lease, "activation_id"))[0], 409)
        self.assertEqual((await self.activation_review(base, updated))[0], 200)

    async def test_interrupted_first_install_can_be_retried_after_another_skill_is_removed(self):
        other, receipt = await self.install_skill(archive("synthetic-previous-install"))
        bundle = archive("synthetic-interrupted-install")
        status, pending, _ = await self.review(bundle)
        self.assertEqual(status, 200)

        def expired(*_args, **_kwargs):
            self.now += 180

        with patch.object(self.operator, "_authorize_publication", side_effect=expired):
            self.assertEqual((await self.confirm(pending))[:2], (409, {"error": "review_stale"}))
        status, removal, _ = await self.removal_review(other["pin"], receipt["generation"])
        self.assertEqual(status, 200)
        self.assertEqual((await self.activation_command("remove", removal, "review_id"))[0], 200)
        self.assertEqual(self.operator.installed.pins, ())

        unknown = archive("synthetic-interrupted-install", version="2.0.0")
        self.assertEqual((await self.review(unknown))[0], 400)
        status, fresh, _ = await self.review(bundle)
        self.assertEqual(status, 200)
        self.assertNotEqual(fresh["review_id"], pending["review_id"])
        self.assertEqual((await self.confirm(pending))[0], 409)
        self.assertEqual((await self.confirm(fresh))[0], 200)
        self.assertEqual(self.operator.installed.pins, (SkillPackagePin(**pending["package"]["pin"]),))

    async def test_removal_rechecks_pairing_and_review_deadline_before_publication(self):
        for lifetime, expiry, expected in ((60, 180, (403, {"error": "policy_blocked"})),
                                           (900, 240, (409, {"error": "review_stale"}))):
            with self.subTest(lifetime=lifetime):
                self.setUp()
                package, receipt = await self.install_skill(archive())
                self.pair_operator(lifetime=lifetime)
                transport = {"peer": "192.168.40.81", "host": b"192.168.40.12:8767", "scheme": "https"}
                status, review, _ = await self.removal_review(package["pin"], receipt["generation"], **transport)
                self.assertEqual(status, 200)
                original = self.operator.installed
                validate = self.operator._registry._removal_selection

                def validate_at_expiry(*args):
                    selected = validate(*args)
                    self.now = expiry
                    return selected

                with patch.object(self.operator._registry, "_removal_selection", side_effect=validate_at_expiry):
                    outcome = await self.activation_command("remove", review, "review_id", **transport)
                self.assertEqual(outcome[:2], expected)
                self.assertEqual(self.operator.installed, original)

    async def test_removal_rejects_malformed_and_cross_channel_confirmations(self):
        package, receipt = await self.install_skill(archive())
        generation = receipt["generation"]
        denied = await self.removal_review(package["pin"], generation, token="wrong")
        self.assertEqual((denied[0], denied[2]), (401, 0))
        for pin, candidate in ((package["pin"], generation.replace("-", "")),
                               (package["pin"] | {"extra": None}, generation),
                               (package["pin"] | {"digest": "a"}, generation)):
            with self.subTest(pin=pin, generation=candidate):
                response = await self.removal_review(pin, candidate)
                self.assertEqual(response[:2], (400, {"error": "invalid_request"}))
        status, removal, _ = await self.removal_review(package["pin"], generation)
        self.assertEqual(status, 200)
        original_app = self.app
        self.app = create_app(self.token, self.operator)
        self.assertEqual((await self.activation_command("remove", removal, "review_id"))[:2],
                         (409, {"error": "review_stale"}))
        self.assertEqual(self.operator.installed.pins, (SkillPackagePin(**package["pin"]),))
        self.app = original_app
        self.assertEqual((await self.activation_command("remove", removal, "review_id"))[0], 200)

    async def test_removing_withdrawn_skill_preserves_history_and_does_not_require_the_policy_to_be_available(self):
        from services.runtime.skill_marketplace_withdrawals import SkillMarketplaceWithdrawals

        with TemporaryDirectory() as tmp:
            ledger = Path(tmp).resolve() / "withdrawals.json"
            ledger.write_text('{"format":"replykit-skill-withdrawals/v1","pins":[]}')
            ledger.chmod(0o600)
            self.operator = LocalSkillOperator(clock=lambda: self.now, withdrawals=SkillMarketplaceWithdrawals(ledger))
            self.app = create_app(self.token, self.operator)
            bundle = archive()
            package, receipt = await self.install_skill(bundle)
            pin = SkillPackagePin(**package["pin"])
            ledger.write_text(json.dumps({"format": "replykit-skill-withdrawals/v1", "pins": [package["pin"]]}))
            self.assertEqual((await self.activation_review(package, receipt))[0], 410)
            status, removal, _ = await self.removal_review(package["pin"], receipt["generation"])
            self.assertEqual(status, 200)
            ledger.unlink()
            status, updated, _ = await self.activation_command("remove", removal, "review_id")
            self.assertEqual(status, 200)
            self.assertEqual(updated["pins"], [])
            checkpoint = ledger.with_name("installed.json")
            saved = self.operator.save_installed_checkpoint(checkpoint)
            with self.assertRaises(SkillExchangeRejected):
                LocalSkillOperator.reopen_installed(
                    checkpoint, expected_digest=saved["digest"], scope=UUID(saved["scope"]), archives={},
                )
            ledger.write_text(json.dumps({"format": "replykit-skill-withdrawals/v1", "pins": [package["pin"]]}))
            ledger.chmod(0o600)
            self.operator = LocalSkillOperator.reopen_installed(
                checkpoint, expected_digest=saved["digest"], scope=UUID(saved["scope"]), archives={pin: bundle},
                withdrawals=SkillMarketplaceWithdrawals(ledger),
            )
            self.app = create_app(self.token, self.operator)
            self.assertEqual(self.operator.installed.pins, ())
            self.assertEqual((await self.activation_command("remove", removal, "review_id"))[0], 409)
            self.assertEqual((await self.review(bundle))[:2], (410, {"error": "skill_withdrawn"}))

    async def test_marketplace_discovery_and_exact_preview_share_the_explicit_install_gate(self):
        bundle = archive()
        pin = SkillPackagePin(**LocalSkillOperator().review(bundle)["package"]["pin"])
        marketplace = SkillMarketplace(((pin, bundle),), permission_ceiling=frozenset({"selected_context"}))
        self.app = create_app(self.token, self.operator, marketplace=marketplace)
        catalog_path = "/v1/local-skills/marketplace"
        review_path = "/v1/local-skills/marketplace-review"
        self.assertEqual((await self.post(catalog_path, b"", token="wrong", method="GET"))[0], 401)
        status, catalog, reads = await self.post(catalog_path, b"", method="GET")
        self.assertEqual((status, reads), (200, 0))
        entry, = catalog["entries"]
        request = {"pin": entry["package"]["pin"], "archive_digest": entry["archive_digest"]}
        self.assertEqual((await self.post(review_path, json.dumps(request).encode(), token="wrong"))[::2], (401, 0))
        self.assertEqual((await self.post(review_path, json.dumps(request | {"archive_digest": "0" * 64}).encode()))[0], 409)
        status, preview, _ = await self.post(review_path, json.dumps(request).encode())
        self.assertEqual(status, 200)
        self.assertEqual(preview["package"], entry["package"])
        self.assertEqual(self.operator.installed.pins, ())
        self.assertEqual((await self.confirm(preview))[0], 200)
        self.assertEqual(self.operator.installed.pins, (pin,))

    async def test_marketplace_catalog_is_withheld_if_pairing_expires_during_assembly(self):
        catalog = SkillMarketplace((), permission_ceiling=frozenset({"selected_context"}))
        self.pair_operator(marketplace=catalog)

        def expired_catalog(*, excluding=()):
            self.now += 120
            return {"entries": []}

        with patch.object(catalog, "catalog", side_effect=expired_catalog):
            status, _, reads = await self.post(
                "/v1/local-skills/marketplace", b"", method="GET", peer="192.168.40.81",
                host=b"192.168.40.12:8767", scheme="https",
            )
        self.assertEqual((status, reads), (403, 0))

    async def test_marketplace_reporting_is_explicitly_unavailable_without_a_report_store(self):
        bundle = archive()
        pin = SkillPackagePin(**LocalSkillOperator().review(bundle)["package"]["pin"])
        marketplace = SkillMarketplace(((pin, bundle),), permission_ceiling=frozenset({"selected_context"}))
        self.app = create_app(self.token, self.operator, marketplace=marketplace)
        _, catalog, _ = await self.post("/v1/local-skills/marketplace", b"", method="GET")
        entry, = catalog["entries"]
        report = json.dumps({
            "pin": entry["package"]["pin"], "archive_digest": entry["archive_digest"], "reason": "privacy",
        }).encode()
        path = "/v1/local-skills/marketplace-report"
        self.assertEqual((await self.post(path, report, token="wrong"))[::2], (401, 0))
        self.assertEqual((await self.post(path, report))[:2], (503, {"error": "marketplace_reporting_unavailable"}))

    async def test_marketplace_reporting_is_unavailable_without_withdrawal_policy(self):
        marketplace, reports, _, payload = self.report_fixture()
        self.app = create_app(self.token, LocalSkillOperator(), marketplace=marketplace, market_reports=reports)
        self.assertEqual((await self.post("/v1/local-skills/marketplace-report", json.dumps(payload).encode()))[:2],
                         (503, {"error": "marketplace_reporting_unavailable"}))
        self.assertEqual(reports.rows(), [])

    def report_fixture(self):
        from services.runtime.skill_marketplace_reports import MarketplaceReports
        from services.runtime.skill_marketplace_withdrawals import SkillMarketplaceWithdrawals
        from tests.test_skill_marketplace_reports import empty_queue

        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        private = Path(folder.name).resolve()
        reports = MarketplaceReports(empty_queue(private / "reports.json"))
        withdrawals = private / "withdrawals.json"
        withdrawals.write_text(json.dumps({"format": "replykit-skill-withdrawals/v1", "pins": []}))
        withdrawals.chmod(0o600)
        self.operator = LocalSkillOperator(clock=lambda: self.now, withdrawals=SkillMarketplaceWithdrawals(withdrawals))
        bundle = archive()
        pin = SkillPackagePin(**LocalSkillOperator().review(bundle)["package"]["pin"])
        marketplace = SkillMarketplace(((pin, bundle),), permission_ceiling=frozenset({"selected_context"}))
        entry, = marketplace.catalog()["entries"]
        payload = {"pin": entry["package"]["pin"], "archive_digest": entry["archive_digest"], "reason": "security"}
        return marketplace, reports, withdrawals, payload

    async def test_marketplace_report_accepts_only_exact_public_metadata_and_does_not_install(self):
        marketplace, reports, withdrawals, payload = self.report_fixture()
        self.app = create_app(self.token, self.operator, marketplace=marketplace, market_reports=reports)
        path = "/v1/local-skills/marketplace-report"
        self.assertEqual((await self.post(path, json.dumps(payload).encode(), token="wrong"))[::2], (401, 0))
        self.assertEqual((await self.post(path, json.dumps(payload).encode(), peer="192.168.40.81"))[::2], (403, 0))
        for invalid in (payload | {"reason": "please see synthetic text"}, payload | {"note": "synthetic text"},
                        payload | {"reason": ["security"]}):
            self.assertEqual((await self.post(path, json.dumps(invalid).encode()))[:2], (400, {"error": "invalid_request"}))
        self.assertEqual((await self.post(
            path, json.dumps(payload).encode().replace(b'"security"', b'"security","reason":"privacy"'),
        ))[:2], (400, {"error": "invalid_request"}))
        for stale in (payload | {"archive_digest": "0" * 64}, payload | {"pin": payload["pin"] | {"version": "2.0.0"}}):
            self.assertEqual((await self.post(path, json.dumps(stale).encode()))[:2],
                             (409, {"error": "marketplace_entry_unavailable"}))
        self.assertEqual(reports.rows(), [])
        body = json.dumps(payload).encode()
        status, receipt, _ = await self.post(path, body)
        self.assertEqual(status, 200)
        self.assertEqual(receipt.keys(), {"report_id", "status"})
        self.assertEqual(receipt["status"], "received")
        self.assertEqual(UUID(receipt["report_id"]).version, 4)
        self.assertEqual((await self.post(path, body))[:2], (200, receipt))
        self.assertEqual(reports.rows(), [{"report_id": receipt["report_id"], **payload}])
        self.assertEqual(self.operator.installed.pins, ())
        withdrawals.write_text(json.dumps({"format": "replykit-skill-withdrawals/v1", "pins": [payload["pin"]]}))
        self.assertEqual((await self.post(path, body))[:2], (410, {"error": "skill_withdrawn"}))
        self.assertEqual(len(reports.rows()), 1)
        withdrawals.unlink()
        self.assertEqual((await self.post(path, body))[:2], (503, {"error": "marketplace_reporting_unavailable"}))

    async def test_report_rechecks_pairing_immediately_before_publication(self):
        marketplace, reports, _, payload = self.report_fixture()
        self.pair_operator(marketplace=marketplace, market_reports=reports)
        verify = self.operator.withdrawn_pins

        def read_policy_at_expiry():
            pins = verify()
            self.now += 120
            return pins

        with patch.object(self.operator, "withdrawn_pins", side_effect=read_policy_at_expiry):
            response = await self.post(
                "/v1/local-skills/marketplace-report", json.dumps(payload).encode(), peer="192.168.40.81",
                host=b"192.168.40.12:8767", scheme="https",
            )
        self.assertEqual(response[:2], (403, {"error": "policy_blocked"}))
        self.assertEqual(reports.rows(), [])

    async def test_marketplace_withdrawal_hides_exact_pin_and_denies_dependent_active_lease(self):
        core, other = archive("synthetic-core"), archive("synthetic-other")
        core_pin = SkillPackagePin(**LocalSkillOperator().review(core)["package"]["pin"])
        other_pin = SkillPackagePin(**LocalSkillOperator().review(other)["package"]["pin"])
        policy = set()
        self.operator = LocalSkillOperator(clock=lambda: self.now, withdrawals=SimpleNamespace(snapshot=lambda: frozenset(policy)))
        marketplace = SkillMarketplace(((core_pin, core), (other_pin, other)), permission_ceiling=frozenset({"selected_context"}))
        self.app = create_app(self.token, self.operator, marketplace=marketplace)
        core_package, _ = await self.install_skill(core)
        child, receipt = await self.install_skill(archive("synthetic-child", dependencies=(core_package["pin"],)))
        _, preview, _ = await self.activation_review(child, receipt)
        _, lease, _ = await self.activation_command("activate", preview, "review_id")
        self.assertEqual((await self.activation_command("activation-status", lease, "activation_id"))[0], 200)

        policy.add(core_pin)
        catalog_path = "/v1/local-skills/marketplace"
        _, catalog, _ = await self.post(catalog_path, b"", method="GET")
        self.assertEqual([entry["package"]["pin"]["name"] for entry in catalog["entries"]], ["synthetic-other"])
        installed = self.operator.installed_catalog()
        self.assertEqual(installed["generation"], receipt["generation"])
        self.assertTrue(any(package["pin"] == core_package["pin"] for package in installed["packages"]))
        self.assertEqual((await self.activation_command("activation-status", lease, "activation_id"))[:2],
                         (410, {"error": "skill_withdrawn"}))
        self.assertEqual((await self.activation_review(child, receipt))[:2], (410, {"error": "skill_withdrawn"}))
        self.assertEqual((await self.review(core))[:2], (410, {"error": "skill_withdrawn"}))
        market_request = {"pin": core_package["pin"], "archive_digest": sha256(core).hexdigest()}
        self.assertEqual((await self.post("/v1/local-skills/marketplace-review", json.dumps(market_request).encode()))[:2],
                         (410, {"error": "skill_withdrawn"}))
        _, still_ready, _ = await self.review(other)
        self.assertEqual((await self.confirm(still_ready))[0], 200)

    async def test_marketplace_withdrawal_during_install_or_rollback_publication_is_denied(self):
        policy = set()
        self.operator = LocalSkillOperator(clock=lambda: self.now, withdrawals=SimpleNamespace(snapshot=lambda: frozenset(policy)))
        self.app = create_app(self.token, self.operator)
        first, old = await self.install_skill(archive())
        first_pin = SkillPackagePin(**first["pin"])
        _, proposed, _ = await self.review(archive(version="2.0.0"))
        proposed_pin = SkillPackagePin(**proposed["package"]["pin"])
        with self.assertRaisesRegex(SkillExchangeRejected, "withdrawn"):
            self.operator.install(UUID(proposed["review_id"]), proposed["archive_digest"], authorize=lambda: policy.add(proposed_pin))
        self.assertEqual(str(self.operator.installed.generation), old["generation"])

        _, current = await self.install_skill(archive(version="3.0.0"))
        rollback = self.operator.review_rollback(UUID(current["generation"]), authorize=lambda: None)
        with self.assertRaisesRegex(SkillExchangeRejected, "withdrawn"):
            self.operator.rollback(UUID(rollback["review_id"]), UUID(rollback["generation"]), authorize=lambda: policy.add(first_pin))
        self.assertEqual(str(self.operator.installed.generation), current["generation"])
        self.assertIsNone(self.operator.installed_catalog()["rollback"])

    async def test_marketplace_does_not_offer_rollback_to_an_unwithdrawn_pin_with_withdrawn_dependency(self):
        policy = set()
        self.operator = LocalSkillOperator(clock=lambda: self.now, withdrawals=SimpleNamespace(snapshot=lambda: frozenset(policy)))
        self.app = create_app(self.token, self.operator)
        parent, _ = await self.install_skill(archive("synthetic-parent"))
        first, _ = await self.install_skill(archive("synthetic-dependent", dependencies=(parent["pin"],)))
        _, receipt = await self.install_skill(archive("synthetic-dependent", version="2.0.0"))
        self.assertEqual(self.operator.installed_catalog()["rollback"], first["pin"])
        policy.add(SkillPackagePin(**parent["pin"]))
        self.assertIsNone(self.operator.installed_catalog()["rollback"])
        status, _, _ = await self.post("/v1/local-skills/rollback-review", json.dumps({"generation": receipt["generation"]}).encode())
        self.assertEqual(status, 410)

    async def test_pairing_expiry_during_the_final_withdrawal_read_prevents_installation(self):
        times = []

        def snapshot():
            if times:
                self.now = times.pop(0)
            return frozenset()

        self.operator = LocalSkillOperator(clock=lambda: self.now, withdrawals=SimpleNamespace(snapshot=snapshot))
        self.pair_operator(lifetime=10)
        endpoint = {"peer": "192.168.40.81", "host": b"192.168.40.12:8767", "scheme": "https"}
        _, preview, _ = await self.post("/v1/local-skills/review", archive(), media_type=b"application/zip", **endpoint)
        times.extend((self.now, self.now + 10))
        payload = {field: preview[field] for field in ("review_id", "archive_digest")}
        status, _, _ = await self.post("/v1/local-skills/install", json.dumps(payload).encode(), **endpoint)
        self.assertEqual(status, 403)
        self.assertEqual(self.operator.installed.pins, ())

    async def test_operator_restart_reopens_exact_installed_state_under_fresh_authority(self):
        first, second, unpublished = archive(), archive(version="2.0.0"), archive(version="3.0.0")
        old_package, _ = await self.install_skill(first)
        package, receipt = await self.install_skill(second)
        old_pin, pin = SkillPackagePin(**old_package["pin"]), SkillPackagePin(**package["pin"])
        _, preview, _ = await self.activation_review(package, receipt)
        _, lease, _ = await self.activation_command("activate", preview, "review_id")
        self.assertEqual((await self.review(unpublished))[0], 200)
        with TemporaryDirectory() as tmp:
            checkpoint_path = Path(tmp).resolve() / "installed.json"
            checkpoint = self.operator.save_installed_checkpoint(checkpoint_path)
            scope = UUID(checkpoint["scope"])
            self.assertEqual(checkpoint["rollback"], old_package["pin"])
            self.assertEqual(checkpoint["digest"], sha256(checkpoint_path.read_bytes()).hexdigest())
            self.assertNotIn(b"3.0.0", checkpoint_path.read_bytes())
            self.assertNotIn(lease["activation_id"].encode(), checkpoint_path.read_bytes())

            for changed in (
                {"expected_digest": "0" * 64}, {"scope": uuid4()},
                {"archives": {pin: second}}, {"archives": {old_pin: first, pin: unpublished}},
                {"rollback": pin},
            ):
                authorization = {"expected_digest": checkpoint["digest"], "scope": scope,
                                 "archives": {old_pin: first, pin: second}, "rollback": old_pin}
                with self.subTest(changed=tuple(changed)), self.assertRaises(SkillExchangeRejected):
                    LocalSkillOperator.reopen_installed(checkpoint_path, **(authorization | changed))

            self.operator = LocalSkillOperator.reopen_installed(
                checkpoint_path, expected_digest=checkpoint["digest"], scope=scope,
                archives={old_pin: first, pin: second}, rollback=old_pin, clock=lambda: self.now,
            )
            self.token = secrets.token_urlsafe()
            self.app = create_app(self.token, self.operator)
            catalog = self.operator.installed_catalog()
            self.assertEqual(catalog["packages"], [package])
            self.assertNotEqual(catalog["generation"], receipt["generation"])
            self.assertEqual(catalog["rollback"], old_package["pin"])
            self.assertEqual((await self.activation_command("activation-status", lease, "activation_id"))[0], 409)
            self.assertEqual((await self.activation_review(package, receipt))[0], 409)
            status, new_review, _ = await self.activation_review(package, catalog)
            self.assertEqual(status, 200)
            self.assertEqual((await self.activation_command("activate", new_review, "review_id"))[0], 200)
            _, rollback, _ = await self.post("/v1/local-skills/rollback-review", json.dumps({
                "generation": catalog["generation"],
            }).encode())
            restored_status, result, _ = await self.post("/v1/local-skills/rollback", json.dumps({
                "review_id": rollback["review_id"], "generation": catalog["generation"],
            }).encode())
            self.assertEqual(restored_status, 200)
            self.assertEqual(result["pins"], [old_package["pin"]])

    async def test_preview_requires_explicit_activation_and_status_does_not_extend_the_lease(self):
        package, receipt = await self.install_skill(archive())
        original = self.operator.installed
        status, preview, _ = await self.activation_review(package, receipt)
        self.assertEqual(status, 200)
        self.assertEqual(preview, {
            "review_id": preview["review_id"], "generation": receipt["generation"], "package": package,
            "action": "reply", "guidance": "Ask about the missing date.",
        })
        fabricated = {"activation_id": preview["review_id"], "generation": receipt["generation"]}
        self.assertEqual((await self.activation_command("activation-status", fabricated, "activation_id"))[0], 409)
        status, lease, _ = await self.activation_command("activate", preview, "review_id")
        self.assertEqual(status, 200)
        self.assertNotEqual(lease["activation_id"], preview["review_id"])
        self.assertEqual(lease, {
            "activation_id": lease["activation_id"], "generation": receipt["generation"], "pin": package["pin"],
            "action": "reply", "expires_in": 120,
        })
        self.assertEqual((await self.activation_command("activate", preview, "review_id"))[0], 409)
        self.assertEqual((await self.activation_review(package, receipt))[0], 200)
        self.now += 37
        status, refreshed, _ = await self.activation_command("activation-status", lease, "activation_id")
        self.assertEqual((status, refreshed), (200, lease | {"expires_in": 83}))
        self.assertEqual(
            (await self.activation_command("deactivate", lease, "activation_id"))[:2], (200, {"revoked": True}),
        )
        self.assertEqual((await self.activation_command("activation-status", lease, "activation_id"))[0], 409)
        self.assertEqual((await self.activation_command("deactivate", lease, "activation_id"))[0], 409)
        self.assertEqual(self.operator.installed, original)

    async def test_activation_body_accepts_only_an_exact_installed_pin_generation_and_supported_action(self):
        package, receipt = await self.install_skill(archive())
        path = "/v1/local-skills/activation-review"
        body = {"generation": receipt["generation"], "pin": package["pin"], "action": "reply"}
        for malformed in (
            body | {"chat": "synthetic forbidden context"},
            body | {"action": ["reply"]},
            body | {"action": "unknown"},
            body | {"generation": receipt["generation"].upper()},
            body | {"pin": body["pin"] | {"scope": "caller supplied"}},
            body | {"pin": body["pin"] | {"digest": "F" * 64}},
            body | {"pin": body["pin"] | {"version": "latest"}},
        ):
            with self.subTest(malformed=malformed):
                self.assertEqual((await self.post(path, json.dumps(malformed).encode()))[0], 400)
        for denied in (
            body | {"action": "understand"},
            body | {"generation": str(self.operator._scope)},
            body | {"pin": body["pin"] | {"digest": "f" * 64}},
        ):
            self.assertEqual((await self.post(path, json.dumps(denied).encode()))[0], 409)
        _, preview, _ = await self.activation_review(package, receipt)
        confirm = {"review_id": preview["review_id"], "generation": preview["generation"]}
        self.assertEqual((await self.post("/v1/local-skills/activate",
                                          json.dumps(confirm | {"messages": []}).encode()))[0], 400)
        denied = await self.post("/v1/local-skills/activate", json.dumps(confirm).encode(), token=secrets.token_urlsafe())
        self.assertEqual((denied[0], denied[2]), (401, 0))
        outcomes = await asyncio.gather(*(self.activation_command("activate", preview, "review_id") for _ in range(2)))
        self.assertEqual(sorted(result[0] for result in outcomes), [200, 409])

    async def test_preview_and_lease_cannot_cross_authenticated_operator_membership(self):
        package, receipt = await self.install_skill(archive())
        _, preview, _ = await self.activation_review(package, receipt)
        original_app, original_token = self.app, self.token
        self.token = secrets.token_urlsafe()
        self.app = create_app(self.token, self.operator)
        foreign_app, foreign_token = self.app, self.token
        self.assertEqual((await self.activation_command("activate", preview, "review_id"))[0], 409)
        self.app, self.token = original_app, original_token
        status, lease, _ = await self.activation_command("activate", preview, "review_id")
        self.assertEqual(status, 200)
        self.app, self.token = foreign_app, foreign_token
        self.assertEqual((await self.activation_command("deactivate", lease, "activation_id"))[0], 409)
        self.assertEqual((await self.activation_command("activation-status", lease, "activation_id"))[0], 409)
        self.app, self.token = original_app, original_token
        self.assertEqual((await self.activation_command("activation-status", lease, "activation_id"))[0], 200)

    async def test_activation_expiry_and_new_installed_generation_invalidate_old_authority(self):
        package, receipt = await self.install_skill(archive())
        _, preview, _ = await self.activation_review(package, receipt)
        self.now += 120
        self.assertEqual((await self.activation_command("activate", preview, "review_id"))[0], 409)
        self.now -= 1
        self.assertEqual((await self.activation_command("activate", preview, "review_id"))[0], 409)
        _, preview, _ = await self.activation_review(package, receipt)
        _, lease, _ = await self.activation_command("activate", preview, "review_id")
        self.now += 120
        self.assertEqual((await self.activation_command("activation-status", lease, "activation_id"))[0], 409)
        self.now -= 1
        self.assertEqual((await self.activation_command("activation-status", lease, "activation_id"))[0], 409)
        _, preview, _ = await self.activation_review(package, receipt)
        _, lease, _ = await self.activation_command("activate", preview, "review_id")
        setup, newer_receipt = await self.install_skill(archive())
        self.assertEqual(setup, package)
        self.assertNotEqual(newer_receipt["generation"], receipt["generation"])
        self.assertEqual((await self.activation_command("activation-status", lease, "activation_id"))[0], 409)

    async def test_activation_revalidates_the_dependency_permit_closure_before_using_the_lease(self):
        dependency, _ = await self.install_skill(archive("synthetic-dependency"))
        package, receipt = await self.install_skill(archive(
            "synthetic-dependent", dependencies=[dependency["pin"]],
        ))
        resolve = self.operator._registry.resolve_installed
        with patch.object(self.operator._registry, "resolve_installed", wraps=resolve) as checked:
            status, preview, _ = await self.activation_review(package, receipt)
            self.assertEqual(status, 200)
            _, permits = checked.call_args.args
            self.assertEqual({permit.pin.name for permit in permits}, {"synthetic-dependency", "synthetic-dependent"})
        status, lease, _ = await self.activation_command("activate", preview, "review_id")
        self.assertEqual(status, 200)
        permits_for = self.operator._activation_permits
        with patch.object(self.operator, "_activation_permits", side_effect=lambda *args: tuple(
            permit for permit in permits_for(*args) if permit.pin.name != "synthetic-dependency"
        )):
            self.assertEqual((await self.activation_command("activation-status", lease, "activation_id"))[0], 409)
        self.assertEqual((await self.activation_command("activation-status", lease, "activation_id"))[0], 409)

    async def test_activation_lease_is_clipped_to_the_pairing_and_cannot_reestablish_it(self):
        package, receipt = await self.install_skill(archive())
        self.pair_operator(lifetime=60)
        endpoint = {"peer": "192.168.40.81", "host": b"192.168.40.12:8767", "scheme": "https"}
        _, preview, _ = await self.activation_review(package, receipt, **endpoint)
        self.now += 10
        status, lease, _ = await self.activation_command("activate", preview, "review_id", **endpoint)
        self.assertEqual(status, 200)
        self.assertEqual(lease["expires_in"], 50)
        self.now += 50
        self.assertEqual((await self.activation_command("activation-status", lease, "activation_id", **endpoint))[0], 403)
        self.now -= 1
        self.assertEqual((await self.activation_command("activation-status", lease, "activation_id", **endpoint))[0], 403)

    async def test_activation_receipt_stays_within_lease_wire_bounds_for_a_fractional_clock(self):
        self.now = 55.216698528261176
        package, receipt = await self.install_skill(archive())
        _, preview, _ = await self.activation_review(package, receipt)
        status, lease, _ = await self.activation_command("activate", preview, "review_id")
        self.assertEqual(status, 200)
        self.assertLessEqual(lease["expires_in"], 120)
        self.now += 119.9
        status, final_second, _ = await self.activation_command("activation-status", lease, "activation_id")
        self.assertEqual((status, final_second["expires_in"]), (200, 1))
        self.now += 0.2
        self.assertEqual((await self.activation_command("activation-status", lease, "activation_id"))[0], 409)

    async def test_activation_confirm_cannot_publish_if_pairing_or_preview_expires_during_resolution(self):
        endpoint = {"peer": "192.168.40.81", "host": b"192.168.40.12:8767", "scheme": "https"}
        for lifetime, advance, denial in ((60, 60, 403), (900, 120, 409)):
            with self.subTest(lifetime=lifetime):
                self.setUp()
                package, receipt = await self.install_skill(archive())
                self.pair_operator(lifetime=lifetime)
                _, preview, _ = await self.activation_review(package, receipt, **endpoint)
                resolve = self.operator._registry.resolve_installed

                def resolve_at_expiry(*args, **kwargs):
                    checked = resolve(*args, **kwargs)
                    self.now += advance
                    return checked

                with patch.object(self.operator._registry, "resolve_installed", side_effect=resolve_at_expiry):
                    self.assertEqual((await self.activation_command("activate", preview, "review_id", **endpoint))[0],
                                     denial)
                self.now -= 1
                self.assertEqual((await self.activation_command("activate", preview, "review_id", **endpoint))[0],
                                 denial)

    async def update_skill(self, *, permissions=("selected_context",)):
        _, first, _ = await self.review(archive())
        self.assertEqual((await self.confirm(first))[0], 200)
        _, second, _ = await self.review(archive(version="2.0.0", permissions=permissions, capabilities=("understand",)))
        status, receipt, _ = await self.confirm(second)
        self.assertEqual(status, 200)
        return first, second, receipt

    async def test_catalog_and_explicit_rollback_keep_the_exact_preview_and_installed_generation(self):
        first, second, receipt = await self.update_skill()
        status, catalog, reads = await self.post("/v1/local-skills/installed", b"", method="GET")
        self.assertEqual((status, reads), (200, 0))
        self.assertEqual(catalog, {"generation": receipt["generation"], "packages": [second["package"]],
                                   "rollback": first["package"]["pin"]})
        old = self.operator.installed
        status, review, _ = await self.post("/v1/local-skills/rollback-review",
                                            json.dumps({"generation": receipt["generation"]}).encode())
        self.assertEqual(status, 200)
        self.assertEqual(review["current"], second["package"])
        self.assertEqual(review["previous"], first["package"])
        self.assertEqual(self.operator.installed, old)
        body = json.dumps({key: review[key] for key in ("review_id", "generation")}).encode()
        status, rolled_back, _ = await self.post("/v1/local-skills/rollback", body)
        self.assertEqual(status, 200)
        self.assertNotEqual(rolled_back["generation"], receipt["generation"])
        self.assertEqual(rolled_back["pins"], [first["package"]["pin"]])
        self.assertEqual((await self.post("/v1/local-skills/rollback", body))[0], 409)
        self.assertIsNone((await self.post("/v1/local-skills/installed", b"", method="GET"))[1]["rollback"])

        status, reviewed, _ = await self.review(archive(version="3.0.0"))
        self.assertEqual(status, 200)
        self.assertEqual(reviewed["previous_package"]["pin"], first["package"]["pin"])

    async def test_rolled_back_permissions_cannot_expand_and_denied_requests_do_not_read(self):
        _, _, receipt = await self.update_skill(permissions=())
        wrong_token = secrets.token_urlsafe()
        self.assertEqual((await self.post("/v1/local-skills/installed", b"", method="GET", token=wrong_token))[0], 401)
        status, catalog, _ = await self.post("/v1/local-skills/installed", b"", method="GET")
        self.assertEqual(status, 200)
        self.assertIsNone(catalog["rollback"])
        data = json.dumps({"generation": receipt["generation"]}).encode()
        self.assertEqual((await self.post("/v1/local-skills/rollback-review", data))[0], 409)
        denied = await self.post("/v1/local-skills/rollback-review", data, token=wrong_token)
        self.assertEqual((denied[0], denied[2]), (401, 0))
        self.assertEqual(str(self.operator.installed.generation), receipt["generation"])

    async def test_rollback_is_denied_if_expired_or_installation_supersedes_its_preview(self):
        _, _, receipt = await self.update_skill()
        data = json.dumps({"generation": receipt["generation"]}).encode()
        status, review, _ = await self.post("/v1/local-skills/rollback-review", data)
        self.assertEqual(status, 200)
        body = json.dumps({key: review[key] for key in ("review_id", "generation")}).encode()
        self.now += 120
        self.assertEqual((await self.post("/v1/local-skills/rollback", body))[0], 409)
        status, review, _ = await self.post("/v1/local-skills/rollback-review", data)
        self.assertEqual(status, 200)
        body = json.dumps({key: review[key] for key in ("review_id", "generation")}).encode()
        _, unrelated, _ = await self.review(archive("synthetic-unrelated"))
        self.assertEqual((await self.confirm(unrelated))[0], 200)
        self.assertEqual((await self.post("/v1/local-skills/rollback", body))[0], 409)
        self.assertEqual((await self.post("/v1/local-skills/rollback-review", data))[0], 409)

    async def test_rollback_does_not_publish_after_final_validation_crosses_review_deadline(self):
        _, _, receipt = await self.update_skill()
        self.pair_operator(lifetime=900)
        endpoint = {"peer": "192.168.40.81", "host": b"192.168.40.12:8767", "scheme": "https"}
        data = json.dumps({"generation": receipt["generation"]}).encode()
        status, review, _ = await self.post("/v1/local-skills/rollback-review", data, **endpoint)
        self.assertEqual(status, 200)
        original = self.operator.installed
        check = self.operator._registry._rollback_selection

        def validate_at_expiry(*args):
            result = check(*args)
            self.now += 120
            return result

        body = json.dumps({key: review[key] for key in ("review_id", "generation")}).encode()
        with patch.object(self.operator._registry, "_rollback_selection", side_effect=validate_at_expiry):
            status, _, _ = await self.post("/v1/local-skills/rollback", body, **endpoint)
        self.assertEqual(status, 409)
        self.assertEqual(self.operator.installed, original)

    async def test_rollback_preserves_other_installed_pins_and_ignores_unpublished_staging(self):
        _, other, _ = await self.review(archive("synthetic-other"))
        self.assertEqual((await self.confirm(other))[0], 200)
        first, _, receipt = await self.update_skill()
        _, staged, _ = await self.review(archive("synthetic-failed"))
        with patch.object(self.operator._registry, "review_installation",
                          side_effect=SkillExchangeRejected("synthetic rejection after staging")):
            self.assertEqual((await self.confirm(staged))[0], 409)
        status, review, _ = await self.post("/v1/local-skills/rollback-review",
                                            json.dumps({"generation": receipt["generation"]}).encode())
        self.assertEqual(status, 200)
        body = json.dumps({key: review[key] for key in ("review_id", "generation")}).encode()
        status, installed, _ = await self.post("/v1/local-skills/rollback", body)
        self.assertEqual(status, 200)
        self.assertCountEqual(installed["pins"], [first["package"]["pin"], other["package"]["pin"]])
        status, _, _ = await self.review(archive("synthetic-next"))
        self.assertEqual(status, 200)

    async def test_review_then_explicit_install_preserves_exact_file_and_generation(self):
        payload = archive()
        status, review, _ = await self.review(payload)
        self.assertEqual(status, 200)
        self.assertEqual(review["archive_digest"], sha256(payload).hexdigest())
        self.assertEqual(review["guidance"], "Ask about the missing date.")
        self.assertEqual(review["package"]["permissions"], ["selected_context"])
        self.assertIsNone(review["previous_version"])
        self.assertIsNone(review["previous_package"])
        self.assertEqual(self.operator.installed.pins, ())
        status, receipt, _ = await self.confirm(review)
        self.assertEqual(status, 200)
        self.assertEqual(receipt["pins"], [review["package"]["pin"]])
        self.assertEqual(receipt["generation"], str(self.operator.installed.generation))
        self.assertEqual((await self.confirm(review))[0], 409)

    async def test_denied_or_remote_upload_is_not_read(self):
        for kwargs in ({"token": secrets.token_urlsafe()}, {"peer": "192.0.2.20"},
                       {"host": b"operator.example.invalid"}):
            status, _, reads = await self.post("/v1/local-skills/review", b"not a zip", **kwargs)
            self.assertIn(status, (401, 403))
            self.assertEqual(reads, 0)

    async def test_paired_review_and_install_require_the_exact_https_host_peer_and_bearer(self):
        self.pair_operator()
        endpoint = {"peer": "192.168.40.81", "host": b"192.168.40.12:8767", "scheme": "https"}
        payload = archive()
        for changes in ({"token": secrets.token_urlsafe()}, {"peer": "192.168.40.82"},
                        {"host": b"192.168.40.12"}, {"host": b"192.168.40.12:8768"}, {"scheme": "http"}):
            status, _, reads = await self.post("/v1/local-skills/review", payload,
                                               media_type=b"application/zip", **(endpoint | changes))
            self.assertIn(status, (401, 403))
            self.assertEqual(reads, 0)
        status, review, _ = await self.post("/v1/local-skills/review", payload, media_type=b"application/zip", **endpoint)
        self.assertEqual(status, 200)
        self.assertEqual(review["archive_digest"], sha256(payload).hexdigest())
        self.assertEqual(self.operator.installed.pins, ())
        body = json.dumps({key: review[key] for key in ("review_id", "archive_digest")}).encode()
        status, receipt, _ = await self.post("/v1/local-skills/install", body, **endpoint)
        self.assertEqual(status, 200)
        self.assertEqual(receipt["pins"], [review["package"]["pin"]])
        self.assertEqual((await self.post("/v1/local-skills/install", body, **endpoint))[0], 409)

    async def test_pairing_expiring_during_body_read_never_installs_or_revives(self):
        self.pair_operator(lifetime=60)
        endpoint = {"peer": "192.168.40.81", "host": b"192.168.40.12:8767", "scheme": "https"}
        status, review, _ = await self.post("/v1/local-skills/review", archive(),
                                            media_type=b"application/zip", **endpoint)
        self.assertEqual(status, 200)
        body = json.dumps({key: review[key] for key in ("review_id", "archive_digest")}).encode()

        def expire_during_read():
            self.now = 180

        status, _, reads = await self.post("/v1/local-skills/install", body, when_read=expire_during_read, **endpoint)
        self.assertEqual((status, reads), (403, 1))
        self.now = 130
        status, _, reads = await self.post("/v1/local-skills/install", body, **endpoint)
        self.assertEqual((status, reads), (403, 0))
        self.assertEqual(self.operator.installed.pins, ())

    async def test_pairing_or_review_expiring_during_validation_preserves_installed_generation(self):
        endpoint = {"peer": "192.168.40.81", "host": b"192.168.40.12:8767", "scheme": "https"}
        for lifetime, expiry, denial in ((60, 180, 403), (900, 240, 409)):
            with self.subTest(lifetime=lifetime):
                self.now = 120
                self.operator = LocalSkillOperator(clock=lambda: self.now)
                self.pair_operator(lifetime=lifetime)
                status, review, _ = await self.post("/v1/local-skills/review", archive(),
                                                    media_type=b"application/zip", **endpoint)
                self.assertEqual(status, 200)
                original = self.operator.installed
                validate = self.operator._registry._reviewed_installation

                def validate_at_expiry(*args, **kwargs):
                    checked = validate(*args, **kwargs)
                    self.now = expiry
                    return checked

                body = json.dumps({key: review[key] for key in ("review_id", "archive_digest")}).encode()
                with patch.object(self.operator._registry, "_reviewed_installation", side_effect=validate_at_expiry):
                    status, _, _ = await self.post("/v1/local-skills/install", body, **endpoint)
                self.assertEqual(status, denial)
                self.assertEqual(self.operator.installed, original)

    def pair_operator(self, lifetime=120, *, marketplace=None, market_reports=None):
        from services.runtime.local_skill_operator import PrivateSkillPairing

        pairing = PrivateSkillPairing(IPv4Address("192.168.40.12"), 8767, IPv4Address("192.168.40.81"),
                                      self.now, self.now + lifetime)
        self.app = create_app(self.token, self.operator, pairing=pairing, clock=lambda: self.now,
                              marketplace=marketplace, market_reports=market_reports)

    async def test_new_review_expiry_and_wrong_digest_cannot_install(self):
        _, first, _ = await self.review(archive())
        _, second, _ = await self.review(archive("synthetic-other"))
        self.assertEqual((await self.confirm(first))[0], 409)
        self.assertEqual((await self.confirm(second, archive_digest="f" * 64))[0], 409)
        self.now += 121
        self.assertEqual((await self.confirm(second))[0], 409)
        self.now -= 120
        self.assertEqual((await self.confirm(second))[0], 409)
        self.assertEqual(self.operator.installed.pins, ())

    async def test_only_one_confirmation_can_consume_a_review(self):
        _, review, _ = await self.review(archive())
        replies = await asyncio.gather(self.confirm(review), self.confirm(review))
        self.assertEqual(sorted(reply[0] for reply in replies), [200, 409])

    async def test_oversized_and_non_archive_requests_are_rejected(self):
        self.assertEqual((await self.review(b"x" * 135_169))[0], 429)
        self.assertEqual((await self.post("/v1/local-skills/review", archive()))[0], 400)
        self.assertEqual(self.operator.installed.pins, ())

    async def test_review_rejects_unsafe_permissions_without_changing_installed_version(self):
        _, first, _ = await self.review(archive())
        self.assertEqual((await self.confirm(first))[0], 200)
        original = self.operator.installed
        self.assertEqual((await self.review(archive(version="2.0.0", permissions=("personal_preferences",))))[0], 400)
        self.assertEqual((await self.review(b"not a zip"))[0], 400)
        self.assertEqual(self.operator.installed, original)
        _, update, _ = await self.review(archive(version="2.0.0"))
        self.assertEqual(update["previous_version"], "1.0.0")
        self.assertEqual(self.operator.installed, original)
        self.assertEqual((await self.confirm(update))[0], 200)
        self.assertEqual(self.operator.installed.pins[0].version, "2.0.0")

    async def test_update_preview_identifies_the_exact_installed_permissions_and_capabilities(self):
        _, first, _ = await self.review(archive())
        self.assertEqual((await self.confirm(first))[0], 200)
        installed = self.operator.installed
        status, update, _ = await self.review(archive(version="2.0.0", permissions=(), capabilities=("understand",)))
        self.assertEqual(status, 200)
        self.assertEqual(update["previous_version"], "1.0.0")
        self.assertEqual(update["previous_package"], {
            "pin": first["package"]["pin"], "permissions": ["selected_context"], "capabilities": ["reply"],
        })
        self.assertEqual(update["package"]["permissions"], [])
        self.assertEqual(update["package"]["capabilities"], ["understand"])
        self.assertEqual(self.operator.installed, installed)
        self.assertEqual((await self.confirm(update))[0], 200)
        self.assertNotEqual(self.operator.installed.generation, installed.generation)
        self.assertEqual((await self.review(archive(version="3.0.0")))[0], 400)

    async def test_install_rejects_an_update_if_the_installed_generation_changes_after_preview(self):
        _, first, _ = await self.review(archive())
        self.assertEqual((await self.confirm(first))[0], 200)
        _, update, _ = await self.review(archive(version="2.0.0"))
        original = self.operator.installed
        self.operator._registry.uninstall(original.generation, scope=self.operator._scope)
        self.assertEqual((await self.confirm(update))[:2], (409, {"error": "review_stale"}))
        self.assertEqual(self.operator.installed.pins, ())

    async def test_review_compares_installed_metadata_after_a_staged_install_failure(self):
        _, first, _ = await self.review(archive())
        self.assertEqual((await self.confirm(first))[0], 200)
        installed = self.operator.installed
        _, second, _ = await self.review(archive(version="2.0.0", permissions=(), capabilities=("review",)))
        with patch.object(self.operator._registry, "review_installation",
                          side_effect=SkillExchangeRejected("synthetic rejection after staging")):
            self.assertEqual((await self.confirm(second))[:2], (409, {"error": "installation_rejected"}))
        self.assertEqual(self.operator.installed, installed)
        status, third, _ = await self.review(archive(version="3.0.0", permissions=(), capabilities=("understand",)))
        self.assertEqual(status, 200)
        self.assertEqual(third["previous_package"], {
            "pin": first["package"]["pin"], "permissions": ["selected_context"], "capabilities": ["reply"],
        })
        self.assertEqual((await self.confirm(third))[0], 200)
        self.assertEqual(self.operator.installed.pins[0].version, "3.0.0")


class LocalSkillCheckpointCommandTests(unittest.TestCase):
    def test_marketplace_cli_refuses_to_serve_a_catalog_without_a_private_withdrawal_ledger(self):
        from services.runtime.local_skill_operator import main

        bundle = archive()
        pin = LocalSkillOperator().review(bundle)["package"]["pin"]
        with TemporaryDirectory() as tmp:
            archive_path = Path(tmp).resolve() / "fixture.zip"
            archive_path.write_bytes(bundle)
            argv = ["local_skill_operator", "--marketplace-revision", pin["name"], pin["version"], pin["digest"], str(archive_path)]
            env = {"REPLYKIT_SKILL_OPERATOR_PORT": "8767", "REPLYKIT_SKILL_OPERATOR_TOKEN": secrets.token_urlsafe()}
            with (patch("sys.argv", argv), patch.dict(os.environ, env), patch("uvicorn.Server.run") as run,
                  patch("sys.stderr"), self.assertRaises(SystemExit) as refusal):
                main()
        self.assertEqual(refusal.exception.code, 2)
        run.assert_not_called()

    def test_graceful_sigterm_saves_the_checkpoint_and_its_receipt(self):
        with TemporaryDirectory() as tmp, socket.socket() as reservation:
            checkpoint_path = Path(tmp).resolve() / "installed.json"
            reservation.bind(("127.0.0.1", 0))
            port = reservation.getsockname()[1]
            reservation.close()
            token = secrets.token_urlsafe()
            env = os.environ | {"REPLYKIT_SKILL_OPERATOR_PORT": str(port), "REPLYKIT_SKILL_OPERATOR_TOKEN": token}
            with subprocess.Popen(
                (sys.executable, "-m", "services.runtime.local_skill_operator", "--save-installed-checkpoint", str(checkpoint_path)),
                env=env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
            ) as server:
                try:
                    deadline = monotonic() + 15
                    while monotonic() < deadline:
                        self.assertIsNone(server.poll(), "operator exited before accepting requests")
                        connection = http.client.HTTPConnection("127.0.0.1", port, timeout=0.5)
                        try:
                            connection.request("GET", "/v1/local-skills/installed", headers={"Authorization": f"Bearer {token}"})
                            if connection.getresponse().status == 200:
                                break
                        except OSError:
                            sleep(0.05)
                        finally:
                            connection.close()
                    else:
                        self.fail("operator did not start")
                    server.terminate()
                    stdout, _ = server.communicate(timeout=12)
                finally:
                    if server.poll() is None:
                        server.kill()
                        server.wait()

            receipt = json.loads(stdout)
            self.assertEqual(receipt["digest"], sha256(checkpoint_path.read_bytes()).hexdigest())
            reopened = LocalSkillOperator.reopen_installed(
                checkpoint_path, expected_digest=receipt["digest"], scope=UUID(receipt["scope"]), archives={},
            )
            self.assertEqual(reopened.installed.pins, ())


class PrivatePairingFileTests(unittest.TestCase):
    def test_file_is_exclusive_private_and_describes_only_the_paired_operator(self):
        from services.runtime.local_skill_operator import PrivateSkillPairing, _write_pairing

        pairing = PrivateSkillPairing(IPv4Address("192.168.40.12"), 8767, IPv4Address("192.168.40.81"), 20, 920)
        issued = datetime(2026, 12, 11, 10, tzinfo=timezone.utc)
        with TemporaryDirectory() as directory:
            path = Path(directory, "pairing.json")
            _write_pairing(path, pairing, token="synthetic", leaf="leaf", authority="ca", issued_at=issued)
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
            self.assertEqual(json.loads(path.read_bytes()), {
                "origin": "https://192.168.40.12:8767", "token": "synthetic",
                "certificate": "leaf", "certificateAuthority": "ca",
                "issuedAt": "2026-12-11T10:00:00Z", "expiresAt": "2026-12-11T10:15:00Z",
            })
            with self.assertRaises(FileExistsError):
                _write_pairing(path, pairing, token="other", leaf="leaf", authority="ca", issued_at=issued)
            alias = path.with_name("alias.json")
            alias.symlink_to(path)
            with self.assertRaises(FileExistsError):
                _write_pairing(alias, pairing, token="other", leaf="leaf", authority="ca", issued_at=issued)

    def test_private_pairing_rejects_other_networks_and_invalid_lifetimes(self):
        from services.runtime.local_skill_operator import PrivateSkillPairing

        local = IPv4Address("192.168.40.12")
        for host, peer, port, expires in (
            (IPv4Address("127.0.0.1"), local, 8767, 100),
            (local, IPv4Address("203.0.113.81"), 8767, 100),
            (local, local, 0, 100), (local, local, 8767, 921), (local, local, 8767, 20),
        ):
            with self.assertRaises(ValueError):
                PrivateSkillPairing(host, port, peer, 20, expires)
