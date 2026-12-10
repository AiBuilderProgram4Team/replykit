# System design v0.6 candidate

## Product planes

Native interfaces present capabilities and collect explicit consent. The Context Plane owns acquisition, source evidence, room identity and coverage. The Execution Plane owns routing and typed results. The Learning Plane turns attributed observations into candidate updates. A deterministic Security Kernel checks the authoritative scope at each boundary. The Model Gateway, Skill Registry and Local Data Store are ports with explicitly authorized adapters. Runtime reads approved versions. Evolution builds and tests candidates separately and never changes runtime state before approval.

iOS, Android, macOS and Windows share [domain and evaluation contracts](../specs/contracts/README.md). Capture, keyboard, paste/insert, cryptographic storage and lifecycle remain native platform adapters. Managed, BYOK, self-hosted and on-device inference implement the same provider capability and budget boundary. See [ADR-010](adr/ADR-010-shared-domain-native-adapters.md).

## Boundaries
```mermaid
flowchart TD
  K[Native keyboard] --> C[Local context adapter]
  X[Authorized external Agent] --> I[Versioned communication interface]
  I --> P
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
Capture authorization -> bounded frame -> ROI/change detection -> local OCR boxes -> message parser -> user confirmation (speaker unknown allowed) -> scoped capsule. Snapshot immutable version; contact identity local user-confirmed ID, not display name. Session overlap uses sequence + speaker + timestamp/geometry; repeated identical text not sufficient to dedup. The [coverage record](../specs/contracts/context-coverage.schema.json) binds observation certainty and collection gaps to a single capsule revision. Detect scene changes; reject stale or uncertain context, avoid unrelated notifications/secure content. Version includes session, conversation, draft revision; actual recipient verification not assumed available on iOS. When unverified, only explicit copy with warning; no programmatic insertion. Stop/purge on revocation and session expiry. Do not scroll automatically.

## Runtime
Deterministic router: known action, consent, budget and validated context. Load minimal trusted skill subset; resolve immutable core > scoped preference overlays; no external tools or send access. Use decision provider only for uncertainty (context sufficiency, route, rubric classifications) or candidate comparison; one LLM call for quick reply baseline. Return typed responses with evidence refs, uncertainty, model/skill revision and expiry. Reject schema invalid output, limit retries, cancellation, fail closed. No provider fallback outside explicit authorized set. Parallel/stream where measured benefit; only validated candidates can be applied. Decision probabilities are model-relative, not actual response probabilities. AnyJev score/choice mapping tested per provider; `abstain` is app contract, not guaranteed upstream.

## Learning
Evidence event trail with scoped IDs, source refs, provenance, consent, timestamps and deletion lineage. Store observed facts separately from hypotheses; preference proposals from explicit edits/reasons, no inferred final sent message. Match actual outgoing observation and subsequent replies, correct contact, temporal ordering, no conflicting observations. Outcome: intention achieved / not achieved / ambiguous / unknown with evidence; no causal claim. Baseline per contact + situation only with sufficient samples; no-response missing not negative. Never explore risky strategies in real conversations. Most feedback updates personal overlay, not core skills.

Offline evolution: attribution (context/parser, routing, retrieval, preference, skill, evaluator, unknown); patch mutable region only; immutable core and evaluation held out; compare candidates vs champion and baseline, randomized order judge + human; privacy checks deterministic. Versioned registry, shadow eval, manual approval default Assisted; rollback. Skills curator merge/split/archive only after regression. No arbitrary scripts or network in product skills. Runtime read approved snapshot only. Engineering skills entirely separate.

## Data / deployment
See data.md and security.md. U06 serves the loopback development path. U32–U35 own managed, BYOK, self-hosted and on-device support. Use the actual capability and policy for the approved route on each request. If a route fails, abstain or use only the fallback explicitly authorized for that request. Separate device control, billing and inference. Record endpoint-specific retention evidence before any retention claim.

| Deployment | Execution and authentication |
|---|---|
| Local-only | The device runs its local adapter without a service account or HTTP request. A missing local model leaves the feature unavailable. |
| Self-hosted | The operator provides the API origin and credentials. The service uses the versioned execution contract and the operator's configured provider. |
| Managed | ReplyKit authenticates the account. The gateway resolves the authorized route and quota server-side, independently of any conversation payload. |

BYOK specifies who controls the model provider credential. Account credentials and provider credentials serve separate boundaries.

## External communication interfaces

The Communication Intelligence Core is the existing application boundary around the Runtime Harness, Security Kernel, Model Gateway and scoped read ports. HTTP, MCP, SDK clients and platform connectors are adapters. Each invocation resolves the authenticated owner and agent, an explicitly authorized contact, the exact context binding, the tool, expiry and current consent before dispatch and before returning results. MCP transport authorization establishes client identity. The existing security checks determine access to a conversation, memory or model. An external Agent never receives a direct data store or a send capability. See [ADR-011](adr/ADR-011-communication-intelligence-interfaces.md).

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
