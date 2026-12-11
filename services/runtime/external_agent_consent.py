from collections import deque
from collections.abc import Callable
from dataclasses import dataclass, field, replace
from datetime import datetime, timezone
from hmac import compare_digest
from threading import Lock
from uuid import UUID, uuid4

from services.runtime.external_agent_consent_audit import ConsentAuditEvent, ConsentAuditUnavailable, SQLiteConsentAudit
from services.runtime.external_agent_permissions import (
    LOCAL_EXTERNAL_TOOLS, ExternalAgentGrant, ExternalAgentIdentity, ExternalTool,
)
from services.runtime.harness import _utc_now
from starter.guards import ContextBinding


@dataclass(frozen=True)
class ExternalAgentGrantReview:
    agent_id: str = field(repr=False)
    contact_id: str = field(repr=False)
    tools: tuple[ExternalTool, ...]
    expires_at: datetime
    generation: UUID = field(repr=False)


def _identifier(value: object) -> bool:
    return isinstance(value, str) and 0 < len(value) <= 256 and bool(value.strip())


def _as_utc(value: object) -> datetime | None:
    try:
        if isinstance(value, datetime) and value.utcoffset() is not None:
            return value.astimezone(timezone.utc)
    except (OverflowError, TypeError, ValueError):
        pass
    return None


