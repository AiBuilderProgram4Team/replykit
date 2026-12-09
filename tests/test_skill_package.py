import json
import os
from contextlib import suppress
from dataclasses import replace
from errno import EBADF
from hashlib import sha256
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from services.runtime.skill_package import SkillPackagePin, SkillPackageRejected, verify_skill_package


class SkillPackageTests(unittest.TestCase):
    def setUp(self):
        temporary = TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)
        self.root = self.directory / "synthetic-reply"

    def write_package(self, root=None, *, name=None, version="1.0.0", permissions=None,
                      dependencies=None, docs=None, mutate=None):
        root = self.root if root is None else root
        name = root.name if name is None else name
        documents = {
            "SKILL.md": (
                f"---\nname: {name}\ndescription: Helps compare synthetic replies.\n"
                "license: MIT\n---\nDescribe the tradeoff and let the user choose.\n"
            ).encode(),
            **(docs or {}),
        }
        root.mkdir(exist_ok=True)
        for filename, content in documents.items():
            (root / filename).write_bytes(content)
        manifest = {
            "format": "replykit-skill/v1",
            "name": name,
            "version": version,
            "runtime": "replykit-runtime/v1",
            "capabilities": ["reply"],
            "permissions": ["selected_context"] if permissions is None else permissions,
            "context_requirements": ["selected_context"],
            "dependencies": [] if dependencies is None else dependencies,
            "provenance": {
                "source": "https://example.invalid/synthetic/skill",
                "revision": "a" * 40,
                "license": "MIT",
            },
            "integrity": {filename: sha256(content).hexdigest() for filename, content in documents.items()},
        }
        if mutate is not None:
            mutate(manifest)
        (root / "manifest.yaml").write_text(json.dumps(manifest), encoding="utf-8")
        return manifest

    @staticmethod
    def dependency(package):
        return {"name": package.pin.name, "version": package.pin.version,
                "digest": package.pin.digest}

    def test_verified_snapshot_has_canonical_identity_and_never_grants_approval(self):
        manifest = self.write_package(docs={"CHANGELOG.md": b"# Synthetic fixture\n"})
        package = verify_skill_package(self.root)
        self.assertEqual(package.pin.name, "synthetic-reply")
        self.assertEqual(package.pin.version, "1.0.0")
        self.assertEqual(package.permissions, frozenset({"selected_context"}))
        self.assertEqual(package.capabilities, frozenset({"reply"}))
        self.assertFalse(hasattr(package, "approved"))
        self.assertFalse(hasattr(package, "execute"))
        self.assertTrue(dict(package.documents)["SKILL.md"].startswith(b"---\n"))
        self.assertNotIn("Describe the tradeoff", repr(package))

        (self.root / "manifest.yaml").write_text(json.dumps(manifest, sort_keys=True, indent=2))
        self.assertEqual(verify_skill_package(self.root).pin.digest, package.pin.digest)
        (self.root / "SKILL.md").write_text("Tampered", encoding="utf-8")
        with self.assertRaises(SkillPackageRejected):
            verify_skill_package(self.root)
        self.assertTrue(dict(package.documents)["SKILL.md"].startswith(b"---\n"))

    def test_rejects_unlisted_files_executable_known_files_and_unsafe_links(self):
        self.write_package()
        extra = self.root / "extra"
        external = self.directory / "outside.txt"
        external.write_bytes((self.root / "SKILL.md").read_bytes())
        extra.mkdir()
        with self.assertRaises(SkillPackageRejected):
            verify_skill_package(self.root)
        extra.rmdir()

        path = self.root / "SKILL.md"
        path.chmod(0o744)
        with self.assertRaises(SkillPackageRejected):
            verify_skill_package(self.root)
        path.unlink()
        path.symlink_to(external)
        with self.assertRaises(SkillPackageRejected):
            verify_skill_package(self.root)
        path.unlink()
        os.link(external, path)
        with self.assertRaises(SkillPackageRejected):
            verify_skill_package(self.root)
        path.unlink()
        self.write_package()

        other_directory = self.directory / "other"
        other_directory.mkdir()
        linked_root = other_directory / self.root.name
        linked_root.symlink_to(self.root, target_is_directory=True)
        with self.assertRaises(SkillPackageRejected):
            verify_skill_package(linked_root)

    def test_directory_named_as_document_is_rejected_without_wrapping_its_descriptor(self):
        self.write_package()
        document = self.root / "SKILL.md"
        document.unlink()
        document.mkdir()
        original_open = os.open
        original_fdopen = os.fdopen
        directories = []
        wrapped_directories = []

        def track_open(path, *args, **kwargs):
            descriptor = original_open(path, *args, **kwargs)
            if path == "SKILL.md":
                directories.append(descriptor)
            return descriptor

        def track_fdopen(descriptor, *args, **kwargs):
            if descriptor in directories:
                wrapped_directories.append(descriptor)
            return original_fdopen(descriptor, *args, **kwargs)

        try:
            with patch("services.runtime.skill_package.os.open", side_effect=track_open):
                with patch("services.runtime.skill_package.os.fdopen", side_effect=track_fdopen):
                    with self.assertRaises(SkillPackageRejected):
                        verify_skill_package(self.root)
            self.assertEqual(len(directories), 1)
            self.assertEqual(wrapped_directories, [])
            with self.assertRaises(OSError) as error:
                os.fstat(directories[0])
            self.assertEqual(error.exception.errno, EBADF)
        finally:
            for descriptor in directories:
                with suppress(OSError):
                    os.close(descriptor)

    def test_stream_creation_failure_still_closes_package_file(self):
        self.write_package()
        descriptors = []

        def reject_stream(descriptor, *args, **kwargs):
            descriptors.append(descriptor)
            raise OSError("synthetic stream creation failure")

        try:
            with patch("services.runtime.skill_package.os.fdopen", side_effect=reject_stream):
                with self.assertRaises(SkillPackageRejected):
                    verify_skill_package(self.root)
            self.assertEqual(len(descriptors), 1)
            with self.assertRaises(OSError) as error:
                os.fstat(descriptors[0])
            self.assertEqual(error.exception.errno, EBADF)
        finally:
            for descriptor in descriptors:
                with suppress(OSError):
                    os.close(descriptor)

    def test_rejects_incompatible_formats_uncatalogued_capabilities_and_implicit_context(self):
        for field, value in (
            ("runtime", "replykit-runtime/v2"),
            ("format", "replykit-skill/v2"),
            ("version", "01.2.3"),
            ("version", "1.0.0\n"),
            ("capabilities", ["automatic_send"]),
            ("capabilities", ["coach"]),
            ("context_requirements", ["scoped_memory"]),
            ("permissions", ["selected_context", "network"]),
            ("approved", True),
        ):
            with self.subTest(field=field, value=value):
                self.write_package(mutate=lambda manifest: manifest.update({field: value}))
                with self.assertRaises(SkillPackageRejected):
                    verify_skill_package(self.root)

    def test_requires_manifest_coverage_and_agent_skills_identity(self):
        for field in ("integrity", "capabilities", "provenance"):
            with self.subTest(field=field):
                self.write_package(mutate=lambda manifest: manifest.pop(field))
                with self.assertRaises(SkillPackageRejected):
                    verify_skill_package(self.root)
        self.write_package(name="mismatched-skill")
        with self.assertRaises(SkillPackageRejected):
            verify_skill_package(self.root)
        self.write_package(mutate=lambda manifest: manifest["integrity"].update({"../outside.txt": "a" * 64}))
        with self.assertRaises(SkillPackageRejected):
            verify_skill_package(self.root)
        self.write_package(docs={"SKILL.md": b"---\nname: synthetic-reply\ndescription: Sample\n"
                                            b"allowed-tools: Bash\n---\nSynthetic guidance.\n"})
        with self.assertRaises(SkillPackageRejected):
            verify_skill_package(self.root)

    def test_bounds_parsing_and_rejects_duplicate_keys(self):
        self.write_package()
        path = self.root / "manifest.yaml"
        path.write_text(path.read_text().replace("{", '{"name": "synthetic-reply",', 1))
        with self.assertRaises(SkillPackageRejected):
            verify_skill_package(self.root)
        self.write_package(docs={
            "SKILL.md": b"---\nname: synthetic-reply\ndescription: Sample\nmetadata:\n"
                        b"  label: &label Sample\n  copy: *label\n---\nSynthetic guidance.\n",
        })
        with self.assertRaises(SkillPackageRejected):
            verify_skill_package(self.root)
        self.write_package(docs={
            "SKILL.md": b"---\nname: synthetic-reply\ndescription: Sample\n---\n" + b"x" * 16_385,
        })
        with self.assertRaises(SkillPackageRejected):
            verify_skill_package(self.root)

    def test_approval_ceiling_and_update_cannot_grant_new_permissions(self):
        self.write_package()
        previous = verify_skill_package(self.root)
        approved_ceiling = frozenset({"selected_context", "scoped_memory"})
        self.write_package(version="1.1.0", permissions=["selected_context", "scoped_memory"])
        with self.assertRaises(SkillPackageRejected):
            verify_skill_package(self.root)
        preview = verify_skill_package(self.root, allowed_permissions=approved_ceiling)
        self.assertEqual(preview.permissions, approved_ceiling)
        with self.assertRaises(SkillPackageRejected):
            verify_skill_package(self.root, allowed_permissions=approved_ceiling, previous=previous)
        self.assertEqual(previous.permissions, frozenset({"selected_context"}))

    def test_changed_artifact_requires_a_new_version(self):
        self.write_package()
        first = verify_skill_package(self.root)
        self.assertEqual(verify_skill_package(self.root, previous=first), first)
        self.write_package(docs={"CHANGELOG.md": b"Changed the meaning of the synthetic fixture\n"})
        with self.assertRaises(SkillPackageRejected):
            verify_skill_package(self.root, previous=first)
        self.write_package(version="1.0.1", docs={"CHANGELOG.md": b"Changed the synthetic fixture\n"})
        self.assertEqual(verify_skill_package(self.root, previous=first).pin.version, "1.0.1")

    def test_dependency_requires_exact_pin_and_does_not_inherit_extra_permissions(self):
        parent = self.directory / "synthetic-parent"
        ceiling = frozenset({"selected_context", "scoped_memory"})
        self.write_package(root=parent, permissions=["selected_context", "scoped_memory"])
        dependency = verify_skill_package(parent, allowed_permissions=ceiling)
        pins = [self.dependency(dependency)]
        self.write_package(dependencies=pins)
        with self.assertRaises(SkillPackageRejected):
            verify_skill_package(self.root, allowed_permissions=ceiling,
                                 known_dependencies={dependency.pin.name: dependency})
        self.write_package(dependencies=pins, permissions=["selected_context", "scoped_memory"])
        with self.assertRaises(SkillPackageRejected):
            verify_skill_package(self.root, allowed_permissions=ceiling)
        known = {dependency.pin.name: dependency}
        accepted = verify_skill_package(self.root, allowed_permissions=ceiling, known_dependencies=known)
        self.assertEqual(accepted.dependencies, (dependency.pin,))

        wrong = replace(dependency, pin=replace(dependency.pin, digest="b" * 64))
        with self.assertRaises(SkillPackageRejected):
            verify_skill_package(self.root, allowed_permissions=ceiling,
                                 known_dependencies={wrong.pin.name: wrong})

    def test_rejects_dependency_cycles_and_duplicate_pins(self):
        other = self.directory / "other-synthetic"
        self.write_package(root=other)
        dependency = verify_skill_package(other)
        pin = self.dependency(dependency)
        self.write_package(dependencies=[pin, pin])
        with self.assertRaises(SkillPackageRejected):
            verify_skill_package(self.root, known_dependencies={dependency.pin.name: dependency})
        self.write_package(dependencies=[pin])
        cyclic = replace(
            dependency,
            dependencies=(SkillPackagePin("synthetic-reply", "0.9.0", "c" * 64),),
        )
        with self.assertRaisesRegex(SkillPackageRejected, "cycle"):
            verify_skill_package(self.root, known_dependencies={cyclic.pin.name: cyclic})

    def test_accepts_and_checks_known_optional_documents_as_declarations(self):
        documents = {
            "decisions.yaml": b"- id: verify-intent\n  kind: choice\n  question: Select an intent\n"
                              b"  options: [Clarify, Proceed]\n",
            "rubric.yaml": b"id: synthetic-rubric\ncriteria:\n  grounded: Uses the observed text\n",
            "examples.jsonl": b'{"id":"one","input":"Synthetic input","expected":"Clarify"}\n',
            "tests.jsonl": b'{"id":"two","input":"Synthetic input","expected":"Proceed"}\n',
            "LICENSE": b"Synthetic license text.\n",
        }
        self.write_package(docs=documents)
        package = verify_skill_package(self.root)
        self.assertEqual(set(dict(package.documents)), {*documents, "SKILL.md"})

        for filename, body in (
            ("decisions.yaml", b"- id: verify-intent\n  kind: command\n  question: Synthetic\n"),
            ("rubric.yaml", b"id: synthetic-rubric\ncriteria:\n  grounded: Uses observed text\n"
                            b"command: run\n"),
            ("examples.jsonl", b'{"id":"one","input":"Synthetic","expected":"Clarify","execute":"run"}\n'),
            ("examples.jsonl", b'{"id":"one","input":"\\ud800","expected":"Clarify"}\n'),
            ("tests.jsonl", b'{"id":"one","input":"Synthetic","expected":"Clarify"}\n'
                            b'{"id":"one","input":"Synthetic","expected":"Proceed"}\n'),
        ):
            with self.subTest(filename=filename):
                self.write_package(docs={**documents, filename: body})
                with self.assertRaises(SkillPackageRejected):
                    verify_skill_package(self.root)
