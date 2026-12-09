# System design v0.6 candidate

## Boundaries
```mermaid
flowchart TD
  K[Native keyboard] --> C[Local context adapter]
  A[Main app / authorized capture] --> C
  C --> P[Privacy + scope gate]
  P --> R[Stateless runtime harness]
  R --> D[Decision provider port]
  R --> G[Generation provider port]
  R --> V[Validated result]
  V --> K
  C --> S[(Local scoped store)]
  S --> P
  V --> E[Opt-in evidence]
  E --> L[Offline evolution harness]
  L --> Q[Independent evaluation + approval]
  Q --> S
```
Native SwiftUI main app, UIKit keyboard extension, Swift core/ports. ScreenCaptureKit iOS 27 candidate; ReplayKit/Broadcast alternative subject to OS requirements, manual share fallback. Capture and OCR via permitted live process (verify via device; main app may be suspended); App Groups only shared container, not RPC. Keyboard must not depend on main app running. Keyboard uses authorized network with Full Access, otherwise local basic input. Use a bounded atomic snapshot + expiry; avoid full DB in keyboard; capability-scoped copies, purge. Capture source retains no raw frame by default; crop/redact local before external inference. For iOS 27 API availability validate SDK, device, App Store policy and lifecycle. No claim of automatic access to other app's UI tree. Android later: Kotlin, InputMethodService, MediaProjection, OCR, same contracts; no Accessibility dependency by default. Desktop later.

Backend: Python 3.11+, FastAPI/Pydantic, modular monolith, stateless context capsules, HTTPS, auth/rate limiting, provider allowlist, cancellation, bounded retries, no content logging or raw chat persistence. Local preferences use private SQLite with authenticated encryption and an iOS Keychain key. The keyboard reads the separate transient App Group snapshot. See [ADR-003](adr/ADR-003-local-preference-storage.md). PostgreSQL only account/billing if needed. Docker later U06. No Redis/K8s/agent framework unless measured need.

## Context pipeline
Capture authorization -> bounded frame -> ROI/change detection -> local OCR boxes -> message parser -> user confirmation (speaker unknown allowed) -> scoped capsule. Snapshot immutable version; contact identity local user-confirmed ID, not display name. Session overlap uses sequence + speaker + timestamp/geometry; repeated identical text not sufficient to dedup. Detect scene changes; reject stale or uncertain context, avoid unrelated notifications/secure content. Version includes session, conversation, draft revision; actual recipient verification not assumed available on iOS. When unverified, only explicit copy with warning; no programmatic insertion. Stop/purge on revocation and session expiry. Do not scroll automatically.

## Runtime
Deterministic router: known action, consent, budget and validated context. Load minimal trusted skill subset; resolve immutable core > scoped preference overlays; no external tools or send access. Use decision provider only for uncertainty (context sufficiency, route, rubric classifications) or candidate comparison; one LLM call for quick reply baseline. Return typed responses with evidence refs, uncertainty, model/skill revision and expiry. Reject schema invalid output, limit retries, cancellation, fail closed. No provider fallback outside explicit authorized set. Parallel/stream where measured benefit; only validated candidates can be applied. Decision probabilities are model-relative, not actual response probabilities. AnyJev score/choice mapping tested per provider; `abstain` is app contract, not guaranteed upstream.

## Learning
Evidence event trail with scoped IDs, source refs, provenance, consent, timestamps and deletion lineage. Store observed facts separately from hypotheses; preference proposals from explicit edits/reasons, no inferred final sent message. Match actual outgoing observation and subsequent replies, correct contact, temporal ordering, no conflicting observations. Outcome: intention achieved / not achieved / ambiguous / unknown with evidence; no causal claim. Baseline per contact + situation only with sufficient samples; no-response missing not negative. Never explore risky strategies in real conversations. Most feedback updates personal overlay, not core skills.

Offline evolution: attribution (context/parser, routing, retrieval, preference, skill, evaluator, unknown); patch mutable region only; immutable core and evaluation held out; compare candidates vs champion and baseline, randomized order judge + human; privacy checks deterministic. Versioned registry, shadow eval, manual approval default Assisted; rollback. Skills curator merge/split/archive only after regression. No arbitrary scripts or network in product skills. Runtime read approved snapshot only. Engineering skills entirely separate.

## Data / deployment
See data.md and security.md. Managed default (U06 local development same service), BYOK/self-host future; no automatic alternative model if policy not met. AnyJev local experiment, OpenRouter Jev live only after policy verification and opt-in. No hosted GPU until comparison demonstrates need. Separate device control plane from inference; model providers may retain data under their policies, no blanket ZDR claim.

## ADR candidates
- ADR-001 native iOS first, shared contract rather than cross-platform UI; gate U02.
- ADR-002 no Beeper/Telegram dependency; user-driven capture, fallback import.
- ADR-003 local private data, stateless inference; explicit provider policy.
- ADR-004 replaceable decision provider; benchmark before promotion.
- ADR-005 versioned skills with immutable core and independent eval.
- ADR-006 observed outcomes not reward; contact-level scope.
- ADR-007 pstack actual install + Codex, contract/test-first.
- ADR-008 ordinary CRUD + deletable learning events, not full event sourcing.
- ADR-009 product license/hosting/OS minimum unresolved, human approval before release.
