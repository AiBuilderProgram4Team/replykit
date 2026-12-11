import errno
import json
import os
import stat
import subprocess
import sys
import unittest
from dataclasses import asdict
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch
from uuid import UUID

from services.runtime.skill_marketplace_reports import (
    MarketplaceReport, MarketplaceReports, MarketplaceReportsUnavailable,
)
from services.runtime.skill_package import SkillPackagePin


FORMAT = "replykit-marketplace-reports/v1"


def empty_queue(path: Path) -> Path:
    path.write_text(json.dumps({"format": FORMAT, "reports": []}))
    path.chmod(0o600)
    return path


class SkillMarketplaceReportsTests(unittest.TestCase):
    def setUp(self):
        temporary = TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name).resolve()
        self.path = empty_queue(self.directory / "reports.json")
        self.report = MarketplaceReport(SkillPackagePin("synthetic-skill", "1.0.0", "a" * 64), "b" * 64, "security")

    def test_queue_retains_exact_metadata_and_deduplicates_retry_after_restart(self):
        store = MarketplaceReports(self.path)
        report_id = store.record(self.report, authorize=lambda: None)
        self.assertEqual(UUID(report_id).version, 4)
        reopened = MarketplaceReports(self.path)
        self.assertEqual(reopened.record(self.report, authorize=lambda: None), report_id)
        expected = [{"report_id": report_id, **asdict(self.report)}]
        self.assertEqual(reopened.rows(), expected)
        self.assertEqual(self.path.stat().st_mode & 0o777, 0o600)
        original = self.path.read_bytes()
        cli = subprocess.run([sys.executable, "-m", "services.runtime.skill_marketplace_reports", str(self.path)],
                             capture_output=True, check=True)
        self.assertEqual(json.loads(cli.stdout), {"format": FORMAT, "reports": expected})
        self.assertEqual(self.path.read_bytes(), original)

    def test_full_queue_preserves_existing_data_and_accepts_exact_retries(self):
        store = MarketplaceReports(self.path)
        with patch("services.runtime.skill_marketplace_reports._RECORD_LIMIT", 1):
            identifier = store.record(self.report, authorize=lambda: None)
            other = MarketplaceReport(self.report.pin, self.report.archive_digest, "privacy")
            with self.assertRaises(MarketplaceReportsUnavailable):
                store.record(other, authorize=lambda: None)
            self.assertEqual(store.record(self.report, authorize=lambda: None), identifier)
        self.assertEqual(len(store.rows()), 1)

    def test_missing_malformed_unsafe_or_duplicate_queue_does_not_get_reinitialized(self):
        store = MarketplaceReports(self.path)
        identifier = store.record(self.report, authorize=lambda: None)
        valid = self.path.read_bytes()
        for broken in (
            b"bad",
            valid.replace(b'"reason":"security"', b'"reason":"security","reason":"privacy"'),
            valid.replace(identifier.encode(), b"not-a-valid-receipt"),
        ):
            with self.subTest(broken=broken):
                self.path.write_bytes(broken)
                with self.assertRaises(MarketplaceReportsUnavailable):
                    store.record(self.report, authorize=lambda: None)
                self.assertEqual(self.path.read_bytes(), broken)
        self.path.write_bytes(valid)
        self.path.chmod(0o640)
        with self.assertRaises(MarketplaceReportsUnavailable):
            store.rows()
        self.path.unlink()
        self.assertRaises(MarketplaceReportsUnavailable, MarketplaceReports, self.path)
        self.assertFalse(self.path.exists())
        target = empty_queue(self.directory / "unrelated.json")
        self.path.symlink_to(target)
        with self.assertRaises(MarketplaceReportsUnavailable):
            store.record(self.report, authorize=lambda: None)
        self.assertEqual(json.loads(target.read_bytes())["reports"], [])
        self.path.unlink()
        os.link(target, self.path)
        self.assertRaises(MarketplaceReportsUnavailable, MarketplaceReports, self.path)

    def test_late_authorization_failure_cleans_staged_report_without_publication(self):
        store = MarketplaceReports(self.path)

        def deny():
            raise PermissionError("synthetic pair expired")

        with self.assertRaises(PermissionError):
            store.record(self.report, authorize=deny)
        self.assertEqual(store.rows(), [])
        self.assertEqual(tuple(self.directory.iterdir()), (self.path,))

    def test_retry_only_acknowledges_a_published_report_after_directory_durability_is_verified(self):
        store = MarketplaceReports(self.path)
        original_sync = os.fsync

        def failing_directory_sync(descriptor):
            if stat.S_ISDIR(os.fstat(descriptor).st_mode):
                raise OSError(errno.EIO, "synthetic directory synchronization failure")
            original_sync(descriptor)

        with patch("services.runtime.skill_marketplace_reports.os.fsync", side_effect=failing_directory_sync):
            with self.assertRaises(OSError):
                store.record(self.report, authorize=lambda: None)
            known_report_id = store.rows()[0]["report_id"]
            with self.assertRaises(OSError):
                store.record(self.report, authorize=lambda: self.fail("unverified receipt reached authorization"))

        observed = []

        def sync_directory(descriptor):
            self.assertTrue(stat.S_ISDIR(os.fstat(descriptor).st_mode))
            original_sync(descriptor)
            observed.append("durability")

        with patch("services.runtime.skill_marketplace_reports.os.fsync", side_effect=sync_directory):
            self.assertEqual(store.record(self.report, authorize=lambda: observed.append("authorization")), known_report_id)
        self.assertEqual(observed, ["durability", "authorization"])
        self.assertEqual(len(store.rows()), 1)

    def test_queue_requires_a_private_parent_directory(self):
        self.directory.chmod(0o750)
        self.assertRaises(MarketplaceReportsUnavailable, MarketplaceReports, self.path)
