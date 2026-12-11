import re
from dataclasses import asdict, dataclass, field
from hashlib import sha256
from types import MappingProxyType
from uuid import uuid4

from services.runtime.harness import _decode
from services.runtime.skill_exchange import SkillExchangeRejected, SkillQuarantine, SkillRevisionEvidence, _valid_pin, _version_number
from services.runtime.skill_package import SkillPackagePin, VerifiedSkillPackage


MARKETPLACE_LIMIT = 32
MARKETPLACE_REVIEW_LIMIT = 512


def package_summary(package: VerifiedSkillPackage | SkillRevisionEvidence) -> dict:
    return {
        "pin": asdict(package.pin), "source": package.source, "source_revision": package.source_revision,
        "license": package.license, "permissions": sorted(package.permissions),
        "capabilities": sorted(package.capabilities), "context_requirements": sorted(package.context_requirements),
        "dependencies": [asdict(pin) for pin in package.dependencies],
    }


@dataclass(frozen=True)
class _MarketplaceEntry:
    package: VerifiedSkillPackage
    archive_digest: str
    archive: bytes = field(repr=False)


class SkillMarketplace:
    def __init__(self, archives: tuple[tuple[SkillPackagePin, bytes], ...], *, permission_ceiling: frozenset[str]):
        if type(archives) is not tuple or len(archives) > MARKETPLACE_LIMIT:
            raise SkillExchangeRejected("invalid approved marketplace archive list")
        if type(permission_ceiling) is not frozenset or any(type(permission) is not str for permission in permission_ceiling):
            raise SkillExchangeRejected("invalid marketplace permission ceiling")
        scope = uuid4()
        verifier = SkillQuarantine(scope)
        entries: dict[SkillPackagePin, _MarketplaceEntry] = {}
        identities: set[tuple[str, str]] = set()
        for item in archives:
            if type(item) is not tuple or len(item) != 2 or not _valid_pin(item[0]):
                raise SkillExchangeRejected("invalid marketplace archive approval")
            pin, archive = item
            identity = pin.name, pin.version
            if identity in identities:
                raise SkillExchangeRejected("marketplace archive versions must have one approved pin")
            package = verifier.preview_archive(archive, scope=scope, permission_ceiling=permission_ceiling)
            if package.pin != pin:
                raise SkillExchangeRejected("marketplace archive differs from the approved pin")
            entries[pin] = _MarketplaceEntry(package, sha256(archive).hexdigest(), archive)
            identities.add(identity)
        self._entries = MappingProxyType(entries)

    def catalog(self, *, excluding: frozenset[SkillPackagePin] = frozenset()) -> dict:
        pins = sorted(self._entries.keys() - excluding, key=lambda pin: (pin.name, _version_number(pin.version)))
        return {"entries": [
            {"package": package_summary(self._entries[pin].package),
             "archive_digest": self._entries[pin].archive_digest}
            for pin in pins
        ]}

    def approved_archive(self, raw: bytes) -> bytes:
        if type(raw) is not bytes or not 0 < len(raw) <= MARKETPLACE_REVIEW_LIMIT:
            raise SkillExchangeRejected("invalid marketplace review size")
        try:
            value = _decode(raw)
        except (ValueError, RecursionError):
            raise SkillExchangeRejected("invalid marketplace review JSON") from None
        if type(value) is not dict or value.keys() != {"pin", "archive_digest"}:
            raise SkillExchangeRejected("invalid marketplace review fields")
        fields, digest = value["pin"], value["archive_digest"]
        if (type(fields) is not dict or fields.keys() != {"name", "version", "digest"}
                or any(type(field) is not str for field in fields.values())
                or type(digest) is not str or re.fullmatch(r"[0-9a-f]{64}", digest) is None):
            raise SkillExchangeRejected("invalid marketplace review pin")
        entry = self._require_entry(SkillPackagePin(**fields), digest)
        return entry.archive

    def require_approved_entry(self, pin: SkillPackagePin, archive_digest: str) -> None:
        self._require_entry(pin, archive_digest)

    def _require_entry(self, pin: SkillPackagePin, digest: str) -> _MarketplaceEntry:
        entry = self._entries.get(pin)
        if entry is None or entry.archive_digest != digest:
            raise SkillExchangeRejected("marketplace requires an exact approved archive")
        return entry
