import json
import os
import unittest
from dataclasses import asdict
from pathlib import Path
from tempfile import TemporaryDirectory

from services.runtime.skill_exchange import SkillExchangeRejected
from services.runtime.skill_marketplace_withdrawals import SkillMarketplaceWithdrawals
from services.runtime.skill_package import SkillPackagePin


_FORMAT = "replykit-skill-withdrawals/v1"
_FIRST = SkillPackagePin("first-skill", "1.0.0", "a" * 64)
_SECOND = SkillPackagePin("first-skill", "1.0.0", "b" * 64)


class SkillMarketplaceWithdrawalsTests(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        self.path = self.root / "withdrawals.json"

    def replace(self, *pins):
        self.replace_bytes(json.dumps({"format": _FORMAT, "pins": [asdict(pin) for pin in pins]}).encode())

    def replace_bytes(self, raw):
        staged = self.root / "pending.json"
        with staged.open("xb") as file:
            os.fchmod(file.fileno(), 0o600)
            file.write(raw)
        staged.replace(self.path)

    def test_reload_retains_withdrawn_pins_after_older_policy_is_restored(self):
        self.replace(_FIRST)
        ledger = SkillMarketplaceWithdrawals(self.path)
        self.assertEqual(ledger.snapshot(), frozenset({_FIRST}))
        self.replace(_SECOND)
        self.assertEqual(ledger.snapshot(), frozenset({_FIRST, _SECOND}))
        self.replace()
        self.assertEqual(ledger.snapshot(), frozenset({_FIRST, _SECOND}))

    def test_invalid_and_missing_updates_fail_closed_without_forgetting_history(self):
        self.replace(_FIRST)
        ledger = SkillMarketplaceWithdrawals(self.path)
        for invalid in (
            b"\xff", b" " * 65_537, b"null", b"{}",
            b'{"format":"replykit-skill-withdrawals/v1","pins":[],"pins":[]}',
            json.dumps({"format": _FORMAT, "pins": [], "other": None}).encode(),
            json.dumps({"format": "wrong-format", "pins": []}).encode(),
            json.dumps({"format": _FORMAT, "pins": [asdict(_FIRST)] * 2}).encode(),
            json.dumps({"format": _FORMAT, "pins": [asdict(_FIRST) | {"version": "01.0.0"}]}).encode(),
            json.dumps({"format": _FORMAT, "pins": [asdict(_FIRST) | {"name": "../first-skill"}]}).encode(),
            json.dumps({"format": _FORMAT, "pins": [asdict(_FIRST) | {"digest": "Z" * 64}]}).encode(),
        ):
            with self.subTest(size=len(invalid)), self.assertRaises(SkillExchangeRejected):
                self.replace_bytes(invalid)
                ledger.snapshot()
        self.path.unlink()
        with self.assertRaises(SkillExchangeRejected):
            ledger.snapshot()
        self.replace(_SECOND)
        self.assertEqual(ledger.snapshot(), frozenset({_FIRST, _SECOND}))

    def test_requires_a_private_regular_file_and_canonical_parent_path(self):
        self.replace(_FIRST)
        symlink = self.root / "linked-file.json"
        symlink.symlink_to(self.path)
        alias = self.root / "alias"
        alias.symlink_to(self.root, target_is_directory=True)
        fifo = self.root / "pipe"
        os.mkfifo(fifo, 0o600)
        for unsafe in (self.root, symlink, alias / self.path.name, fifo, Path(self.path.name),
                       self.root / ".." / self.root.name / self.path.name):
            with self.subTest(unsafe=unsafe), self.assertRaises(SkillExchangeRejected):
                SkillMarketplaceWithdrawals(unsafe)
        ledger = SkillMarketplaceWithdrawals(self.path)
        self.path.chmod(0o644)
        with self.assertRaises(SkillExchangeRejected):
            ledger.snapshot()
        self.path.chmod(0o600)
        hardlink = self.root / "linked-inode.json"
        hardlink.hardlink_to(self.path)
        with self.assertRaises(SkillExchangeRejected):
            ledger.snapshot()
        hardlink.unlink()
        self.root.chmod(0o777)
        try:
            with self.assertRaises(SkillExchangeRejected):
                ledger.snapshot()
        finally:
            self.root.chmod(0o700)

    def test_pin_list_and_total_observed_set_are_bounded(self):
        pins = [SkillPackagePin("one-skill", f"1.0.{version}", "a" * 64) for version in range(129)]
        self.replace(*pins)
        with self.assertRaises(SkillExchangeRejected):
            SkillMarketplaceWithdrawals(self.path)
        self.replace(*pins[:128])
        ledger = SkillMarketplaceWithdrawals(self.path)
        self.assertEqual(len(ledger.snapshot()), 128)
        self.replace(pins[-1])
        with self.assertRaises(SkillExchangeRejected):
            ledger.snapshot()
        self.replace()
        with self.assertRaises(SkillExchangeRejected):
            ledger.snapshot()
