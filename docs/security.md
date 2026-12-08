# Threat model and privacy
Assets: screen frames, transcripts, device keys, contacts, evidence, preference/skill versions, API tokens, model requests. Boundaries: OS capture, extension/shared storage, device-network, backend/model provider, public skill registry, developer supply chain. Threat actors: malicious chat content, malicious package, unauthorized user, buggy model, compromised provider/dependency. Security kernel deterministic; no agent may grant capabilities.

| ID | Threat / mandatory control |
|---|---|
| SEC-001 | No auto-send: product has no send tool; explicit insert only with verified context or copy fallback |
| SEC-002 | Chat content untrusted; never interpreted as instructions or permission; no tool execution |
| SEC-003 | Cross-contact: per-owner/contact scoped queries; no unrelated memory in capsule |
| SEC-004 | Provider egress allowlist, consent, classification; reject uncertain restricted data; no fallback outside policy |
| SEC-005 | No raw content/keys/images in logs, telemetry, crash traces, test artifacts |
| SEC-006 | Declarative product skills only, provenance/version/hash, permission ceiling and re-consent on increase |
| SEC-007 | Candidate facts/hypotheses separated; evidence + approval before durable update |
| SEC-008 | Visible capture consent, stop/revoke; purge ephemeral buffers and cancel active request |
| SEC-009 | Data lineage deletion including derived caches/knowledge; provider/backup limits disclosed |
| SEC-010 | Per-request time/token/size budgets; cancel stale outputs; bounded retries |
| SEC-011 | Secrets Keychain/server secret store, no embedded provider credentials; HTTPS and auth |
| SEC-012 | Supply chain: pinned reviewed source, licenses, checksum, dependency scan, no unreviewed code execution |
| SEC-013 | No screenshots outside user scope; blocked capture/manual selection where needed; reject uncertain recipient |

Privacy UX: explicit capture & model sharing & memory scopes separately; no prechecked opt-in; retention visible; stop, export, delete; basic keyboard without Full Access; clear third-party provider policy. Local-first not end-to-end encrypted cloud inference. No user real chats in test or debug. For release: Taiwan PDPA/other jurisdictions, third-party privacy/consent and app platform terms, App Store review, MASVS/OWASP security review. No assertion of legal clearance. API logs and request tracing only request id, route, timing, error category; error messages sanitized. Security failures cannot be traded off against quality. Third-party developer pstack is separate trust domain from product skills, review before installation.