class LocalAgentConsent:
    def __init__(
        self,
        owner_id: str,
        *,
        max_grants: int = 32,
        max_audit_events: int = 64,
        clock: Callable[[], datetime] = _utc_now,
        audit_store: SQLiteConsentAudit | None = None,
    ) -> None:
        if not _identifier(owner_id):
            raise ValueError("an owner identity is required")
        if any(type(limit) is not int or limit <= 0 for limit in (max_grants, max_audit_events)):
            raise ValueError("consent capacities must be positive integers")
        if audit_store is not None and not audit_store.matches_owner(owner_id):
            raise ValueError("audit owner does not match the consent owner")
        self._owner_id = owner_id
        self._max_grants = max_grants
        self._clock = clock
        self._latest_observed_at: datetime | None = None
        self._grants: dict[tuple[ExternalAgentIdentity, str], ExternalAgentGrant] = {}
        self._audit: deque[ConsentAuditEvent] = deque(maxlen=max_audit_events)
        self._audit_store = audit_store
        self._max_audit_events = max_audit_events
        self._audit_incomplete = False
        self._lock = Lock()

    def _record_audit(self, event: ConsentAuditEvent) -> None:
        if self._audit_store is None:
            self._audit.append(event)
        else:
            self._audit_store.append(event, self._max_audit_events)

    def _observe_clock(self) -> datetime | None:
        try:
            now = _as_utc(self._clock())
        except Exception:
            return None
        latest = self._latest_observed_at
        if now is None or (latest is not None and now < latest):
            return None
        self._latest_observed_at = now
        return now

    def _key(
        self, identity: ExternalAgentIdentity, contact_id: str, binding: ContextBinding, context_digest: bytes,
    ) -> tuple[ExternalAgentIdentity, str] | None:
        if not (
            isinstance(identity, ExternalAgentIdentity)
            and identity.owner_id == self._owner_id
            and isinstance(binding, ContextBinding)
            and all(_identifier(value) for value in (
                identity.agent_id, contact_id, binding.conversation_id, binding.session_id,
            ))
            and type(binding.version) is int and binding.version >= 0
            and type(binding.draft_version) is int and binding.draft_version >= 0
            and type(binding.recipient_verified) is bool
            and isinstance(context_digest, bytes) and len(context_digest) == 32
        ):
            return None
        return identity, contact_id

    def issue(self, grant: ExternalAgentGrant) -> ExternalAgentGrant | None:
        if not isinstance(grant, ExternalAgentGrant):
            return None
        key = self._key(grant.identity, grant.contact_id, grant.binding, grant.context_digest)
        expiry = _as_utc(grant.expires_at)
        if not (
            key is not None and expiry is not None
            and _identifier(grant.consent_version)
            and isinstance(grant.tools, frozenset) and grant.tools
            and all(isinstance(tool, ExternalTool) for tool in grant.tools)
            and grant.tools <= LOCAL_EXTERNAL_TOOLS
            and isinstance(grant.local_providers, frozenset) and 0 < len(grant.local_providers) <= 32
            and all(_identifier(provider) for provider in grant.local_providers)
        ):
            return None
        with self._lock:
            now = self._observe_clock()
            if now is None or now >= expiry or self._audit_incomplete:
                return None
            expired = [scope for scope, current in self._grants.items() if now >= current.expires_at]
            for scope in expired:
                del self._grants[scope]
            if key not in self._grants and len(self._grants) >= self._max_grants:
                return None
            issued = replace(grant, expires_at=expiry, generation=uuid4())
            try:
                self._record_audit(ConsentAuditEvent("issued", now))
            except ConsentAuditUnavailable:
                return None
            self._grants[key] = issued
            return issued

    def grant_reader(
        self,
        *,
        identity: ExternalAgentIdentity,
        contact_id: str,
        binding: ContextBinding,
        context_digest: bytes,
    ) -> Callable[[], ExternalAgentGrant | None]:
        key = self._key(identity, contact_id, binding, context_digest)

        def read() -> ExternalAgentGrant | None:
            if key is None:
                return None
            with self._lock:
                now = self._observe_clock()
                grant = self._grants.get(key)
                if grant is None or now is None:
                    return None
                if now >= grant.expires_at:
                    del self._grants[key]
                    return None
                if grant.binding != binding or not compare_digest(grant.context_digest, context_digest):
                    return None
                return grant

        return read

    def review_grants(self, *, owner_id: str) -> tuple[ExternalAgentGrantReview, ...] | None:
        if type(owner_id) is not str or owner_id != self._owner_id:
            return None
        with self._lock:
            now = self._observe_clock()
            if now is None:
                return None
            active = (grant for grant in self._grants.values() if now < grant.expires_at)
            return tuple(
                ExternalAgentGrantReview(grant.identity.agent_id, grant.contact_id, tuple(sorted(grant.tools)),
                                         grant.expires_at, grant.generation)
                for grant in sorted(active, key=lambda grant: (grant.identity.agent_id, grant.contact_id))
            )

    def revoke_reviewed(self, generation: UUID, *, owner_id: str) -> bool:
        if (type(owner_id) is not str or owner_id != self._owner_id
                or type(generation) is not UUID or generation.version != 4):
            return False
        with self._lock:
            match = next(((key, grant) for key, grant in self._grants.items() if grant.generation == generation), None)
            if match is None:
                return False
            key, grant = match
            now = self._observe_clock()
            latest = self._latest_observed_at
            if latest is not None and latest >= grant.expires_at:
                return False
            self._revoke_locked(key, now)
            return True

    def revoke(self, grant: ExternalAgentGrant) -> bool:
        if not isinstance(grant, ExternalAgentGrant):
            return False
        key = self._key(grant.identity, grant.contact_id, grant.binding, grant.context_digest)
        if key is None:
            return False
        with self._lock:
            if self._grants.get(key) != grant:
                return False
            self._revoke_locked(key, self._observe_clock())
            return True

    def _revoke_locked(self, key: tuple[ExternalAgentIdentity, str], now: datetime | None) -> None:
        del self._grants[key]
        try:
            self._record_audit(ConsentAuditEvent("revoked", now))
        except ConsentAuditUnavailable:
            self._audit_incomplete = True

    def audit_snapshot(self) -> tuple[ConsentAuditEvent, ...]:
        with self._lock:
            if self._audit_incomplete:
                raise ConsentAuditUnavailable("a revocation could not be recorded")
            if self._audit_store is not None:
                return self._audit_store.snapshot(self._max_audit_events)
            return tuple(self._audit)
