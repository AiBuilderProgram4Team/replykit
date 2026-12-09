import json
import os
import random
import shutil
import subprocess
import unittest
from dataclasses import replace
from hashlib import sha256
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch
from uuid import uuid4

from services.runtime.skill_checkpoint import ForkRevisionGrant, GitRevisionGrant, reopen_checkpoint, write_checkpoint
from services.runtime.skill_exchange import ImportPermit, SharePermit, SkillExchangeRejected, SkillQuarantine
from services.runtime.skill_git_source import GitImportPermit, GitSkillSourceRejected, read_git_skill
from services.runtime.skill_package import verify_skill_package


class GitSkillSourceTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.repo = self.root / "synthetic-repository"
        self.repo.mkdir()
        self.scope = uuid4()
        self.git("init", "-q")
        self.git("config", "user.email", "fixture@example.invalid")
        self.git("config", "user.name", "Synthetic fixture")
        self.folder = self.repo / "exchange" / "safe-reply"
        self.folder.mkdir(parents=True)
        self.make_package()

    def git(self, *args):
        return subprocess.run(
            ["git", "-C", str(self.repo), *args],
            env={**os.environ, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull},
            check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        ).stdout.decode().strip()

    def make_package(self, *, version="1.0.0", body=b"Provide two synthetic examples.",
                     permissions=frozenset({"selected_context"}), dependencies=()):
        name = self.folder.name
        skill = f"---\nname: {name}\ndescription: A synthetic fixture.\n---\n".encode() + body + b"\n"
        (self.folder / "SKILL.md").write_bytes(skill)
        (self.folder / "manifest.yaml").write_text(json.dumps({
            "format": "replykit-skill/v1",
            "name": name,
            "version": version,
            "runtime": "replykit-runtime/v1",
            "permissions": sorted(permissions),
            "context_requirements": ["selected_context"],
            "capabilities": ["reply"],
            "dependencies": [
                {"name": pin.name, "version": pin.version, "digest": pin.digest}
                for pin in dependencies
            ],
            "provenance": {"source": "https://example.invalid/synthetic", "revision": "a" * 40, "license": "MIT"},
            "integrity": {"SKILL.md": sha256(skill).hexdigest()},
        }), encoding="utf-8")

    def commit(self):
        self.git("add", "-A")
        self.git("commit", "-qm", "synthetic commit")
        return self.git("rev-parse", "HEAD")

    def permit(self, *, commit=None, permissions=frozenset({"selected_context"}), known_dependencies=None):
        if commit is None:
            commit = self.commit()
        pin = verify_skill_package(self.folder, allowed_permissions=permissions,
                                   known_dependencies=known_dependencies).pin
        return GitImportPermit(
            repository=self.repo,
            commit=commit,
            package_path="exchange/safe-reply",
            approval=ImportPermit(self.scope, pin, permissions),
        )

    def test_reads_only_pinned_package_after_head_changes_without_git_execution(self):
        side_data = self.repo / "unrelated-synthetic"
        side_data.write_text("SENTINEL_UNSELECTED_PRIVATE_DATA", encoding="utf-8")
        reviewed = self.permit()
        self.make_package(version="2.0.0", body=b"Synthetic HEAD changed.")
        latest = self.commit()
        self.assertNotEqual(reviewed.commit, latest)

        marker = self.root / "synthetic-hook-ran"
        hook = self.repo / ".git" / "hooks" / "post-checkout"
        hook.write_text(f'#!/bin/sh\nprintf "synthetic" > "{marker}"\n', encoding="utf-8")
        hook.chmod(0o700)
        self.git("config", "core.fsmonitor", str(hook))
        with patch("subprocess.Popen", side_effect=AssertionError("Git commands must not run during import")):
            snapshot = read_git_skill(reviewed, scope=self.scope)
        self.assertFalse(marker.exists())
        self.assertEqual(snapshot.commit, reviewed.commit)
        self.assertEqual(snapshot.package.pin, reviewed.approval.pin)
        self.assertIn(b"Provide two synthetic examples.", dict(snapshot.package.documents)["SKILL.md"])
        self.assertNotIn(b"SENTINEL_UNSELECTED_PRIVATE_DATA", b"".join(dict(snapshot.package.documents).values()))
        self.assertNotIn(str(self.repo), repr(snapshot))
        self.assertEqual(self.git("rev-parse", "HEAD"), latest)

    def test_rejects_unpinned_commit_noncanonical_path_and_other_scope_before_reading(self):
        reviewed = self.permit()
        for value in ("HEAD", "main", "refs/heads/main", reviewed.commit[:12], reviewed.commit + "^"):
            with self.subTest(value=value), self.assertRaises(GitSkillSourceRejected):
                read_git_skill(replace(reviewed, commit=value), scope=self.scope)
        for value in ("../safe-reply", "./exchange/safe-reply", "exchange//safe-reply",
                      "exchange/../safe-reply", "/exchange/safe-reply", "exchange/safe-reply/"):
            with self.subTest(value=value), self.assertRaises(GitSkillSourceRejected):
                read_git_skill(replace(reviewed, package_path=value), scope=self.scope)
        with self.assertRaises(GitSkillSourceRejected):
            read_git_skill(reviewed, scope=uuid4())

    def test_rejects_unknown_files_exec_symlinks_and_gitlink_in_selected_tree(self):
        reviewed = self.permit()
        synthetic_link = self.folder / "CHANGELOG.md"
        synthetic_link.symlink_to(self.repo / "unrelated-synthetic-data")
        symlink_commit = self.commit()
        with self.assertRaises(GitSkillSourceRejected):
            read_git_skill(replace(reviewed, commit=symlink_commit), scope=self.scope)
        synthetic_link.unlink()

        unknown = self.folder / "unreviewed.txt"
        unknown.write_bytes(b"synthetic unreviewed contents")
        unknown_commit = self.commit()
        with self.assertRaises(GitSkillSourceRejected):
            read_git_skill(replace(reviewed, commit=unknown_commit), scope=self.scope)
        unknown.unlink()

        skill = self.folder / "SKILL.md"
        skill.chmod(0o755)
        executable_commit = self.commit()
        with self.assertRaises(GitSkillSourceRejected):
            read_git_skill(replace(reviewed, commit=executable_commit), scope=self.scope)
        skill.chmod(0o644)

        self.git("add", "-A")
        self.git("update-index", "--add", "--cacheinfo", f"160000,{reviewed.commit},exchange/safe-reply/embedded")
        self.git("commit", "-qm", "synthetic gitlink")
        gitlink_commit = self.git("rev-parse", "HEAD")
        with self.assertRaises(GitSkillSourceRejected):
            read_git_skill(replace(reviewed, commit=gitlink_commit), scope=self.scope)

    def test_rejects_repository_and_loose_object_symlink_escape(self):
        reviewed = self.permit()
        alias = self.root / "symlinked-repository"
        alias.symlink_to(self.repo, target_is_directory=True)
        with self.assertRaises(GitSkillSourceRejected):
            read_git_skill(replace(reviewed, repository=alias), scope=self.scope)
        target = self.repo / ".git" / "objects" / reviewed.commit[:2] / reviewed.commit[2:]
        outside = self.root / "synthetic-outside-object"
        shutil.move(target, outside)
        target.symlink_to(outside)
        with self.assertRaises(GitSkillSourceRejected):
            read_git_skill(reviewed, scope=self.scope)

    def test_cannot_read_oversized_blob_or_accept_different_package_pin(self):
        reviewed = self.permit()
        self.make_package(version="2.0.0", body=b"A" * 16_385)
        oversized = self.commit()
        with self.assertRaises(GitSkillSourceRejected):
            read_git_skill(replace(reviewed, commit=oversized), scope=self.scope)
        self.make_package(version="3.0.0", body=b"Synthetic version with a different pin.")
        changed = self.commit()
        with self.assertRaises(GitSkillSourceRejected):
            read_git_skill(replace(reviewed, commit=changed), scope=self.scope)

    def test_rejects_valid_loose_bytes_stored_under_the_wrong_blob_identity(self):
        reviewed = self.permit()
        pin = self.git("rev-parse", f"{reviewed.commit}:exchange/safe-reply/SKILL.md")
        unrelated = self.repo / "synthetic-unrelated.txt"
        unrelated.write_bytes(b"Different synthetic blob under the old object path.")
        replacement = self.git("hash-object", "-w", str(unrelated))
        objects = self.repo / ".git" / "objects"
        target = objects / pin[:2] / pin[2:]
        target.chmod(0o600)
        target.write_bytes((objects / replacement[:2] / replacement[2:]).read_bytes())
        with self.assertRaisesRegex(GitSkillSourceRejected, "pinned identity"):
            read_git_skill(reviewed, scope=self.scope)

    def test_reads_pinned_sha256_repository(self):
        self.repo = self.root / "synthetic-sha256"
        self.repo.mkdir()
        self.git("init", "-q", "--object-format=sha256")
        self.git("config", "user.email", "fixture@example.invalid")
        self.git("config", "user.name", "Synthetic fixture")
        self.folder = self.repo / "exchange" / "safe-reply"
        self.folder.mkdir(parents=True)
        self.make_package()
        reviewed = self.permit()
        self.assertEqual(len(reviewed.commit), 64)
        self.assertEqual(read_git_skill(reviewed, scope=self.scope).package.pin, reviewed.approval.pin)

    def test_packed_package_uses_the_permitted_commit_without_running_git(self):
        reviewed = self.permit()
        quarantine = SkillQuarantine(self.scope)
        original = quarantine.stage_git(reviewed)
        checkpoint = self.root / "quarantine.json"
        digest = write_checkpoint(checkpoint, quarantine, scope=self.scope)
        self.make_package(version="2.0.0", body=b"Synthetic packed HEAD changed.")
        latest = self.commit()
        self.git("gc", "--prune=now")
        objects = self.repo / ".git" / "objects"
        self.assertFalse((objects / reviewed.commit[:2] / reviewed.commit[2:]).exists())
        marker = self.root / "synthetic-packed-hook-ran"
        hook = self.repo / ".git" / "hooks" / "post-checkout"
        hook.write_text(f'#!/bin/sh\nprintf "synthetic" > "{marker}"\n', encoding="utf-8")
        hook.chmod(0o700)
        self.git("config", "core.fsmonitor", str(hook))

        with patch("subprocess.Popen", side_effect=AssertionError("packed import must not execute Git")):
            staged = SkillQuarantine(self.scope).stage_git(reviewed)
            reopened = reopen_checkpoint(
                checkpoint, expected_digest=digest, scope=self.scope,
                grants={reviewed.approval.pin: GitRevisionGrant(reviewed)},
            )
        self.assertEqual(reopened.current("safe-reply", scope=self.scope), original)
        self.assertEqual(staged.git_commit, reviewed.commit)
        self.assertEqual(staged.package.pin, reviewed.approval.pin)
        self.assertIn(b"Provide two synthetic examples.", dict(staged.package.documents)["SKILL.md"])
        self.assertFalse(marker.exists())
        self.assertEqual(self.git("rev-parse", "HEAD"), latest)

    def test_packed_relative_and_ref_deltas_in_sha256_repositories(self):
        for offset_option in ("--delta-base-offset", "--no-delta-base-offset"):
            with self.subTest(offset_option=offset_option):
                self.repo = self.root / offset_option[2:]
                self.repo.mkdir()
                self.git("init", "-q", "--object-format=sha256")
                self.git("config", "user.email", "fixture@example.invalid")
                self.git("config", "user.name", "Synthetic fixture")
                self.folder = self.repo / "exchange" / "safe-reply"
                self.folder.mkdir(parents=True)
                seed = random.Random(23)
                original = bytes(seed.choices(b"abcdefghijklmnopqrstuvwxyz0123456789 ", k=3_000))
                permits = []
                versions = {}
                for number in range(4):
                    body = original[:1_200] + (" preference_" + str(number)).encode() + original[1_210:]
                    self.make_package(version=f"1.0.{number}", body=body)
                    reviewed = self.permit()
                    permits.append(reviewed)
                    oid = self.git("rev-parse", f"{reviewed.commit}:exchange/safe-reply/SKILL.md")
                    versions[oid] = body

                pack_name = self.git("pack-objects", "--all", offset_option, ".git/objects/pack/pack")
                self.git("prune-packed")
                index = f".git/objects/pack/pack-{pack_name}.idx"
                records = [line.split() for line in self.git("verify-pack", "-v", index).splitlines()]
                deltas = [record for record in records if len(record) == 7 and record[0] in versions]
                self.assertTrue(deltas)
                path = self.repo / index.replace(".idx", ".pack")
                with path.open("rb") as pack:
                    for record in deltas:
                        pack.seek(int(record[4]))
                        code = (pack.read(1)[0] >> 4) & 7
                        self.assertEqual(code, 6 if offset_option == "--delta-base-offset" else 7)
                for reviewed, body in zip(permits, versions.values()):
                    snapshot = read_git_skill(reviewed, scope=self.scope)
                    self.assertEqual(snapshot.package.pin, reviewed.approval.pin)
                    self.assertIn(body, dict(snapshot.package.documents)["SKILL.md"])

    def test_packed_package_rejects_a_linked_or_corrupted_pack(self):
        reviewed = self.permit()
        self.git("gc", "--prune=now")
        pack = next((self.repo / ".git" / "objects" / "pack").glob("*.pack"))
        with pack.open("rb") as file:
            original = file.read()
        elsewhere = self.root / "synthetic-packed-bytes"
        pack.rename(elsewhere)
        pack.symlink_to(elsewhere)
        with self.assertRaises(GitSkillSourceRejected):
            read_git_skill(reviewed, scope=self.scope)
        pack.unlink()
        corrupted = bytearray(original)
        corrupted[12] ^= 16
        pack.write_bytes(corrupted)
        with self.assertRaises(GitSkillSourceRejected):
            read_git_skill(reviewed, scope=self.scope)
        pack.write_bytes(original)
        index = pack.with_suffix(".idx")
        damaged = bytearray(index.read_bytes())
        damaged[-1] ^= 1
        index.chmod(0o600)
        index.write_bytes(damaged)
        with self.assertRaises(GitSkillSourceRejected):
            read_git_skill(reviewed, scope=self.scope)

    def test_oversized_packed_commit_cannot_replace_current_staged_skill(self):
        reviewed = self.permit()
        quarantine = SkillQuarantine(self.scope)
        original = quarantine.stage_git(reviewed)
        message = self.root / "synthetic-oversized-message"
        message.write_bytes(b"x" * 65_537)
        self.git("commit", "--allow-empty", "-qF", str(message))
        oversized = replace(reviewed, commit=self.git("rev-parse", "HEAD"))
        self.git("gc", "--prune=now")
        with self.assertRaises(SkillExchangeRejected):
            quarantine.stage_git(oversized)
        self.assertEqual(quarantine.current(reviewed.approval.pin.name, scope=self.scope), original)

    def test_quarantine_stages_pinned_bytes_and_rejects_wrong_scope_before_git_io(self):
        approved = self.permit()
        self.make_package(version="2.0.0", body=b"Synthetic working tree changed.")
        self.commit()
        quarantine = SkillQuarantine(self.scope)
        other_scope = replace(approved, approval=replace(approved.approval, scope=uuid4()))
        with patch("services.runtime.skill_git_source._open_objects", side_effect=AssertionError("unapproved Git read")):
            with self.assertRaisesRegex(SkillExchangeRejected, "scope mismatch"):
                quarantine.stage_git(other_scope)
        with patch("subprocess.Popen", side_effect=AssertionError("staging must not execute Git")):
            staged = quarantine.stage_git(approved)
        self.assertEqual(staged.package.pin, approved.approval.pin)
        self.assertEqual(staged.git_commit, approved.commit)
        self.assertIn(b"Provide two synthetic examples.", dict(staged.package.documents)["SKILL.md"])
        self.assertEqual(quarantine.current("safe-reply", scope=self.scope), staged)
        self.make_package()
        restaged = quarantine.stage_local(self.folder, approved.approval)
        self.assertEqual(restaged.git_commit, approved.commit)

    def test_changed_tracking_ref_cannot_replace_an_approved_git_revision(self):
        ref = "refs/remotes/origin/main"
        approved = self.permit()
        self.git("update-ref", ref, approved.commit)
        quarantine = SkillQuarantine(self.scope)
        original = quarantine.stage_git(approved)

        self.make_package(body=b"SYNTHETIC_CHANGED_SAME_VERSION")
        changed = self.permit()
        self.git("update-ref", ref, changed.commit)
        self.assertEqual(self.git("rev-parse", ref), changed.commit)
        self.assertNotEqual(approved.approval.pin, changed.approval.pin)
        self.assertEqual(approved.approval.pin.version, changed.approval.pin.version)
        with patch("subprocess.Popen", side_effect=AssertionError("staging must not resolve refs with Git")):
            for stale in (replace(approved, commit=ref), replace(approved, commit=changed.commit), changed):
                with self.assertRaises(SkillExchangeRejected):
                    quarantine.stage_git(stale)
            self.assertEqual(quarantine.stage_git(approved), original)
        self.assertEqual(quarantine.current("safe-reply", scope=self.scope), original)

    def test_reimporting_same_package_preserves_first_source_record(self):
        approved = self.permit()
        quarantine = SkillQuarantine(self.scope)
        local = quarantine.stage_local(self.folder, approved.approval)
        self.assertIsNone(local.git_commit)
        self.assertEqual(quarantine.stage_git(approved), local)
        self.assertEqual(quarantine.current("safe-reply", scope=self.scope), local)

        git_quarantine = SkillQuarantine(self.scope)
        original = git_quarantine.stage_git(approved)
        self.git("commit", "--allow-empty", "-qm", "synthetic later commit with identical package")
        later = replace(approved, commit=self.git("rev-parse", "HEAD"))
        self.assertNotEqual(approved.commit, later.commit)
        self.assertEqual(git_quarantine.stage_git(later), original)
        self.assertEqual(git_quarantine.current("safe-reply", scope=self.scope).git_commit, approved.commit)

    def test_legacy_checkpoint_preserves_git_provenance_for_a_fork_update(self):
        approved = self.permit()
        quarantine = SkillQuarantine(self.scope)
        parent = quarantine.stage_git(approved)
        fork = quarantine.fork(approved.approval, name="synthetic-fork", version="1.0.0")
        fork_approval = replace(approved.approval, pin=fork.package.pin)
        self.folder = self.repo / "exchange" / fork.package.pin.name
        self.folder.mkdir()
        self.make_package(version="2.0.0", body=b"A synthetic repository update to the fork.")
        manifest = self.folder / "manifest.yaml"
        record = json.loads(manifest.read_bytes())
        record["provenance"] = {
            "source": fork.package.source, "revision": fork.package.source_revision, "license": fork.package.license,
        }
        manifest.write_text(json.dumps(record), encoding="utf-8")
        update = replace(self.permit(), package_path="exchange/synthetic-fork")
        staged = quarantine.stage_git(update)
        self.assertEqual(staged.parent, parent.package.pin)
        self.assertEqual(staged.git_commit, update.commit)

        path = self.root / "legacy.json"
        write_checkpoint(path, quarantine, scope=self.scope)
        record = json.loads(path.read_bytes())
        record["format"] = "replykit-skill-quarantine/v1"
        for entry in record["revisions"]:
            del entry["acquisition"]
        data = json.dumps(record, separators=(",", ":"), sort_keys=True).encode("ascii")
        path.write_bytes(data)
        digest = sha256(data).hexdigest()
        grants = {
            parent.package.pin: GitRevisionGrant(approved),
            fork.package.pin: ForkRevisionGrant(fork_approval, parent.package.pin),
            staged.package.pin: GitRevisionGrant(update, parent.package.pin),
        }
        reopened = reopen_checkpoint(path, expected_digest=digest, scope=self.scope, grants=grants)
        self.assertEqual(reopened.current(fork.package.pin.name, scope=self.scope), staged)
        with self.assertRaises(SkillExchangeRejected):
            reopen_checkpoint(path, expected_digest=digest, scope=self.scope, grants={
                **grants, staged.package.pin: ForkRevisionGrant(update.approval, parent.package.pin),
            })

    def test_git_update_review_and_checkpoint_stay_pinned_after_working_tree_changes(self):
        original = self.permit()
        quarantine = SkillQuarantine(self.scope)
        staged = quarantine.stage_git(original)
        self.make_package(version="2.0.0", body=b"SYNTHETIC_NEW_INSTRUCTIONS")
        latest = self.permit()
        self.make_package(version="3.0.0", body=b"SYNTHETIC_UNREVIEWED_HEAD")
        self.commit()

        path = self.root / "quarantine.json"
        digest = write_checkpoint(path, quarantine, scope=self.scope)
        grants = {original.approval.pin: GitRevisionGrant(original)}
        with patch("subprocess.Popen", side_effect=AssertionError("review and recovery must not launch Git")):
            reopened = reopen_checkpoint(path, expected_digest=digest, scope=self.scope, grants=grants)
            review = reopened.review_git_update(latest)
        self.assertEqual(reopened.current("safe-reply", scope=self.scope), staged)
        self.assertEqual(review.current.git_commit, original.commit)
        self.assertEqual(review.proposed.git_commit, latest.commit)
        self.assertEqual(review.proposed.pin, latest.approval.pin)
        self.assertEqual({change.name for change in review.changed_files}, {"SKILL.md", "manifest.yaml"})
        self.assertNotIn(b"exchange/safe-reply", path.read_bytes())
        self.assertNotIn(str(self.repo).encode(), path.read_bytes())
        with patch("services.runtime.skill_git_source._open_objects", side_effect=AssertionError("unapproved Git read")):
            grants[original.approval.pin] = GitRevisionGrant(replace(original, commit=latest.commit))
            with self.assertRaises(SkillExchangeRejected):
                reopen_checkpoint(path, expected_digest=digest, scope=self.scope, grants=grants)

    def test_git_stage_uses_current_dependency_selection(self):
        original = self.folder
        self.folder = self.root / "pinned-base"
        self.folder.mkdir()
        dependency_folder = self.folder
        self.make_package()
        dependency = verify_skill_package(dependency_folder)
        self.folder = original
        self.make_package(dependencies=[dependency.pin])
        approved = self.permit(known_dependencies={"pinned-base": dependency})
        quarantine = SkillQuarantine(self.scope)

        with self.assertRaises(SkillExchangeRejected):
            quarantine.stage_git(approved)
        self.assertIsNone(quarantine.current("safe-reply", scope=self.scope))
        quarantine.stage_local(dependency_folder, ImportPermit(self.scope, dependency.pin, dependency.permissions))
        staged = quarantine.stage_git(approved)
        self.assertEqual(staged.package.dependencies, (dependency.pin,))

    def test_git_update_matches_local_permissions_restore_and_share_invalidation(self):
        initial = self.permit()
        quarantine = SkillQuarantine(self.scope)
        first = quarantine.stage_git(initial)
        review = quarantine.prepare_share(initial.approval, name="synthetic-shared", version="1.0.0")
        share = SharePermit(self.scope, first.package.pin, review.digest, review.review_id)

        elevated = frozenset({"selected_context", "scoped_memory"})
        self.make_package(version="2.0.0", permissions=elevated)
        with self.assertRaises(SkillExchangeRejected):
            quarantine.stage_git(self.permit(permissions=elevated))
        self.assertEqual(quarantine.current("safe-reply", scope=self.scope), first)
        self.assertTrue(quarantine.review_share(review, scope=self.scope))

        self.make_package(version="3.0.0")
        second = quarantine.stage_git(self.permit())
        with self.assertRaisesRegex(SkillExchangeRejected, "no longer current"):
            quarantine.export(review, share)
        with self.assertRaisesRegex(SkillExchangeRejected, "explicit restore"):
            quarantine.stage_git(initial)
        self.assertEqual(quarantine.current("safe-reply", scope=self.scope), second)
        self.assertEqual(quarantine.restore(initial.approval), first)
