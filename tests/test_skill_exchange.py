import json
import os
import stat
import unittest
from concurrent.futures import ThreadPoolExecutor
from dataclasses import replace
from hashlib import sha256
from io import BytesIO
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import Barrier
from unittest.mock import patch
from uuid import uuid4
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

from services.runtime import skill_checkpoint, skill_exchange
from services.runtime.skill_checkpoint import (
    ArchiveRevisionGrant, ForkRevisionGrant, LocalRevisionGrant, reopen_checkpoint, write_checkpoint,
)
from services.runtime.skill_exchange import ImportPermit, SharePermit, SkillExchangeRejected, SkillQuarantine
from services.runtime.skill_package import SkillPackageRejected, verify_skill_package, verify_skill_package_bytes


def skill_zip(entries, **options):
    buffer = BytesIO()
    with ZipFile(buffer, "w") as archive:
        for name, data in entries:
            entry = ZipInfo(name) if isinstance(name, str) else name
            archive.writestr(entry, data, **options)
    return buffer.getvalue()


class SkillExchangeTests(unittest.TestCase):
    def setUp(self):
        workspace = TemporaryDirectory()
        self.addCleanup(workspace.cleanup)
        self.root = Path(workspace.name)
        self.scope = uuid4()
        self.other_scope = uuid4()
        self.exchange = SkillQuarantine(self.scope)
        self.permissions = frozenset({"selected_context"})

    def make_package(self, name="synthetic-reply", version="1.0.0", *,
                     body="Compare two synthetic replies.", permissions=None, dependencies=(), files=None,
                     source="https://example.invalid/SYNTHETIC_PRIVATE_ORIGIN", revision="a" * 40, license="MIT"):
        selected_permissions = self.permissions if permissions is None else permissions
        folder = self.root / str(uuid4()) / name
        folder.mkdir(parents=True)
        documents = {
            "SKILL.md": (
                f"---\nname: {name}\ndescription: A synthetic reply fixture.\nlicense: {license}\n"
                f"metadata:\n  version: '{version}'\n  private: SYNTHETIC_PRIVATE_HEADER\n---\n{body}\n"
            ).encode(),
            **(files or {}),
        }
        for filename, contents in documents.items():
            (folder / filename).write_bytes(contents)
        (folder / "manifest.yaml").write_text(json.dumps({
            "format": "replykit-skill/v1",
            "name": name,
            "version": version,
            "runtime": "replykit-runtime/v1",
            "permissions": sorted(selected_permissions),
            "context_requirements": ["selected_context"],
            "capabilities": ["reply"],
            "dependencies": [
                {"name": pin.name, "version": pin.version, "digest": pin.digest}
                for pin in dependencies
            ],
            "provenance": {
                "source": source,
                "revision": revision,
                "license": license,
            },
            "integrity": {filename: sha256(contents).hexdigest() for filename, contents in documents.items()},
        }), encoding="utf-8")
        return folder

    def permit(self, folder, *, permissions=None, known_dependencies=None):
        ceiling = self.permissions if permissions is None else permissions
        verified = verify_skill_package(folder, allowed_permissions=ceiling, known_dependencies=known_dependencies)
        return ImportPermit(self.scope, verified.pin, ceiling)

    def stage(self, folder, **options):
        permit = self.permit(folder, **options)
        return self.exchange.stage_local(folder, permit), permit

    def test_quarantine_requires_correct_scope_and_exact_package_pin(self):
        folder = self.make_package()
        permit = self.permit(folder)
        updated = self.make_package(body="Changed synthetic instructions.")

        with self.assertRaises(SkillExchangeRejected):
            self.exchange.stage_local(folder, replace(permit, scope=self.other_scope))
        with self.assertRaises(SkillExchangeRejected):
            self.exchange.stage_local(updated, permit)
        self.assertIsNone(self.exchange.current("synthetic-reply", scope=self.scope))

        staged = self.exchange.stage_local(folder, permit)
        self.assertEqual(staged.package.pin, permit.pin)
        self.assertEqual(self.exchange.stage_local(folder, permit), staged)
        with self.assertRaises(SkillExchangeRejected):
            self.exchange.current("synthetic-reply", scope=self.other_scope)

    def test_failed_update_preserves_current_revision_and_prevents_version_reuse(self):
        first, first_permit = self.stage(self.make_package())
        second, _ = self.stage(self.make_package(version="2.0.0"))
        self.assertEqual(self.exchange.restore(first_permit), first)

        incompatible = self.make_package(version="2.0.0", body="Different bytes for known version.")
        with self.assertRaises(SkillExchangeRejected):
            self.stage(incompatible)
        expanded = self.permissions | {"scoped_memory"}
        with self.assertRaises(SkillExchangeRejected):
            self.stage(self.make_package(version="3.0.0", permissions=expanded), permissions=expanded)
        self.assertEqual(self.exchange.current("synthetic-reply", scope=self.scope), first)
        self.assertNotEqual(first.package.pin, second.package.pin)

    def test_rollback_never_implicitly_reexpands_permissions(self):
        broad = self.permissions | {"scoped_memory"}
        _, first_permit = self.stage(self.make_package(permissions=broad), permissions=broad)
        restricted, _ = self.stage(self.make_package(version="2.0.0"))
        with self.assertRaises(SkillExchangeRejected):
            self.exchange.restore(first_permit)
        self.assertEqual(self.exchange.current("synthetic-reply", scope=self.scope), restricted)

    def test_dependency_revision_change_cannot_break_selected_graph(self):
        base, _ = self.stage(self.make_package("synthetic-rules"))
        dependent, _ = self.stage(
            self.make_package(dependencies=[base.package.pin]),
            known_dependencies={"synthetic-rules": base.package},
        )
        changed = self.make_package("synthetic-rules", version="2.0.0")
        with self.assertRaises(SkillExchangeRejected):
            self.stage(changed)
        self.assertEqual(self.exchange.current("synthetic-rules", scope=self.scope), base)
        self.assertEqual(self.exchange.current("synthetic-reply", scope=self.scope), dependent)

    def test_installation_review_orders_exact_dependency_pins_and_contains_only_metadata(self):
        foundations, foundation_permit = self.stage(self.make_package("z-foundations"))
        reply, reply_permit = self.stage(
            self.make_package("a-reply", dependencies=[foundations.package.pin]),
            known_dependencies={"z-foundations": foundations.package},
        )
        permits = (reply_permit, foundation_permit)

        review = self.exchange.review_installation(permits, scope=self.scope)

        self.assertEqual(tuple(entry.pin for entry in review.entries), (foundations.package.pin, reply.package.pin))
        self.assertEqual(review.entries[1].dependencies, (foundations.package.pin,))
        self.assertEqual(review.entries[1].permissions, self.permissions)
        self.assertEqual(review.entries[1].capabilities, {"reply"})
        self.assertEqual(review.entries[1].context_requirements, {"selected_context"})
        self.assertEqual(review.entries[1].license, "MIT")
        self.assertEqual(review.entries[1].source, reply.package.source)
        self.assertFalse(hasattr(review.entries[1], "documents"))
        self.assertEqual(review, self.exchange.review_installation(tuple(reversed(permits)), scope=self.scope))
        self.exchange.validate_installation_review(review, permits, scope=self.scope)
        self.assertEqual(self.exchange.current("a-reply", scope=self.scope), reply)

    def test_installation_review_rejects_stale_or_inexact_scope_and_authority(self):
        folder = self.make_package()
        original, original_permit = self.stage(folder)
        reply, reply_permit = self.stage(self.make_package(version="2.0.0"))
        _, other_permit = self.stage(self.make_package("synthetic-unrelated"))
        permits = (reply_permit, other_permit)
        review = self.exchange.review_installation(permits, scope=self.scope)

        for invalid in (
            (original_permit, other_permit),
            (reply_permit, reply_permit),
            (reply_permit,),
            (replace(reply_permit, scope=self.other_scope), other_permit),
            (replace(reply_permit, permission_ceiling=frozenset()), other_permit),
            (replace(reply_permit, permission_ceiling=["selected_context"]), other_permit),
            (replace(reply_permit, pin=replace(reply_permit.pin, name=[])), other_permit),
        ):
            with self.assertRaises(SkillExchangeRejected):
                self.exchange.review_installation(invalid, scope=self.scope)
            with self.assertRaises(SkillExchangeRejected):
                self.exchange.validate_installation_review(review, invalid, scope=self.scope)
        with self.assertRaises(SkillExchangeRejected):
            self.exchange.validate_installation_review(review, permits, scope=self.other_scope)

        self.assertEqual(self.exchange.current(reply.package.pin.name, scope=self.scope), reply)
        self.assertNotEqual(original.package.pin, reply.package.pin)

    def test_installation_review_cannot_be_tampered_with_replayed_or_reopened(self):
        folder = self.make_package()
        _, permit = self.stage(folder)
        review = self.exchange.review_installation((permit,), scope=self.scope)
        entry, = review.entries
        altered = replace(review, entries=(replace(entry, source_revision="b" * 40),))
        with self.assertRaises(SkillExchangeRejected):
            self.exchange.validate_installation_review(altered, (permit,), scope=self.scope)

        checkpoint = self.root.resolve() / "installation-review.json"
        digest = write_checkpoint(checkpoint, self.exchange, scope=self.scope)
        reopened = reopen_checkpoint(checkpoint, expected_digest=digest, scope=self.scope, grants={
            permit.pin: LocalRevisionGrant(permit, folder)
        })
        with self.assertRaises(SkillExchangeRejected):
            reopened.validate_installation_review(review, (permit,), scope=self.scope)

        self.exchange.deselect(permit.pin, scope=self.scope)
        self.exchange.restore(permit)
        with self.assertRaises(SkillExchangeRejected):
            self.exchange.validate_installation_review(review, (permit,), scope=self.scope)
        fresh = self.exchange.review_installation((permit,), scope=self.scope)
        self.assertEqual(fresh.entries, review.entries)
        self.exchange.validate_installation_review(fresh, (permit,), scope=self.scope)

    def test_installation_review_rejects_builtin_task_or_identity_shadowing(self):
        for name in ("reply", "reply-strategy", "understand", "review", "firewall"):
            with self.subTest(name=name):
                quarantine = SkillQuarantine(self.scope)
                folder = self.make_package(name)
                permit = self.permit(folder)
                staged = quarantine.stage_local(folder, permit)
                with self.assertRaisesRegex(SkillExchangeRejected, "built-in"):
                    quarantine.review_installation((permit,), scope=self.scope)
                self.assertEqual(quarantine.current(name, scope=self.scope), staged)

    def test_installation_requires_explicit_current_approval_once(self):
        source = self.make_package()
        package, permit = self.stage(source)
        permits = (permit,)
        review = self.exchange.review_installation(permits, scope=self.scope)
        with self.assertRaises(SkillExchangeRejected):
            self.exchange.resolve_installed(permit.pin, permits, scope=self.scope)
        with self.assertRaises(SkillExchangeRejected):
            self.exchange.install(review, permits, scope=self.scope)

        approval = skill_exchange.SkillInstallationApproval(self.scope, review.review_id)
        approved = frozenset({approval})
        altered = replace(review, entries=(replace(review.entries[0], license="Synthetic changed license"),))
        for proposed, grants, scope, authority in (
            (altered, permits, self.scope, approved),
            (review, permits, self.other_scope, approved),
            (review, permits, self.scope, frozenset({replace(approval, scope=self.other_scope)})),
            (review, (replace(permit, permission_ceiling=frozenset()),), self.scope, approved),
        ):
            with self.assertRaises(SkillExchangeRejected):
                self.exchange.install(proposed, grants, scope=scope, trusted_approvals=authority)

        (source / "SKILL.md").write_text("Synthetic change after review.", encoding="utf-8")
        installed = self.exchange.install(review, permits, scope=self.scope, trusted_approvals=approved)
        self.assertEqual(installed.pins, (permit.pin,))
        self.assertEqual(self.exchange.resolve_installed(permit.pin, permits, scope=self.scope), package.package)
        for _ in range(2):
            with self.assertRaises(SkillExchangeRejected):
                self.exchange.install(review, permits, scope=self.scope, trusted_approvals=approved)
        fresh = self.exchange.review_installation(permits, scope=self.scope)
        with self.assertRaises(SkillExchangeRejected):
            self.exchange.install(fresh, permits, scope=self.scope, trusted_approvals=approved)
        self.assertEqual(self.exchange.installed(scope=self.scope), installed)

    def test_resolving_a_skill_revalidates_the_installed_dependency_closure(self):
        base, base_permit = self.stage(self.make_package("synthetic-foundation"))
        _, independent = self.stage(self.make_package("synthetic-unrelated"))
        reply, reply_permit = self.stage(
            self.make_package(dependencies=[base.package.pin]),
            known_dependencies={base.package.pin.name: base.package},
        )
        grants = (reply_permit, independent, base_permit)
        review = self.exchange.review_installation(grants, scope=self.scope)
        approved = frozenset({skill_exchange.SkillInstallationApproval(self.scope, review.review_id)})
        installed = self.exchange.install(review, grants, scope=self.scope, trusted_approvals=approved)
        self.assertEqual(self.exchange.resolve_installed(reply_permit.pin, (base_permit, reply_permit), scope=self.scope),
                         reply.package)
        for invalid in (
            (reply_permit,),
            (reply_permit, reply_permit),
            (base_permit, independent),
            (replace(base_permit, scope=self.other_scope), reply_permit),
            (replace(base_permit, permission_ceiling=frozenset()), reply_permit),
            (replace(base_permit, pin=replace(base_permit.pin, digest="b" * 64)), reply_permit),
        ):
            with self.assertRaises(SkillExchangeRejected):
                self.exchange.resolve_installed(reply_permit.pin, invalid, scope=self.scope)

        update, update_permit = self.stage(
            self.make_package(version="2.0.0", dependencies=[base.package.pin]),
            known_dependencies={base.package.pin.name: base.package},
        )
        replacement = self.exchange.review_installation((update_permit, independent, base_permit), scope=self.scope)
        with self.assertRaises(SkillExchangeRejected):
            self.exchange.install(replacement, grants, scope=self.scope, trusted_approvals=approved)
        with self.assertRaises(SkillExchangeRejected):
            self.exchange.resolve_installed(update.package.pin, (base_permit, update_permit), scope=self.scope)
        self.assertEqual(self.exchange.installed(scope=self.scope), installed)
        self.assertEqual(self.exchange.resolve_installed(reply_permit.pin, (base_permit, reply_permit), scope=self.scope),
                         reply.package)

    def test_uninstall_and_checkpoint_reopen_require_fresh_approval(self):
        source = self.make_package()
        _, permit = self.stage(source)
        permits = (permit,)
        review = self.exchange.review_installation(permits, scope=self.scope)
        approval = frozenset({skill_exchange.SkillInstallationApproval(self.scope, review.review_id)})
        installed = self.exchange.install(review, permits, scope=self.scope, trusted_approvals=approval)
        pending = self.exchange.review_installation(permits, scope=self.scope)
        pending_approval = frozenset({skill_exchange.SkillInstallationApproval(self.scope, pending.review_id)})

        path = self.root.resolve() / "installed-skill.json"
        digest = write_checkpoint(path, self.exchange, scope=self.scope)
        reopened = reopen_checkpoint(path, expected_digest=digest, scope=self.scope,
                                     grants={permit.pin: LocalRevisionGrant(permit, source)})
        self.assertEqual(reopened.installed(scope=self.scope).pins, ())
        with self.assertRaises(SkillExchangeRejected):
            reopened.install(pending, permits, scope=self.scope, trusted_approvals=pending_approval)

        with self.assertRaises(SkillExchangeRejected):
            self.exchange.uninstall(installed.generation, scope=self.other_scope)
        with self.assertRaises(SkillExchangeRejected):
            self.exchange.uninstall(uuid4(), scope=self.scope)
        self.exchange.uninstall(installed.generation, scope=self.scope)
        with self.assertRaises(SkillExchangeRejected):
            self.exchange.resolve_installed(permit.pin, permits, scope=self.scope)
        with self.assertRaises(SkillExchangeRejected):
            self.exchange.install(pending, permits, scope=self.scope, trusted_approvals=pending_approval)
        fresh = self.exchange.review_installation(permits, scope=self.scope)
        authority = frozenset({skill_exchange.SkillInstallationApproval(self.scope, fresh.review_id)})
        restored = self.exchange.install(fresh, permits, scope=self.scope, trusted_approvals=authority)
        self.assertEqual(restored.pins, (permit.pin,))
        self.assertNotEqual(restored.generation, installed.generation)
        with self.assertRaises(SkillExchangeRejected):
            self.exchange.resolve_installed(permit.pin, permits, scope=self.scope,
                                            expected_generation=installed.generation)
        self.assertEqual(self.exchange.resolve_installed(permit.pin, permits, scope=self.scope,
                                                          expected_generation=restored.generation).pin, permit.pin)

    def test_update_and_rollback_publish_only_newly_approved_revisions(self):
        original, original_permit = self.stage(self.make_package())
        original_review = self.exchange.review_installation((original_permit,), scope=self.scope)
        original_approval = frozenset({skill_exchange.SkillInstallationApproval(self.scope, original_review.review_id)})
        self.exchange.install(original_review, (original_permit,), scope=self.scope, trusted_approvals=original_approval)
        _, update_permit = self.stage(self.make_package(version="2.0.0"))
        update_review = self.exchange.review_installation((update_permit,), scope=self.scope)
        update_approval = frozenset({skill_exchange.SkillInstallationApproval(self.scope, update_review.review_id)})
        self.exchange.install(update_review, (update_permit,), scope=self.scope, trusted_approvals=update_approval)

        self.exchange.restore(original_permit)
        self.assertEqual(self.exchange.installed(scope=self.scope).pins, (update_permit.pin,))
        restored_review = self.exchange.review_installation((original_permit,), scope=self.scope)
        with self.assertRaises(SkillExchangeRejected):
            self.exchange.install(original_review, (original_permit,), scope=self.scope,
                                  trusted_approvals=original_approval)
        restored_approval = frozenset({skill_exchange.SkillInstallationApproval(self.scope, restored_review.review_id)})
        self.exchange.install(restored_review, (original_permit,), scope=self.scope, trusted_approvals=restored_approval)
        self.assertEqual(self.exchange.resolve_installed(original_permit.pin, (original_permit,), scope=self.scope),
                         original.package)
        with self.assertRaises(SkillExchangeRejected):
            self.exchange.resolve_installed(update_permit.pin, (update_permit,), scope=self.scope)

    def test_two_concurrent_installs_can_consume_one_approval_only_once(self):
        _, permit = self.stage(self.make_package())
        permits = (permit,)
        review = self.exchange.review_installation(permits, scope=self.scope)
        approval = frozenset({skill_exchange.SkillInstallationApproval(self.scope, review.review_id)})
        barrier = Barrier(2)

        def attempt():
            barrier.wait(timeout=5)
            try:
                return self.exchange.install(review, permits, scope=self.scope, trusted_approvals=approval)
            except SkillExchangeRejected:
                return None

        with ThreadPoolExecutor(max_workers=2) as pool:
            outcomes = tuple(pool.map(lambda _: attempt(), range(2)))
        self.assertEqual([outcome for outcome in outcomes if outcome is not None],
                         [self.exchange.installed(scope=self.scope)])

    def test_deselection_preserves_dependency_edges_and_reopens_unselected_history(self):
        original_path = self.make_package("synthetic-rules")
        original, original_permit = self.stage(original_path)
        base_path = self.make_package("synthetic-rules", version="2.0.0")
        base, base_permit = self.stage(base_path)
        dependent_path = self.make_package(dependencies=[base.package.pin])
        dependent, dependent_permit = self.stage(
            dependent_path, known_dependencies={"synthetic-rules": base.package},
        )
        pending = self.exchange.prepare_share(base_permit, name="synthetic-share", version="1.0.0")
        for pin, scope in (
            (base_permit.pin, self.other_scope),
            (original_permit.pin, self.scope),
            (base_permit.pin, self.scope),
        ):
            with self.assertRaises(SkillExchangeRejected):
                self.exchange.deselect(pin, scope=scope)
        self.assertEqual(self.exchange.current(base_permit.pin.name, scope=self.scope), base)
        self.assertEqual(self.exchange.current(dependent_permit.pin.name, scope=self.scope), dependent)
        self.assertTrue(self.exchange.review_share(pending, scope=self.scope))

        self.exchange.deselect(dependent_permit.pin, scope=self.scope)
        with self.assertRaises(SkillExchangeRejected):
            self.exchange.review_share(pending, scope=self.scope)
        fresh = self.exchange.prepare_share(base_permit, name="synthetic-share", version="1.0.0")
        self.exchange.deselect(dependent_permit.pin, scope=self.scope)
        self.assertTrue(self.exchange.review_share(fresh, scope=self.scope))
        self.exchange.deselect(base_permit.pin, scope=self.scope)
        self.assertIsNone(self.exchange.current(base_permit.pin.name, scope=self.scope))

        grants = {
            original_permit.pin: LocalRevisionGrant(original_permit, original_path),
            base_permit.pin: LocalRevisionGrant(base_permit, base_path),
            dependent_permit.pin: LocalRevisionGrant(dependent_permit, dependent_path),
        }
        checkpoint = self.root.resolve() / "deselected.json"
        digest = write_checkpoint(checkpoint, self.exchange, scope=self.scope)
        record = json.loads(checkpoint.read_bytes())
        self.assertEqual(record["format"], "replykit-skill-quarantine/v3")
        self.assertEqual(record["selected"], [])
        older = self.root.resolve() / "mislabeled-v2.json"
        older.write_text(json.dumps({**record, "format": "replykit-skill-quarantine/v2"}))
        older.chmod(0o600)
        with self.assertRaises(SkillExchangeRejected):
            reopen_checkpoint(older, expected_digest=sha256(older.read_bytes()).hexdigest(),
                              scope=self.scope, grants=grants)
        reopened = reopen_checkpoint(checkpoint, expected_digest=digest, scope=self.scope, grants=grants)
        self.assertIsNone(reopened.current(base_permit.pin.name, scope=self.scope))
        self.assertIsNone(reopened.current(dependent_permit.pin.name, scope=self.scope))
        with self.assertRaises(SkillExchangeRejected):
            reopened.restore(dependent_permit)
        self.assertEqual(reopened.restore(original_permit), original)
        with self.assertRaises(SkillExchangeRejected):
            reopened.restore(dependent_permit)
        self.assertEqual(reopened.restore(base_permit), base)
        self.assertEqual(reopened.restore(dependent_permit), dependent)
        selected = self.root.resolve() / "reselections.json"
        write_checkpoint(selected, reopened, scope=self.scope)
        self.assertEqual(json.loads(selected.read_bytes())["format"], "replykit-skill-quarantine/v2")

    def test_deselected_identity_cannot_be_reused_or_restore_broader_permissions(self):
        broad = self.permissions | {"scoped_memory"}
        broad_path = self.make_package(permissions=broad)
        narrow_path = self.make_package(version="2.0.0")
        source_path = self.make_package("synthetic-other")
        _, broad_permit = self.stage(broad_path, permissions=broad)
        narrow, narrow_permit = self.stage(narrow_path)
        _, source_permit = self.stage(source_path)
        self.exchange.deselect(narrow_permit.pin, scope=self.scope)

        with self.assertRaises(SkillExchangeRejected):
            self.exchange.restore(broad_permit)
        with self.assertRaises(SkillExchangeRejected):
            self.stage(self.make_package(version="3.0.0", permissions=broad), permissions=broad)
        with self.assertRaises(SkillExchangeRejected):
            self.exchange.fork(source_permit, name=narrow_permit.pin.name, version="3.0.0")
        with self.assertRaises(SkillExchangeRejected):
            self.exchange.prepare_share(source_permit, name=narrow_permit.pin.name, version="3.0.0")
        self.assertIsNone(self.exchange.current(narrow_permit.pin.name, scope=self.scope))
        checkpoint = self.root.resolve() / "restricted.json"
        digest = write_checkpoint(checkpoint, self.exchange, scope=self.scope)
        reopened = reopen_checkpoint(checkpoint, expected_digest=digest, scope=self.scope, grants={
            broad_permit.pin: LocalRevisionGrant(broad_permit, broad_path),
            narrow_permit.pin: LocalRevisionGrant(narrow_permit, narrow_path),
            source_permit.pin: LocalRevisionGrant(source_permit, source_path),
        })
        with self.assertRaises(SkillExchangeRejected):
            reopened.restore(broad_permit)
        self.assertEqual(reopened.restore(narrow_permit), narrow)

    def test_fork_keeps_parent_pin_license_and_documents_immutable(self):
        folder = self.make_package()
        parent, permit = self.stage(folder)
        original = (folder / "SKILL.md").read_bytes()
        for invalid in ("../escape", parent.package.pin.name):
            with self.subTest(invalid=invalid), self.assertRaises(SkillExchangeRejected):
                self.exchange.fork(permit, name=invalid, version="1.0.0")

        fork = self.exchange.fork(permit, name="synthetic-fork", version="1.0.0")
        self.assertEqual(fork.parent, parent.package.pin)
        self.assertEqual(fork.package.source_revision, parent.package.pin.digest)
        self.assertEqual(fork.package.license, parent.package.license)
        self.assertNotEqual(fork.package.pin, parent.package.pin)
        self.assertEqual((folder / "SKILL.md").read_bytes(), original)
        self.assertEqual(self.exchange.current(parent.package.pin.name, scope=self.scope), parent)

    def test_share_strips_private_documents_and_metadata_then_requires_exact_review(self):
        original, permit = self.stage(self.make_package(files={
            "examples.jsonl": b'{"id":"synthetic-case","input":"SYNTHETIC_PRIVATE_CHAT","expected":"SYNTHETIC_OUTPUT"}\n',
            "tests.jsonl": b'{"id":"synthetic-test","input":"SYNTHETIC_PRIVATE_TEST","expected":"SYNTHETIC_RESULT"}\n',
            "CHANGELOG.md": b"SYNTHETIC_PRIVATE_LOG",
        }))
        prepared = self.exchange.prepare_share(permit, name="synthetic-shared", version="1.0.0")
        approval = SharePermit(self.scope, original.package.pin, prepared.digest, prepared.review_id)
        self.assertFalse(hasattr(prepared, "archive"))
        with self.assertRaises(SkillExchangeRejected):
            self.exchange.review_share(prepared, scope=self.other_scope)
        review = dict(self.exchange.review_share(prepared, scope=self.scope))
        self.assertEqual(set(review), {"SKILL.md", "manifest.yaml"})
        self.assertNotIn(b"SYNTHETIC_PRIVATE_", b"".join(review.values()))
        for wrong in (
            replace(approval, scope=self.other_scope),
            replace(approval, archive_digest="0" * 64),
            replace(approval, source_pin=replace(original.package.pin, digest="0" * 64)),
        ):
            with self.subTest(approval=wrong), self.assertRaises(SkillExchangeRejected):
                self.exchange.export(prepared, wrong)

        archive = self.exchange.export(prepared, approval)
        self.assertEqual(sha256(archive).hexdigest(), prepared.digest)
        with self.assertRaises(SkillExchangeRejected):
            self.exchange.export(prepared, approval)
        self.assertEqual(self.exchange.prepare_share(permit, name="synthetic-shared", version="1.0.0").digest,
                         prepared.digest)
        self.assertNotIn(b"SYNTHETIC_PRIVATE_", archive)
        with ZipFile(BytesIO(archive)) as package:
            self.assertEqual(set(package.namelist()), {"synthetic-shared/SKILL.md", "synthetic-shared/manifest.yaml"})
            package.extractall(self.root)
        shared = verify_skill_package(self.root / "synthetic-shared")
        self.assertEqual(shared.pin, prepared.package_pin)
        self.assertEqual(shared.source_revision, original.package.pin.digest)

        self.exchange.prepare_share(permit, name="different-synthetic-share", version="1.0.0")
        with self.assertRaises(SkillExchangeRejected):
            self.exchange.export(prepared, approval)

    def test_private_permissions_are_not_carried_into_shared_packages(self):
        private = self.permissions | {"personal_preferences"}
        _, permit = self.stage(self.make_package(permissions=private), permissions=private)
        with self.assertRaises(SkillExchangeRejected):
            self.exchange.prepare_share(permit, name="synthetic-shared", version="1.0.0")

    def test_reviewed_share_round_trips_to_a_recipient_without_extraction(self):
        original, permit = self.stage(self.make_package())
        prepared = self.exchange.prepare_share(permit, name="synthetic-share", version="1.0.0")
        approval = SharePermit(self.scope, original.package.pin, prepared.digest, prepared.review_id)
        archive = self.exchange.export(prepared, approval)
        recipient = SkillQuarantine(self.other_scope)
        receive = ImportPermit(self.other_scope, prepared.package_pin, self.permissions)
        with patch.object(ZipFile, "extract", side_effect=AssertionError("archive was extracted")), \
             patch.object(ZipFile, "extractall", side_effect=AssertionError("archive was extracted")):
            with self.assertRaises(SkillExchangeRejected):
                recipient.stage_archive(archive, replace(receive, scope=self.scope))
            with self.assertRaises(SkillExchangeRejected):
                recipient.stage_archive(archive, replace(receive, permission_ceiling=frozenset()))
            with self.assertRaises(SkillExchangeRejected):
                recipient.stage_archive(archive, replace(receive, pin=replace(receive.pin, digest="0" * 64)))
            staged = recipient.stage_archive(archive, receive)

        self.assertEqual(staged.package.pin, prepared.package_pin)
        self.assertEqual(staged.package.source_revision, original.package.pin.digest)
        self.assertEqual(staged.package.license, original.package.license)
        self.assertEqual(recipient.current(receive.pin.name, scope=self.other_scope), staged)
        self.assertIsNone(staged.git_commit)

    def test_checkpoint_revalidates_the_recipient_archive_without_extraction(self):
        original_path = self.make_package(body="SYNTHETIC_ARCHIVE_BODY")
        original, permit = self.stage(original_path)
        prepared = self.exchange.prepare_share(permit, name="synthetic-share", version="1.0.0")
        archive = self.exchange.export(
            prepared, SharePermit(self.scope, original.package.pin, prepared.digest, prepared.review_id)
        )
        receive = ImportPermit(self.scope, prepared.package_pin, self.permissions)
        imported = self.exchange.stage_archive(archive, receive)
        path = self.root.resolve() / "quarantine.json"
        digest = write_checkpoint(path, self.exchange, scope=self.scope)
        self.assertNotIn("SYNTHETIC_ARCHIVE_BODY", path.read_text())
        grants = {
            original.package.pin: LocalRevisionGrant(permit, original_path),
            imported.package.pin: ArchiveRevisionGrant(receive, archive),
        }
        self.assertNotIn("SYNTHETIC_ARCHIVE_BODY", repr(grants))
        reopened = reopen_checkpoint(path, expected_digest=digest, scope=self.scope, grants=grants)
        self.assertEqual(reopened.current(receive.pin.name, scope=self.scope), imported)
        grants[imported.package.pin] = ArchiveRevisionGrant(receive, archive[:-1])
        with self.assertRaises(SkillExchangeRejected):
            reopen_checkpoint(path, expected_digest=digest, scope=self.scope, grants=grants)

    def test_checkpoint_requires_first_acquisition_kind_for_identical_artifacts(self):
        folder = self.make_package()
        permit = self.permit(folder)
        documents = [(permit.pin.name + "/" + file.name, file.read_bytes()) for file in sorted(folder.iterdir())]
        data = skill_zip(documents)
        directory_grant = LocalRevisionGrant(permit, folder)
        archive_grant = ArchiveRevisionGrant(permit, data)
        for first in ("archive", "local"):
            with self.subTest(first=first):
                quarantine = SkillQuarantine(self.scope)
                if first == "archive":
                    staged = quarantine.stage_archive(data, permit)
                    self.assertIs(quarantine.stage_local(folder, permit), staged)
                    original, other = archive_grant, directory_grant
                else:
                    staged = quarantine.stage_local(folder, permit)
                    self.assertIs(quarantine.stage_archive(data, permit), staged)
                    original, other = directory_grant, archive_grant
                path = self.root.resolve() / f"{first}.json"
                digest = write_checkpoint(path, quarantine, scope=self.scope)
                stored = json.loads(path.read_bytes())
                self.assertEqual(stored["format"], "replykit-skill-quarantine/v2")
                self.assertEqual(stored["revisions"][0]["acquisition"], first)
                restored = reopen_checkpoint(path, expected_digest=digest, scope=self.scope,
                                             grants={permit.pin: original})
                self.assertEqual(restored.current(permit.pin.name, scope=self.scope), staged)
                with self.assertRaises(SkillExchangeRejected):
                    reopen_checkpoint(path, expected_digest=digest, scope=self.scope, grants={permit.pin: other})

    def test_malformed_archive_offset_raises_domain_error_without_changing_selection(self):
        folder = self.make_package()
        original, permit = self.stage(folder)
        docs = [(permit.pin.name + "/" + file.name, file.read_bytes()) for file in sorted(folder.iterdir())]
        data = bytearray(skill_zip(docs))
        central_directory_offset = data.rindex(b"PK\x05\x06") + 16
        offset = int.from_bytes(data[central_directory_offset:central_directory_offset + 4], "little")
        data[central_directory_offset:central_directory_offset + 4] = (offset + 16).to_bytes(4, "little")

        with self.assertRaises(SkillExchangeRejected):
            self.exchange.stage_archive(bytes(data), permit)
        self.assertIs(self.exchange.current(permit.pin.name, scope=self.scope), original)

    def test_legacy_checkpoint_recovers_derived_fork_and_locally_updated_fork(self):
        folder = self.make_package()
        parent, parent_permit = self.stage(folder)
        fork = self.exchange.fork(parent_permit, name="synthetic-fork", version="1.0.0")
        fork_permit = ImportPermit(self.scope, fork.package.pin, self.permissions)
        changed = self.make_package(
            name=fork.package.pin.name, version="2.0.0", body="Synthetic change to fork.",
            source=fork.package.source, revision=parent.package.pin.digest, license=fork.package.license,
        )
        updated, update_permit = self.stage(changed)
        self.assertEqual(updated.parent, parent.package.pin)
        path = self.root.resolve() / "legacy.json"
        write_checkpoint(path, self.exchange, scope=self.scope)
        record = json.loads(path.read_bytes())
        record["format"] = "replykit-skill-quarantine/v1"
        for entry in record["revisions"]:
            del entry["acquisition"]
        data = json.dumps(record, separators=(",", ":"), sort_keys=True).encode("ascii")
        path.write_bytes(data)
        digest = sha256(data).hexdigest()
        grants = {
            parent.package.pin: LocalRevisionGrant(parent_permit, folder),
            fork.package.pin: ForkRevisionGrant(fork_permit, parent.package.pin),
            updated.package.pin: LocalRevisionGrant(update_permit, changed, parent.package.pin),
        }
        recovered = reopen_checkpoint(path, expected_digest=digest, scope=self.scope, grants=grants)
        self.assertEqual(recovered.current(fork.package.pin.name, scope=self.scope), updated)
        self.assertEqual(recovered.restore(fork_permit), fork)

        with self.assertRaises(SkillExchangeRejected):
            reopen_checkpoint(path, expected_digest=digest, scope=self.scope, grants={
                **grants, updated.package.pin: ForkRevisionGrant(update_permit, parent.package.pin),
            })

    def test_legacy_checkpoint_keeps_canonical_later_fork_version_local(self):
        folder = self.make_package()
        parent, parent_permit = self.stage(folder)
        first = self.exchange.fork(parent_permit, name="synthetic-fork", version="2.0.0")
        first_permit = replace(parent_permit, pin=first.package.pin)
        canonical, files = SkillQuarantine._derive(
            parent.package, "synthetic-fork", "10.0.0", shareable=False, known_dependencies={},
        )
        update = self.root / "synthetic-fork"
        update.mkdir()
        for name, contents in files.items():
            (update / name).write_bytes(contents)
        later, later_permit = self.stage(update)
        self.assertEqual(later.package, canonical)
        self.assertIs(self.exchange.stage_local(update, later_permit), later)

        path = self.root.resolve() / "legacy-canonical-update.json"
        write_checkpoint(path, self.exchange, scope=self.scope)
        record = json.loads(path.read_bytes())
        record["format"] = "replykit-skill-quarantine/v1"
        for entry in record["revisions"]:
            del entry["acquisition"]
        data = json.dumps(record, separators=(",", ":"), sort_keys=True).encode("ascii")
        path.write_bytes(data)
        digest = sha256(data).hexdigest()
        grants = {
            parent.package.pin: LocalRevisionGrant(parent_permit, folder),
            first.package.pin: ForkRevisionGrant(first_permit, parent.package.pin),
            later.package.pin: LocalRevisionGrant(later_permit, update, parent.package.pin),
        }
        recovered = reopen_checkpoint(path, expected_digest=digest, scope=self.scope, grants=grants)
        self.assertEqual(recovered.current(first.package.pin.name, scope=self.scope), later)
        self.assertEqual(recovered.restore(first_permit), first)
        with self.assertRaises(SkillExchangeRejected):
            reopen_checkpoint(path, expected_digest=digest, scope=self.scope, grants={
                **grants, later.package.pin: ForkRevisionGrant(later_permit, parent.package.pin),
            })

    def test_archive_import_fails_closed_on_unsupported_members_and_envelopes(self):
        package = self.make_package(body="SYNTHETIC_ARCHIVE_FIXTURE")
        staged, permit = self.stage(package)
        policy = self.exchange.prepare_share(permit, name="synthetic-share", version="1.0.0")
        prefix = permit.pin.name + "/"
        documents = [(prefix + file.name, file.read_bytes()) for file in sorted(package.iterdir())]
        canonical = skill_zip(documents)
        with self.assertWarnsRegex(UserWarning, "Duplicate name"):
            duplicate = skill_zip([*documents, documents[0]])
        symlink = ZipInfo(prefix + "LICENSE")
        symlink.external_attr = (stat.S_IFLNK | 0o600) << 16
        executable = ZipInfo(prefix + "LICENSE")
        executable.external_attr = (stat.S_IFREG | 0o755) << 16

        encrypted = bytearray(canonical)
        encrypted[6] |= 1
        encrypted[encrypted.index(b"PK\x01\x02") + 8] |= 1
        rejected = {
            "directory": skill_zip([*documents, (prefix, b"")]),
            "outside parent": skill_zip([*documents, ("../LICENSE", b"synthetic")]),
            "wrong package": skill_zip([*documents, ("another-package/LICENSE", b"synthetic")]),
            "nested path": skill_zip([*documents, (prefix + "../LICENSE", b"synthetic")]),
            "unknown filename": skill_zip([*documents, (prefix + "fixture.txt", b"synthetic")]),
            "symlink": skill_zip([*documents, (symlink, b"synthetic-target")]),
            "executable": skill_zip([*documents, (executable, b"synthetic-script")]),
            "duplicate": duplicate,
            "encrypted": bytes(encrypted),
            "compressed": skill_zip(documents, compress_type=ZIP_DEFLATED),
            "too many": skill_zip([*documents, *((f"extra-{n}", b"x") for n in range(8))]),
            "oversized document": skill_zip([*documents, (prefix + "LICENSE", b"x" * 16_385)]),
            "oversized archive": b"x" * 150_000,
            "missing manifest": skill_zip(documents[:1]),
            "invalid CRC": canonical.replace(b"SYNTHETIC_ARCHIVE_FIXTURE", b"MODIFIED_SYNTHETIC_BYTES!"),
            "truncated": canonical[:-1],
            "prefixed": b"synthetic envelope" + canonical,
            "appended": canonical + b"synthetic envelope",
        }
        for case, archive in rejected.items():
            with self.subTest(case=case), self.assertRaises(SkillExchangeRejected):
                self.exchange.stage_archive(archive, permit)
        self.assertEqual(self.exchange.current(permit.pin.name, scope=self.scope), staged)
        self.assertTrue(self.exchange.review_share(policy, scope=self.scope))
        self.assertIs(self.exchange.stage_archive(canonical, permit), staged)

    def test_archive_requires_exact_dependency_and_respects_previous_permissions(self):
        dependency_path = self.make_package("synthetic-rules")
        dependency, dependency_permit = self.stage(dependency_path)
        package_path = self.make_package(dependencies=(dependency.package.pin,))
        known = {dependency.package.pin.name: dependency.package}
        permit = self.permit(package_path, known_dependencies=known)
        documents = [(permit.pin.name + "/" + file.name, file.read_bytes()) for file in sorted(package_path.iterdir())]
        recipient = SkillQuarantine(self.scope)
        archive = skill_zip(documents)
        with self.assertRaises(SkillExchangeRejected):
            recipient.stage_archive(archive, permit)
        recipient.stage_local(dependency_path, dependency_permit)
        first = recipient.stage_archive(archive, permit)

        broad = self.permissions | {"scoped_memory"}
        update_path = self.make_package(version="2.0.0", permissions=broad, dependencies=(dependency.package.pin,))
        update = self.permit(update_path, permissions=broad, known_dependencies=known)
        changed = [(update.pin.name + "/" + file.name, file.read_bytes()) for file in sorted(update_path.iterdir())]
        with self.assertRaises(SkillExchangeRejected):
            recipient.stage_archive(skill_zip(changed), update)
        self.assertEqual(recipient.current(permit.pin.name, scope=self.scope), first)

    def test_review_approval_cannot_return_after_preparing_the_same_bytes_again(self):
        original, permit = self.stage(self.make_package())
        first = self.exchange.prepare_share(permit, name="synthetic-share-a", version="1.0.0")
        approval = SharePermit(self.scope, original.package.pin, first.digest, first.review_id)
        self.exchange.prepare_share(permit, name="synthetic-share-b", version="1.0.0")
        current = self.exchange.prepare_share(permit, name="synthetic-share-a", version="1.0.0")
        self.assertEqual(current.digest, first.digest)
        with self.assertRaises(SkillExchangeRejected):
            self.exchange.export(current, approval)
        self.exchange.cancel_share(scope=self.scope)
        with self.assertRaises(SkillExchangeRejected):
            self.exchange.review_share(current, scope=self.scope)

    def test_byte_verifier_keeps_path_verifier_integrity_and_file_limits(self):
        directory = self.make_package()
        documents = {path.name: path.read_bytes() for path in directory.iterdir()}
        expected = verify_skill_package(directory)
        self.assertEqual(verify_skill_package_bytes(directory.name, documents), expected)
        for bad in (
            {**documents, "SKILL.md": b"x" * 16_385},
            {**documents, "SKILL.md": bytearray(documents["SKILL.md"])},
            {**documents, "SKILL.md": documents["SKILL.md"] + b"tampered"},
            {**documents, "../unrelated": b"synthetic outside content"},
        ):
            with self.subTest(bad=tuple(bad)), self.assertRaises(SkillPackageRejected):
                verify_skill_package_bytes(directory.name, bad)

    def test_update_review_compares_exact_provenance_permissions_dependencies_and_file_hashes(self):
        first, first_permit = self.stage(self.make_package(files={"CHANGELOG.md": b"synthetic old entry"}))
        dependency, _ = self.stage(self.make_package("synthetic-rules"))
        first_share = self.exchange.prepare_share(first_permit, name="synthetic-share", version="1.0.0")
        expanded = self.permissions | {"scoped_memory"}
        candidate = self.make_package(
            version="2.0.0", body="SYNTHETIC_PRIVATE_PROSE", dependencies=[dependency.package.pin],
            files={"LICENSE": b"synthetic license text"}, permissions=expanded,
            source="https://example.invalid/SYNTHETIC_NEW_ORIGIN", revision="b" * 40, license="Apache-2.0",
        )
        permit = self.permit(candidate, permissions=expanded, known_dependencies={"synthetic-rules": dependency.package})

        review = self.exchange.review_local_update(candidate, permit)
        self.assertEqual(review.current.pin, first_permit.pin)
        self.assertEqual(review.proposed.pin, permit.pin)
        self.assertEqual(review.current.source, first.package.source)
        self.assertEqual(review.proposed.source, "https://example.invalid/SYNTHETIC_NEW_ORIGIN")
        self.assertEqual((review.current.license, review.proposed.license), ("MIT", "Apache-2.0"))
        self.assertEqual(review.proposed.source_revision, "b" * 40)
        self.assertEqual(review.proposed.permissions - review.current.permissions, {"scoped_memory"})
        self.assertEqual(review.proposed.dependencies, (dependency.package.pin,))
        changes = {item.name: (item.before, item.after) for item in review.changed_files}
        self.assertEqual(set(changes), {"manifest.yaml", "SKILL.md", "CHANGELOG.md", "LICENSE"})
        self.assertEqual(changes["manifest.yaml"], (first_permit.pin.digest, permit.pin.digest))
        self.assertEqual(changes["SKILL.md"][1], sha256((candidate / "SKILL.md").read_bytes()).hexdigest())
        self.assertIsNone(changes["LICENSE"][0])
        self.assertIsNone(changes["CHANGELOG.md"][1])
        self.assertNotIn("SYNTHETIC_PRIVATE", repr(review))
        self.assertNotIn("SYNTHETIC_NEW_ORIGIN", repr(review))
        self.assertEqual(self.exchange.current("synthetic-reply", scope=self.scope), first)
        self.assertTrue(self.exchange.review_share(first_share, scope=self.scope))
        with self.assertRaises(SkillExchangeRejected):
            self.exchange.stage_local(candidate, permit)

    def test_checkpoint_reopens_history_from_independent_grants_without_pending_share_or_private_bytes(self):
        first_path = self.make_package(body="SYNTHETIC_PRIVATE_PROMPT")
        first, first_permit = self.stage(first_path)
        second_path = self.make_package(version="2.0.0")
        second, second_permit = self.stage(second_path)
        prepared = self.exchange.prepare_share(second_permit, name="synthetic-share", version="1.0.0")
        share = SharePermit(self.scope, second.package.pin, prepared.digest, prepared.review_id)
        path = self.root.resolve() / "quarantine.json"
        digest = write_checkpoint(path, self.exchange, scope=self.scope)
        self.assertEqual(digest, sha256(path.read_bytes()).hexdigest())
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
        self.assertNotIn(b"SYNTHETIC_PRIVATE_", path.read_bytes())
        self.assertNotIn(str(prepared.review_id).encode(), path.read_bytes())
        grants = {
            first_permit.pin: LocalRevisionGrant(first_permit, first_path),
            second_permit.pin: LocalRevisionGrant(second_permit, second_path),
        }
        reopened = reopen_checkpoint(path, expected_digest=digest, scope=self.scope, grants=grants)
        self.assertEqual(reopened.current("synthetic-reply", scope=self.scope), second)
        self.assertEqual(reopened.restore(first_permit), first)
        with self.assertRaises(SkillExchangeRejected):
            reopened.export(prepared, share)

    def test_installed_checkpoint_excludes_unapproved_stages_and_review_authority(self):
        source = self.make_package(body="SYNTHETIC_PRIVATE_INSTALLED_GUIDANCE")
        _, approved = self.stage(source)
        review = self.exchange.review_installation((approved,), scope=self.scope)
        install_authority = frozenset({skill_exchange.SkillInstallationApproval(self.scope, review.review_id)})
        installed = self.exchange.install(review, (approved,), scope=self.scope, trusted_approvals=install_authority)

        proposed = self.make_package(version="2.0.0")
        _, pending = self.stage(proposed)
        pending_review = self.exchange.review_installation((pending,), scope=self.scope)
        pending_authority = frozenset({skill_exchange.SkillInstallationApproval(self.scope, pending_review.review_id)})

        def deny_publication():
            raise SkillExchangeRejected("synthetic expired installation authority")

        with self.assertRaises(SkillExchangeRejected):
            self.exchange.install(pending_review, (pending,), scope=self.scope, trusted_approvals=pending_authority,
                                  authorize_publication=deny_publication)
        self.assertEqual(self.exchange.installed(scope=self.scope), installed)
        path = self.root.resolve() / "installed.json"
        with self.assertRaises(SkillExchangeRejected):
            skill_checkpoint.write_installed_checkpoint(path, self.exchange, scope=self.other_scope)
        self.assertFalse(path.exists())

        digest = skill_checkpoint.write_installed_checkpoint(path, self.exchange, scope=self.scope)
        data = path.read_bytes()
        self.assertEqual(sha256(data).hexdigest(), digest)
        self.assertNotIn(pending.pin.digest.encode(), data)
        self.assertNotIn(str(pending_review.review_id).encode(), data)
        self.assertNotIn(b"SYNTHETIC_PRIVATE_", data)
        self.assertNotIn(str(installed.generation).encode(), data)
        grants = {approved.pin: LocalRevisionGrant(approved, source)}
        with self.assertRaises(SkillExchangeRejected):
            reopen_checkpoint(path, expected_digest=digest, scope=self.scope, grants=grants)
        with self.assertRaises(SkillExchangeRejected):
            skill_checkpoint.reopen_installed_checkpoint(path, expected_digest=digest, scope=self.scope, grants={})
        reopened = skill_checkpoint.reopen_installed_checkpoint(path, expected_digest=digest, scope=self.scope,
                                                               grants=grants)
        restored = reopened.installed(scope=self.scope)
        self.assertEqual(restored.pins, installed.pins)
        self.assertNotEqual(restored.generation, installed.generation)
        with self.assertRaises(SkillExchangeRejected):
            reopened.install(review, (approved,), scope=self.scope, trusted_approvals=install_authority)
        with self.assertRaises(SkillExchangeRejected):
            reopened.install(pending_review, (pending,), scope=self.scope, trusted_approvals=pending_authority)

        staged_path = self.root.resolve() / "quarantine.json"
        staged_digest = write_checkpoint(staged_path, self.exchange, scope=self.scope)
        grants[pending.pin] = LocalRevisionGrant(pending, proposed)
        with self.assertRaises(SkillExchangeRejected):
            skill_checkpoint.reopen_installed_checkpoint(staged_path, expected_digest=staged_digest,
                                                        scope=self.scope, grants=grants)

    def test_installed_checkpoint_reauthorizes_rollback_history_and_dependencies(self):
        broad = self.permissions | {"scoped_memory"}
        base_path = self.make_package("synthetic-base")
        base, base_permit = self.stage(base_path)
        old_path = self.make_package(permissions=broad, dependencies=(base.package.pin,))
        _, old = self.stage(old_path, permissions=broad, known_dependencies={base.package.pin.name: base.package})
        permits = (old, base_permit)
        review = self.exchange.review_installation(permits, scope=self.scope)
        authority = frozenset({skill_exchange.SkillInstallationApproval(self.scope, review.review_id)})
        self.exchange.install(review, permits, scope=self.scope, trusted_approvals=authority)

        current_path = self.make_package(version="2.0.0", dependencies=(base.package.pin,))
        _, current = self.stage(current_path, known_dependencies={base.package.pin.name: base.package})
        permits = (current, base_permit)
        review = self.exchange.review_installation(permits, scope=self.scope)
        authority = frozenset({skill_exchange.SkillInstallationApproval(self.scope, review.review_id)})
        self.exchange.install(review, permits, scope=self.scope, trusted_approvals=authority)

        path = self.root.resolve() / "installed.json"
        digest = skill_checkpoint.write_installed_checkpoint(path, self.exchange, scope=self.scope)
        grants = {
            base_permit.pin: LocalRevisionGrant(base_permit, base_path),
            old.pin: LocalRevisionGrant(old, old_path),
            current.pin: LocalRevisionGrant(current, current_path),
        }
        for denied in (grants | {old.pin: LocalRevisionGrant(replace(old, permission_ceiling=self.permissions), old_path)},
                       {old.pin: grants[old.pin], current.pin: grants[current.pin]}):
            with self.assertRaises(SkillExchangeRejected):
                skill_checkpoint.reopen_installed_checkpoint(path, expected_digest=digest, scope=self.scope,
                                                            grants=denied)
        reopened = skill_checkpoint.reopen_installed_checkpoint(path, expected_digest=digest, scope=self.scope,
                                                               grants=grants)
        installed = reopened.installed(scope=self.scope)
        self.assertEqual(installed.pins, (base_permit.pin, current.pin))
        with self.assertRaises(SkillExchangeRejected):
            reopened.validate_rollback_candidate(installed.generation, old, scope=self.scope)
        second = self.root.resolve() / "again.json"
        self.assertEqual(skill_checkpoint.write_installed_checkpoint(second, reopened, scope=self.scope), digest)

    def test_validating_a_rollback_candidate_does_not_change_the_current_review(self):
        old_path = self.make_package()
        _, old = self.stage(old_path)
        review = self.exchange.review_installation((old,), scope=self.scope)
        approval = frozenset({skill_exchange.SkillInstallationApproval(self.scope, review.review_id)})
        self.exchange.install(review, (old,), scope=self.scope, trusted_approvals=approval)
        new_path = self.make_package(version="2.0.0")
        _, new = self.stage(new_path)
        review = self.exchange.review_installation((new,), scope=self.scope)
        approval = frozenset({skill_exchange.SkillInstallationApproval(self.scope, review.review_id)})
        installed = self.exchange.install(review, (new,), scope=self.scope, trusted_approvals=approval)

        review = self.exchange.review_rollback(installed.generation, old, scope=self.scope)
        approval = frozenset({skill_exchange.SkillInstallationApproval(self.scope, review.review_id)})
        self.exchange.validate_rollback_candidate(installed.generation, old, scope=self.scope)
        self.assertEqual(self.exchange.installed(scope=self.scope), installed)
        rolled_back = self.exchange.rollback(review, old, scope=self.scope, trusted_approvals=approval)
        self.assertEqual(rolled_back.pins, (old.pin,))

        path = self.root.resolve() / "after-rollback.json"
        digest = skill_checkpoint.write_installed_checkpoint(path, self.exchange, scope=self.scope)
        reopened = skill_checkpoint.reopen_installed_checkpoint(
            path, expected_digest=digest, scope=self.scope,
            grants={old.pin: LocalRevisionGrant(old, old_path), new.pin: LocalRevisionGrant(new, new_path)},
        )
        restored = reopened.installed(scope=self.scope)
        self.assertEqual(restored.pins, (old.pin,))
        self.assertNotEqual(rolled_back.generation, restored.generation)

    def test_reopen_denies_tampering_wrong_scope_and_missing_or_modified_artifact(self):
        source = self.make_package()
        _, permit = self.stage(source)
        path = self.root.resolve() / "quarantine.json"
        digest = write_checkpoint(path, self.exchange, scope=self.scope)
        grants = {permit.pin: LocalRevisionGrant(permit, source)}

        with patch("services.runtime.skill_checkpoint.verify_skill_package", side_effect=AssertionError("early disk read")):
            with self.assertRaises(SkillExchangeRejected):
                reopen_checkpoint(path, expected_digest=digest, scope=self.other_scope, grants=grants)
            with self.assertRaises(SkillExchangeRejected):
                reopen_checkpoint(path, expected_digest=digest, scope=self.scope, grants={})

        original_bytes = path.read_bytes()
        path.write_bytes(original_bytes + b" ")
        with self.assertRaises(SkillExchangeRejected):
            reopen_checkpoint(path, expected_digest=digest, scope=self.scope, grants=grants)
        path.write_bytes(original_bytes[:-5])
        with self.assertRaises(SkillExchangeRejected):
            reopen_checkpoint(path, expected_digest=sha256(path.read_bytes()).hexdigest(), scope=self.scope, grants=grants)
        path.write_bytes(original_bytes)
        (source / "SKILL.md").write_bytes(b"SYNTHETIC_CHANGED_ARTIFACT")
        with self.assertRaises(SkillExchangeRejected):
            reopen_checkpoint(path, expected_digest=digest, scope=self.scope, grants=grants)

    def test_checkpoint_restores_fork_only_from_separately_approved_parent(self):
        source = self.make_package()
        _, parent = self.stage(source)
        fork = self.exchange.fork(parent, name="synthetic-fork", version="1.0.0")
        fork_permit = ImportPermit(self.scope, fork.package.pin, self.permissions)
        path = self.root.resolve() / "quarantine.json"
        digest = write_checkpoint(path, self.exchange, scope=self.scope)
        fork_grant = ForkRevisionGrant(fork_permit, parent.pin)
        with self.assertRaises(SkillExchangeRejected):
            reopen_checkpoint(path, expected_digest=digest, scope=self.scope, grants={fork_permit.pin: fork_grant})
        recovered = reopen_checkpoint(
            path, expected_digest=digest, scope=self.scope,
            grants={parent.pin: LocalRevisionGrant(parent, source), fork_permit.pin: fork_grant},
        )
        self.assertEqual(recovered.current("synthetic-fork", scope=self.scope), fork)

    def test_checkpoint_revalidates_historical_dependency_pins_and_preserves_rollback_guards(self):
        grants = {}

        def stage(folder, **options):
            selected, permit = self.stage(folder, **options)
            grants[permit.pin] = LocalRevisionGrant(permit, folder)
            return selected, permit

        base, base_permit = stage(self.make_package("synthetic-rules"))
        old, old_permit = stage(self.make_package(dependencies=(base.package.pin,)),
                                known_dependencies={base.package.pin.name: base.package})
        newer, _ = stage(self.make_package(version="2.0.0"))
        stage(self.make_package("synthetic-rules", version="2.0.0"))
        path = self.root.resolve() / "quarantine.json"
        digest = write_checkpoint(path, self.exchange, scope=self.scope)
        recovered = reopen_checkpoint(path, expected_digest=digest, scope=self.scope, grants=grants)
        self.assertEqual(recovered.current("synthetic-reply", scope=self.scope), newer)
        with self.assertRaises(SkillExchangeRejected):
            recovered.restore(old_permit)
        self.assertEqual(recovered.restore(base_permit), base)
        self.assertEqual(recovered.restore(old_permit), old)

    def test_checkpoint_denies_reopen_when_any_independent_permission_expires(self):
        broad = self.permissions | {"scoped_memory"}
        source = self.make_package(permissions=broad)
        _, original = self.stage(source, permissions=broad)
        latest = self.make_package(version="2.0.0")
        _, current = self.stage(latest)
        path = self.root.resolve() / "quarantine.json"
        digest = write_checkpoint(path, self.exchange, scope=self.scope)
        grants = {
            original.pin: LocalRevisionGrant(replace(original, permission_ceiling=self.permissions), source),
            current.pin: LocalRevisionGrant(current, latest),
        }
        with self.assertRaises(SkillExchangeRejected):
            reopen_checkpoint(path, expected_digest=digest, scope=self.scope, grants=grants)
        grants[original.pin] = LocalRevisionGrant(original, source)
        recovered = reopen_checkpoint(path, expected_digest=digest, scope=self.scope, grants=grants)
        with self.assertRaises(SkillExchangeRejected):
            recovered.restore(original)

    def test_concurrent_checkpoints_to_one_path_publish_only_one_complete_snapshot(self):
        path = self.root.resolve() / "quarantine.json"
        start = Barrier(2)

        def save():
            start.wait(timeout=5)
            try:
                return write_checkpoint(path, self.exchange, scope=self.scope)
            except SkillExchangeRejected:
                return None

        with ThreadPoolExecutor(max_workers=2) as pool:
            successful = [digest for digest in pool.map(lambda _: save(), range(2)) if digest is not None]
        self.assertEqual(successful, [sha256(path.read_bytes()).hexdigest()])
        self.assertEqual(list(path.parent.iterdir()), [path])
        reopen_checkpoint(path, expected_digest=successful[0], scope=self.scope, grants={})

    def test_checkpoint_publication_is_atomic_no_overwrite_and_fails_closed_for_links(self):
        path = self.root.resolve() / "quarantine.json"
        with patch("services.runtime.skill_checkpoint.os.fsync", side_effect=OSError("synthetic interrupted write")):
            with self.assertRaises(SkillExchangeRejected):
                write_checkpoint(path, self.exchange, scope=self.scope)
        self.assertFalse(path.exists())
        self.assertEqual(list(path.parent.iterdir()), [])

        digest = write_checkpoint(path, self.exchange, scope=self.scope)
        with self.assertRaises(SkillExchangeRejected):
            write_checkpoint(path, self.exchange, scope=self.scope)
        self.assertEqual(sha256(path.read_bytes()).hexdigest(), digest)
        symlink = path.with_name("alias.json")
        symlink.symlink_to(path)
        with self.assertRaises(SkillExchangeRejected):
            reopen_checkpoint(symlink, expected_digest=digest, scope=self.scope, grants={})

    def test_directory_sync_failure_reports_recoverable_published_checkpoint(self):
        path = self.root.resolve() / "quarantine.json"
        fsync = os.fsync

        def interrupt_directory_sync(fd):
            if stat.S_ISDIR(os.fstat(fd).st_mode):
                raise OSError("synthetic interruption after publication")
            fsync(fd)

        with patch("services.runtime.skill_checkpoint.os.fsync", side_effect=interrupt_directory_sync):
            with self.assertRaises(SkillExchangeRejected) as caught:
                write_checkpoint(path, self.exchange, scope=self.scope)

        self.assertIsInstance(caught.exception, skill_checkpoint.CheckpointDurabilityUncertain)
        digest = caught.exception.digest
        self.assertEqual(sha256(path.read_bytes()).hexdigest(), digest)
        self.assertEqual(list(path.parent.iterdir()), [path])
        reopen_checkpoint(path, expected_digest=digest, scope=self.scope, grants={})
        with self.assertRaises(SkillExchangeRejected):
            write_checkpoint(path, self.exchange, scope=self.scope)

    def test_checkpoint_publication_leaves_no_second_link_to_clean_up(self):
        path = self.root.resolve() / "quarantine.json"
        with patch("services.runtime.skill_checkpoint.os.unlink", side_effect=OSError("synthetic unlink failure")):
            digest = write_checkpoint(path, self.exchange, scope=self.scope)
        self.assertEqual(path.stat().st_nlink, 1)
        self.assertEqual(list(path.parent.iterdir()), [path])
        reopen_checkpoint(path, expected_digest=digest, scope=self.scope, grants={})

    def test_invalid_checkpoint_filename_never_creates_the_truncated_path(self):
        root = self.root.resolve()
        try:
            with self.assertRaises(SkillExchangeRejected):
                write_checkpoint(root / "checkpoint.json\0unreviewed", self.exchange, scope=self.scope)
        finally:
            self.assertEqual(list(root.iterdir()), [])

    def test_checkpoint_path_rejects_invalid_components_before_io_and_accepts_unicode(self):
        root = self.root.resolve()
        folder = root / "隔離區"
        folder.mkdir()
        valid = folder / "檢查點.json"
        digest = write_checkpoint(valid, self.exchange, scope=self.scope)
        reopen_checkpoint(valid, expected_digest=digest, scope=self.scope, grants={})
        for invalid in (root / "隔離區\0unreviewed" / valid.name, folder / (valid.name + "\0unreviewed")):
            with self.subTest(invalid=invalid):
                with patch("services.runtime.skill_checkpoint.os.open", side_effect=AssertionError("unexpected file I/O")):
                    with self.assertRaises(SkillExchangeRejected):
                        write_checkpoint(invalid, self.exchange, scope=self.scope)
                    with self.assertRaises(SkillExchangeRejected):
                        reopen_checkpoint(invalid, expected_digest=digest, scope=self.scope, grants={})
        self.assertEqual(list(folder.iterdir()), [valid])
