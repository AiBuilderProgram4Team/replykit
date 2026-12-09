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
from zipfile import ZipFile

from services.runtime import skill_checkpoint
from services.runtime.skill_checkpoint import (
    ForkRevisionGrant, LocalRevisionGrant, reopen_checkpoint, write_checkpoint,
)
from services.runtime.skill_exchange import ImportPermit, SharePermit, SkillExchangeRejected, SkillQuarantine
from services.runtime.skill_package import SkillPackageRejected, verify_skill_package, verify_skill_package_bytes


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
