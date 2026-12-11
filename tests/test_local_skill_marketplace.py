import json
import unittest
from dataclasses import asdict
from hashlib import sha256
from uuid import uuid4

from services.runtime.local_skill_marketplace import SkillMarketplace
from services.runtime.skill_exchange import SkillExchangeRejected, SkillQuarantine, _archive_bytes, _read_archive
from services.runtime.skill_package import SkillPackagePin
from tests.test_local_skill_operator import archive


_PERMISSIONS = frozenset({"selected_context"})


def pin_for(data: bytes) -> SkillPackagePin:
    scope = uuid4()
    return SkillQuarantine(scope).preview_archive(data, scope=scope, permission_ceiling=_PERMISSIONS).pin


def marketplace(*entries: tuple[SkillPackagePin, bytes]) -> SkillMarketplace:
    return SkillMarketplace(entries, permission_ceiling=_PERMISSIONS)


class LocalSkillMarketplaceTests(unittest.TestCase):
    def test_catalog_exposes_ordered_pins_and_verified_metadata_without_archive_bodies(self):
        later = archive("collect-details", "1.10.0", capabilities=("understand",))
        earlier = archive("collect-details", "1.2.0", capabilities=("understand",))
        another = archive("reply-with-care", capabilities=("reply", "review"))
        listing = marketplace(*((pin_for(data), data) for data in (another, later, earlier)))
        catalog = listing.catalog()
        self.assertEqual(set(catalog), {"entries"})
        entries = catalog["entries"]
        self.assertEqual([entry["package"]["pin"] for entry in entries],
                         [asdict(pin_for(data)) for data in (earlier, later, another)])
        self.assertEqual(entries[0], {"package": {
            "pin": asdict(pin_for(earlier)), "source": "synthetic/source", "source_revision": "a" * 40,
            "license": "MIT", "permissions": ["selected_context"], "capabilities": ["understand"],
            "context_requirements": [], "dependencies": [],
        }, "archive_digest": sha256(earlier).hexdigest()})
        self.assertNotIn("Ask about the missing date", json.dumps(catalog))
        entries[0]["package"]["pin"]["name"] = "changed-in-response"
        self.assertEqual(listing.catalog()["entries"][0]["package"]["pin"]["name"], "collect-details")

    def test_review_lookup_requires_both_exact_digests_and_strict_json(self):
        first = archive()
        second = archive(version="2.0.0")
        pin = pin_for(first)
        listing = marketplace((pin, first), (pin_for(second), second))
        expected = {"pin": asdict(pin), "archive_digest": sha256(first).hexdigest()}
        self.assertEqual(listing.approved_archive(json.dumps(expected).encode()), first)
        for changed in (
            expected | {"archive_digest": sha256(second).hexdigest()},
            expected | {"pin": asdict(pin_for(second))},
            expected | {"pin": asdict(pin) | {"digest": "0" * 64}},
            expected | {"pin": asdict(pin) | {"url": "https://example.invalid"}},
            expected | {"archive_digest": "z" * 64},
            expected | {"pin": [pin.name, pin.version, pin.digest]},
            expected | {"archive": "unreviewed"},
        ):
            with self.subTest(changed=changed), self.assertRaises(SkillExchangeRejected):
                listing.approved_archive(json.dumps(changed).encode())
        duplicate = json.dumps(expected)[:-1] + ',"archive_digest":"' + sha256(first).hexdigest() + '"}'
        for invalid in (b"null", b"{}", b" " * 513, duplicate.encode()):
            with self.subTest(invalid=invalid[:64]), self.assertRaises(SkillExchangeRejected):
                listing.approved_archive(invalid)

    def test_catalog_rejects_tampering_reserved_names_and_incompatible_skills(self):
        data = archive()
        approved = pin_for(data)
        name, docs = _read_archive(data)
        docs["SKILL.md"] += b"Changed without a manifest update."
        modified = _archive_bytes(name, tuple(sorted(docs.items())))
        dependency = asdict(approved)
        for pin, rejected in (
            (approved, modified),
            (approved, archive(version="2.0.0")),
            (SkillPackagePin("reply", "1.0.0", "0" * 64), archive("reply")),
            (approved, archive(permissions=("scoped_memory",))),
            (approved, archive(dependencies=(dependency,))),
        ):
            with self.subTest(data=rejected[:12]), self.assertRaises(SkillExchangeRejected):
                marketplace((pin, rejected))

    def test_rejects_duplicate_identity_and_unbounded_catalog(self):
        original = archive()
        replacement = archive(capabilities=("review",))
        first = (pin_for(original), original)
        second = (pin_for(replacement), replacement)
        self.assertEqual(marketplace().catalog(), {"entries": []})
        for supplied in ((first, second), (first, first), (first,) * 33):
            with self.subTest(count=len(supplied)), self.assertRaises(SkillExchangeRejected):
                marketplace(*supplied)
