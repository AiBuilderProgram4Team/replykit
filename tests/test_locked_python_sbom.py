import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from engineering.locked_python_sbom import LockRejected, build_sbom


ROOT = Path(__file__).resolve().parents[1]
FIRST_HASH = "a" * 64
SECOND_HASH = "b" * 64


class LockedPythonSbomTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.locks = self.root / "engineering" / "dependency-lock"
        self.locks.mkdir(parents=True)

    def write_locks(self, contracts, gateway):
        (self.locks / "contracts.txt").write_text(contracts, encoding="utf-8")
        (self.locks / "gateway.txt").write_text(gateway, encoding="utf-8")

    def requirement(self, name="Example_Package", version="1.2.3", digest=FIRST_HASH):
        return f"{name}=={version} --hash=sha256:{digest}\n"

    def test_duplicate_pin_preserves_evidence_separately_per_lock(self):
        contracts = (
            "Example_\\\n"
            "Package==1.2.3 ; python_full_version < '3.13' \\\n"
            f"    --hash=sha256:{SECOND_HASH} \\\n"
            f"    --hash=sha256:{FIRST_HASH}\n"
            "    # via fixture\n"
        )
        self.write_locks(contracts, self.requirement("example.package"))
        bom = build_sbom(self.root)

        self.assertEqual(bom["bomFormat"], "CycloneDX")
        self.assertEqual(bom["specVersion"], "1.6")
        self.assertEqual(bom["metadata"]["lifecycles"], [{"phase": "pre-build"}])
        self.assertEqual(bom["compositions"], [{"aggregate": "incomplete"}])
        component, = bom["components"]
        self.assertEqual(component["purl"], "pkg:pypi/example-package@1.2.3")
        self.assertEqual(component["bom-ref"], component["purl"])
        self.assertNotIn("hashes", component)
        properties = {(item["name"], item["value"]) for item in component["properties"]}
        self.assertEqual(properties, {
            ("replykit:pip:contracts:marker", "python_full_version < '3.13'"),
            ("replykit:pip:contracts:allowed-artifact-sha256", FIRST_HASH),
            ("replykit:pip:contracts:allowed-artifact-sha256", SECOND_HASH),
            ("replykit:pip:gateway:allowed-artifact-sha256", FIRST_HASH),
        })

    def test_rejects_unpinned_unhashed_or_ambiguous_lock_without_echoing_input(self):
        for contracts in (
            "example-package>=1.2.3\n",
            "example-package==1.2.3\n",
            "example-package==1.2.3 --hash=sha256:abcd\n",
            f"example-package==1.2.3 --hash=md5:{FIRST_HASH}\n",
            f"example-package==1.2.3 ; os_name=='posix' --hash=sha256:{FIRST_HASH}\n",
            "--extra-index-url https://example.invalid/synthetic-text-not-for-logs\n",
            "-r different-lock.txt\n",
            self.requirement() + self.requirement("example-package"),
            "example-package==1.2.3\\\n" + f"--hash=sha256:{FIRST_HASH}\n",
            "example-package==1.2.3 \\\n",
            "# Missing dependencies\n",
        ):
            with self.subTest(contracts=contracts):
                self.write_locks(contracts, self.requirement())
                with self.assertRaises(LockRejected) as error:
                    build_sbom(self.root)
                self.assertNotIn("synthetic-text-not-for-logs", str(error.exception))

    def test_rejects_conflicting_versions_between_installed_lock_groups(self):
        self.write_locks(self.requirement(), self.requirement(version="4.5.6"))
        with self.assertRaisesRegex(LockRejected, "conflicting versions"):
            build_sbom(self.root)

    def test_does_not_follow_a_lock_path_link(self):
        self.write_locks(self.requirement(), self.requirement())
        redirected = self.root / "synthetic-external-lock.txt"
        contracts = self.locks / "contracts.txt"
        contracts.rename(redirected)
        contracts.symlink_to(redirected)

        with self.assertRaisesRegex(LockRejected, "regular repository file"):
            build_sbom(self.root)

    def test_does_not_follow_a_lock_directory_link(self):
        self.write_locks(self.requirement(), self.requirement())
        redirected = self.root / "synthetic-external-directory"
        self.locks.rename(redirected)
        self.locks.symlink_to(redirected, target_is_directory=True)

        with self.assertRaisesRegex(LockRejected, "regular repository file"):
            build_sbom(self.root)

    def test_rejects_oversized_locks_even_when_they_grow_during_read(self):
        contracts = self.locks / "contracts.txt"
        oversized = (self.requirement() + "#" + "a" * (256 * 1024)).encode()
        self.write_locks(oversized.decode(), self.requirement())
        with self.assertRaisesRegex(LockRejected, "size limit"):
            build_sbom(self.root)

        self.write_locks(self.requirement(), self.requirement())
        actual_fstat = os.fstat

        def grow_after_stat(fd):
            info = actual_fstat(fd)
            contracts.write_bytes(oversized)
            return info

        with patch("engineering.locked_python_sbom.os.fstat", side_effect=grow_after_stat):
            with self.assertRaisesRegex(LockRejected, "size limit"):
                build_sbom(self.root)

    def test_cli_is_reproducible_and_covers_shipped_lock_pins(self):
        command = [sys.executable, "-m", "engineering.locked_python_sbom"]
        first = subprocess.check_output(command, cwd=ROOT)
        self.assertEqual(first, subprocess.check_output(command, cwd=ROOT))
        components = json.loads(first)["components"]
        purls = [component["purl"] for component in components]
        shipped_locks = ROOT / "engineering" / "dependency-lock"
        expected = {
            f"pkg:pypi/{name}@{version}"
            for lock in ("contracts.txt", "gateway.txt")
            for name, version in re.findall(r"^([a-z0-9-]+)==([0-9.]+)", (shipped_locks / lock).read_text(), re.M)
        }
        self.assertGreater(len(expected), 1)
        self.assertEqual(purls, sorted(expected))
        for lock in ("contracts", "gateway"):
            property_name = f"replykit:pip:{lock}:allowed-artifact-sha256"
            hashes = [
                item["value"] for component in components for item in component["properties"]
                if item["name"] == property_name
            ]
            self.assertCountEqual(
                hashes, re.findall(r"--hash=sha256:([a-f0-9]{64})", (shipped_locks / f"{lock}.txt").read_text()),
            )


if __name__ == "__main__":
    unittest.main()
