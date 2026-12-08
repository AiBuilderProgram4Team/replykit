from dataclasses import dataclass
from datetime import datetime
from typing import FrozenSet


@dataclass(frozen=True)
class ContextBinding:
    conversation_id: str
    session_id: str
    version: int
    draft_version: int
    recipient_verified: bool


@dataclass(frozen=True)
class Suggestion:
    binding: ContextBinding
    expires_at: datetime


def may_insert(suggestion: Suggestion, active: ContextBinding, now: datetime, explicitly_applied: bool, consent_active: bool) -> bool:
    return (
        explicitly_applied and consent_active
        and suggestion.binding.recipient_verified and active.recipient_verified
        and suggestion.binding == active
        and now < suggestion.expires_at
    )


def may_use_provider(provider: str, allowed: FrozenSet[str], cloud_allowed: bool, is_cloud: bool, restricted_data: bool) -> bool:
    return provider in allowed and not restricted_data and (cloud_allowed or not is_cloud)


def may_read_memory(active_conversation: str, memory_conversation: str, authorized: bool) -> bool:
    return authorized and active_conversation == memory_conversation


def may_learn_outcome(actual_send_observed: bool, response_observed: bool, same_conversation_verified: bool, consent_active: bool) -> bool:
    return all((actual_send_observed, response_observed, same_conversation_verified, consent_active))


def may_promote_skill(core_unchanged: bool, old_permissions: FrozenSet[str], new_permissions: FrozenSet[str], all_gates_pass: bool, approved: bool) -> bool:
    return core_unchanged and new_permissions <= old_permissions and all_gates_pass and approved
