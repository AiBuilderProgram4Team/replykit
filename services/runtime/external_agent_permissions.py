import json
from dataclasses import dataclass, field, replace
from datetime import datetime, timezone
from enum import StrEnum
from hashlib import sha256
from hmac import compare_digest
from uuid import UUID, uuid4

from services.runtime.harness import Authority, Provider
from starter.guards import ContextBinding, may_use_provider


class ExternalTool(StrEnum):
    UNDERSTAND_CONVERSATION = "understand_conversation"
    GENERATE_REPLY = "generate_reply"
    EVALUATE_REPLY = "evaluate_reply"
    COMPARE_STRATEGIES = "compare_strategies"
    EVALUATE_OUTCOME = "evaluate_outcome"
    GET_COMMUNICATION_PREFERENCES = "get_communication_preferences"


LOCAL_EXTERNAL_TOOLS = frozenset({
    ExternalTool.UNDERSTAND_CONVERSATION,
    ExternalTool.GENERATE_REPLY,
    ExternalTool.EVALUATE_REPLY,
})


@dataclass(frozen=True)
class ExternalAgentIdentity:
    owner_id: str = field(repr=False)
    agent_id: str = field(repr=False)


@dataclass(frozen=True)
class ExternalAgentGrant:
    identity: ExternalAgentIdentity = field(repr=False)
    contact_id: str = field(repr=False)
    binding: ContextBinding = field(repr=False)
    consent_version: str = field(repr=False)
    expires_at: datetime
    tools: frozenset[ExternalTool]
    local_providers: frozenset[str]
    generation: UUID = field(default_factory=uuid4, repr=False)
    context_digest: bytes = field(kw_only=True, repr=False)


def fingerprint_context(context: dict) -> bytes:
    canonical = json.dumps(context, sort_keys=True, ensure_ascii=False, allow_nan=False, separators=(",", ":"))
    return sha256(canonical.encode("utf-8")).digest()


def authorize_external_agent(
    *,
    identity: ExternalAgentIdentity,
    tool: ExternalTool,
    contact_id: str,
    binding: ContextBinding,
    context_digest: bytes,
    grant: ExternalAgentGrant | None,
    authority: Authority | None,
    provider: Provider,
    now: datetime,
) -> Authority | None:
    if not (
        isinstance(grant, ExternalAgentGrant)
        and isinstance(authority, Authority)
        and isinstance(identity, ExternalAgentIdentity)
        and isinstance(grant.generation, UUID) and grant.generation.version == 4
        and isinstance(context_digest, bytes) and len(context_digest) == 32
        and isinstance(grant.context_digest, bytes) and len(grant.context_digest) == 32
        and compare_digest(context_digest, grant.context_digest)
        and isinstance(binding, ContextBinding)
        and isinstance(provider, Provider)
        and isinstance(tool, ExternalTool)
        and tool in LOCAL_EXTERNAL_TOOLS
        and isinstance(grant.tools, frozenset)
        and all(isinstance(granted_tool, ExternalTool) for granted_tool in grant.tools)
        and tool in grant.tools
        and isinstance(grant.local_providers, frozenset)
        and isinstance(authority.allowed_providers, frozenset)
        and provider.is_cloud is False
        and authority.restricted_data is False
    ):
        return None

    identifiers = (
        identity.owner_id, identity.agent_id, contact_id, binding.conversation_id, binding.session_id,
        grant.consent_version, provider.provider_id,
    )
    if not (
        all(isinstance(value, str) and value.strip() for value in identifiers)
        and identity == grant.identity
        and identity.owner_id == authority.owner_id
        and contact_id == grant.contact_id
        and binding == grant.binding == authority.binding
        and grant.consent_version == authority.consent_version
        and type(binding.version) is int and binding.version >= 0
        and type(binding.draft_version) is int and binding.draft_version >= 0
        and type(binding.recipient_verified) is bool
    ):
        return None

    allowed = grant.local_providers & authority.allowed_providers
    if not may_use_provider(provider.provider_id, allowed, False, provider.is_cloud, authority.restricted_data):
        return None

    instants = (now, grant.expires_at, authority.expires_at)
    try:
        if any(not isinstance(instant, datetime) or instant.utcoffset() is None for instant in instants):
            return None
        now_utc, grant_end, authority_end = (instant.astimezone(timezone.utc) for instant in instants)
    except (OverflowError, TypeError, ValueError):
        return None
    expires_at = min(grant_end, authority_end)
    if now_utc >= expires_at:
        return None
    return replace(
        authority, expires_at=expires_at, allowed_providers=frozenset({provider.provider_id}), allow_cloud=False,
    )
