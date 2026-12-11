# Verification & definition of done
`./dev doctor` checks prerequisites, `./dev test` runs offline unit and structural checks, and `./dev next --all` lists units whose dependencies are complete. `./dev status` reports waiting dependencies and external blockers. `./dev verify offline` also validates the installed pstack tree. `./dev verify ios` runs the Swift package tests. `./dev verify ios-simulator` adds the full Simulator UI and Release Simulator bundle checks. The owning unit specifies Simulator, device, provider and release checks and records their outcomes separately. CI covers the offline baseline.

`./dev verify ios-simulator-case testLocalSessionKeepsUnconfirmedRepeatedLines` replays a named `OfflineFlowUITests` method on a fresh Simulator. Pass additional method names to replay them together. Record focused and full suite results separately.

`./dev verify ios-marketplace` starts an isolated loopback operator with synthetic skill archives and replays exact-version withdrawal and explicit issue reporting on a fresh iPhone Simulator.

`./dev verify gateway` runs both synthetic HTTP checks on loopback. `./dev verify self-host` uses Docker Compose to replay that contract across container startup and recreation. Both use fixture providers.

`./dev verify external-agents` runs the locked offline checks, the fixture SDK tests using Node 26 and the frozen external-agent rehearsal. The synthetic endpoints must not be used for live provider or private conversation evidence.

TDD red→green→refactor, record the failed test before implementation. Map BDD scenarios to requirements and validate contracts at producer and consumer. Test iOS behavior in Simulator first using only synthetic chats. Require physical iPhone evidence for hardware-dependent behavior such as capture permissions, signing and App Group behavior across lock, data protection and on-device timings when acceptance depends on it. Combine overlapping hardware checks in one signed-candidate replay. Record Simulator and physical outcomes separately.

Keep AI eval separate from deterministic correctness. Freeze the test split, evaluator and rubric versions, and baseline. Store redacted results with sample counts, failures, latency p50/p95, cost, judge order randomization and human review. No content logs or private fixtures. Never weaken tests to pass. Review the diff, run relevant pstack skills and verify from a clean worktree. Run integration tests after integrating changes.

For an optimization on any surface, compare the current version and candidate under the same inputs and conditions. Select the outcome before testing, such as task completion, OCR coverage, latency or resource use. Reproduce a regression, change the suspected cause and rerun the comparison. Keep or restore the verified baseline when the candidate does not improve the target outcome or misses a required gate. Record the result and remaining uncertainty. Skill promotion and paid or production experiments still require their existing approvals.

A routine Unit can be marked done when required artifacts and actual checks pass and an independent reviewer and verifier record their verdicts against the candidate. Another agent can fill these roles. The builder cannot approve its own work. Missing required evidence leaves the Unit blocked, including when a required device or credential is unavailable. If independent review is unavailable, leave acceptance pending human review.

Human approval is required for the exact U00 dependency revision and invocation evidence, security or privacy policy changes, new data access or paid resources, major scope or architecture decisions, product skill promotion, irreversible operations and release. Keep the human tasks explicitly named in Unit scope or acceptance, including product confirmation and evaluation labeling. Routine implementation of already-approved controls follows the independent review rule above. Use the evidence template and keep real verification separate from mocks.

Definition of done: trace IDs, tests, contract compatibility, no new dependency/security violations, actual evidence, no unrelated changes, status and reviewer. Security and policy gates are hard; uncertainty is explicit. Proposed numerical gates reviewed before measurement.
