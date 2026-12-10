# Hard invariants
INV-DATA-001 scope isolation; 002 facts != hypotheses; 003 observed send required; 004 deletion lineage; 005 skill no privilege escalation; 006 stale context denied; 007 no persisted raw frames default. INV-BE-001 sanitized logs; 002 expiry/cancel; 003 schema validation; 004 no unauthorized fallback; 005 tool denial; 006 secrets not embedded; 007 unavailable provider abstain/authorized fallback. Map to SEC IDs and BDD. Tests must fail on violation; cannot override via skill or model. `starter/guards.py` is a narrow reference, not full security kernel.

| Invariant | Enforced outcome | Acceptance coverage |
|---|---|---|
| INV-EXT-001 | Capture, Memory, Learning and Cloud Inference require independent consent. Revocation cancels that scope and clears temporary data. | U14, U26, U27, U31 |
| INV-EXT-002 | Unconfirmed OCR, unknown speaker, incomplete coverage and model hypotheses retain distinct states. Only verified sends can enable outcome-derived updates. | U14, U16, U17 |
| INV-EXT-003 | Profiles and imported Skills cannot increase capabilities. Private preferences and conversation evidence are excluded from export; an increased grant requires explicit approval. | U21–U24 |
| INV-EXT-004 | Provider selection checks verified capability, approved retention, actual route, scope and budget. Local-only requests cannot leave the device. | U18, U19, U32–U35 |
| INV-EXT-005 | Sync is opt-in by data class. A deleted or revoked scope cannot return after restore, replay or conflict resolution. | U15, U36, U42 |
| INV-EXT-006 | Runtime consumes approved versions. Candidate updates, learned hypotheses, third-party packages and health telemetry are separated from activation and raw private data. | U20, U24, U37, U40 |
| INV-EXT-007 | External calls require a current grant for the authenticated owner, agent, tool, contact, capsule contents and version, consent and expiry. Reissued grants have new generations. Revocation or scope change prevents further dispatch and delivery of in-flight results. | U44–U48 |
| INV-EXT-008 | External adapters expose typed advice only. Send, raw data export, memory and skill writes, and credential forwarding are unavailable. Local-only rejects remote ingress and provider egress. Audit metadata excludes raw content and credentials. | U44–U49 |
| INV-EXT-009 | Synthetic runs, held-out comparisons, human ratings and longitudinal observations are distinct evidence. A missing observation remains unknown. Counterfactual or comparative benefit requires evidence. | U49 |
