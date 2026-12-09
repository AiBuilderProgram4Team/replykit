import json
import unittest
from dataclasses import replace
from hashlib import sha256
from io import BytesIO
from pathlib import Path
from tempfile import TemporaryDirectory
from uuid import uuid4
from zipfile import ZipFile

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
                     body="Compare two synthetic replies.", permissions=None, dependencies=(), files=None):
        selected_permissions = self.permissions if permissions is None else permissions
        folder = self.root / str(uuid4()) / name
        folder.mkdir(parents=True)
        documents = {
            "SKILL.md": (
                f"---\nname: {name}\ndescription: A synthetic reply fixture.\nlicense: MIT\n"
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
                "source": "https://example.invalid/SYNTHETIC_PRIVATE_ORIGIN",
                "revision": "a" * 40,
                "license": "MIT",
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
