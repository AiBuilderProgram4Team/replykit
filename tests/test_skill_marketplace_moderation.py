import errno
import fcntl
import json
import os
import stat
import subprocess
import sys
import unittest
from concurrent.futures import ThreadPoolExecutor
from dataclasses import asdict
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch
from uuid import UUID, uuid4

from services.runtime.skill_marketplace_moderation import withdraw_report
from services.runtime.skill_exchange import SkillExchangeRejected
from services.runtime.skill_marketplace_reports import MarketplaceReport, MarketplaceReports
from services.runtime.skill_marketplace_withdrawals import SkillMarketplaceWithdrawals
from services.runtime.skill_package import SkillPackagePin


class MarketplaceModerationTests(unittest.TestCase):
    def setUp(self):
        temporary = TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name).resolve()
        self.queue = self.directory / "reports.json"
        self.ledger = self.directory / "withdrawals.json"
        self.write(self.queue, {"format": "replykit-marketplace-reports/v1", "reports": []})
        self.pin = SkillPackagePin("example", "2.0.0", "a" * 64)
        self.prior = SkillPackagePin("example", "1.0.0", "a" * 64)
        self.write_pins(self.prior)
        self.report_id = self.report(self.pin)

    @staticmethod
    def write(path, data):
        path.write_text(json.dumps(data))
        path.chmod(0o600)

    def write_pins(self, *pins):
        self.write(self.ledger, {"format": "replykit-skill-withdrawals/v1", "pins": [asdict(pin) for pin in pins]})

    def report(self, pin):
        return MarketplaceReports(self.queue).record(MarketplaceReport(pin, "b" * 64, "security"), authorize=lambda: None)

    def withdraw(self, report_id, ledger=None):
        return subprocess.run(
            [sys.executable, "-m", "services.runtime.skill_marketplace_moderation", "withdraw",
             "--report-queue", str(self.queue), "--withdrawal-ledger", str(ledger or self.ledger),
             "--report-id", str(report_id)], capture_output=True, text=True, timeout=10,
        )

    def test_explicit_withdrawal_retains_prior_pins_and_retries_idempotently(self):
        watcher = SkillMarketplaceWithdrawals(self.ledger)
        self.assertEqual(watcher.snapshot(), {self.prior})
        before = self.queue.read_bytes()

        first = self.withdraw(self.report_id)
        self.assertEqual(first.returncode, 0, first.stderr)
        self.assertEqual(json.loads(first.stdout), {"report_id": self.report_id, "pin": asdict(self.pin), "added": True})
        self.assertEqual(watcher.snapshot(), {self.prior, self.pin})
        self.assertEqual(stat.S_IMODE(self.ledger.stat().st_mode), 0o600)
        self.assertEqual(self.queue.read_bytes(), before)

        retry = self.withdraw(self.report_id)
        self.assertEqual(retry.returncode, 0, retry.stderr)
        self.assertEqual(json.loads(retry.stdout), {"report_id": self.report_id, "pin": asdict(self.pin), "added": False})

    def test_invalid_receipts_and_unavailable_queue_leave_ledger_unchanged(self):
        baseline = self.ledger.read_bytes()
        for report_id in (str(uuid4()), self.report_id.replace("-", ""), "not-a-receipt"):
            with self.subTest(report_id=report_id):
                result = self.withdraw(report_id)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")
                self.assertEqual(self.ledger.read_bytes(), baseline)
        for bad_queue in (b"not JSON", b"{}"):
            with self.subTest(queue=bad_queue):
                self.queue.write_bytes(bad_queue)
                result = self.withdraw(self.report_id)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(self.ledger.read_bytes(), baseline)
        self.queue.unlink()
        self.assertNotEqual(self.withdraw(self.report_id).returncode, 0)
        self.assertEqual(self.ledger.read_bytes(), baseline)

    def test_missing_corrupt_unsafe_and_full_ledgers_are_not_replaced(self):
        original = self.ledger.read_bytes()
        link = self.directory / "link.json"
        link.symlink_to(self.ledger)
        for path in (link, Path(self.ledger.name), self.directory / "absent.json"):
            with self.subTest(ledger=path):
                self.assertNotEqual(self.withdraw(self.report_id, path).returncode, 0)
                self.assertEqual(self.ledger.read_bytes(), original)

        self.ledger.chmod(0o640)
        self.assertNotEqual(self.withdraw(self.report_id).returncode, 0)
        self.assertEqual(self.ledger.read_bytes(), original)
        self.ledger.chmod(0o600)
        self.ledger.write_bytes(b"not JSON")
        self.assertNotEqual(self.withdraw(self.report_id).returncode, 0)
        self.assertEqual(self.ledger.read_bytes(), b"not JSON")

        pins = [SkillPackagePin("other-skill", f"1.0.{version}", "c" * 64) for version in range(128)]
        self.write_pins(*pins)
        full = self.ledger.read_bytes()
        self.assertNotEqual(self.withdraw(self.report_id).returncode, 0)
        self.assertEqual(self.ledger.read_bytes(), full)
        self.write_pins(self.pin, *pins[1:])
        duplicate = self.withdraw(self.report_id)
        self.assertEqual(duplicate.returncode, 0, duplicate.stderr)
        self.assertFalse(json.loads(duplicate.stdout)["added"])

    def test_concurrent_moderation_keeps_both_approved_entries(self):
        other = SkillPackagePin("another-skill", "3.0.0", "e" * 64)
        receipts = [self.report_id, self.report(other), self.report_id]
        with ThreadPoolExecutor(max_workers=3) as workers:
            results = list(workers.map(self.withdraw, receipts))
        self.assertTrue(all(result.returncode == 0 for result in results), [result.stderr for result in results])
        self.assertEqual(sum(json.loads(result.stdout)["added"] for result in results), 2)
        self.assertEqual(SkillMarketplaceWithdrawals(self.ledger).snapshot(), {self.prior, self.pin, other})

    def test_withdrawal_acknowledgement_requires_durable_file_and_directory(self):
        receipt = UUID(self.report_id)
        sync = os.fsync
        with patch("services.runtime.skill_marketplace_moderation.os.fsync",
                   side_effect=OSError(errno.EIO, "synthetic file sync failure")):
            with self.assertRaises(OSError):
                withdraw_report(self.queue, self.ledger, receipt)
        self.assertEqual(SkillMarketplaceWithdrawals(self.ledger).snapshot(), {self.prior})
        self.assertCountEqual(self.directory.iterdir(), (self.queue, self.ledger))

        def fail_directory_sync(descriptor):
            if stat.S_ISDIR(os.fstat(descriptor).st_mode):
                raise OSError(errno.EIO, "synthetic directory sync failure")
            sync(descriptor)

        with patch("services.runtime.skill_marketplace_moderation.os.fsync", side_effect=fail_directory_sync):
            with self.assertRaises(OSError):
                withdraw_report(self.queue, self.ledger, receipt)
            self.assertEqual(SkillMarketplaceWithdrawals(self.ledger).snapshot(), {self.prior, self.pin})
            with self.assertRaises(OSError):
                withdraw_report(self.queue, self.ledger, receipt)
        self.assertFalse(withdraw_report(self.queue, self.ledger, receipt)["added"])

    def test_withdrawal_rejects_a_rotated_ledger_directory_without_mixing_policies(self):
        active = self.directory / "current"
        active.mkdir(mode=0o700)
        self.ledger = self.ledger.rename(active / self.ledger.name)
        replaced = self.directory / "retired"
        original = self.ledger.read_bytes()
        other = SkillPackagePin("replacement-skill", "1.0.0", "c" * 64)
        lock = fcntl.flock

        def rotate_directory(descriptor, operation):
            lock(descriptor, operation)
            active.rename(replaced)
            active.mkdir(mode=0o700)
            self.write_pins(other)

        with patch("services.runtime.skill_marketplace_moderation.fcntl.flock", side_effect=rotate_directory):
            with self.assertRaises(SkillExchangeRejected):
                withdraw_report(self.queue, self.ledger, UUID(self.report_id))
        self.assertEqual((replaced / self.ledger.name).read_bytes(), original)
        self.assertEqual(SkillMarketplaceWithdrawals(self.ledger).snapshot(), {other})
