@FR-FULL-037 @FR-FULL-038 @FR-FULL-039 @FR-FULL-040 @FR-FULL-041 @FR-FULL-042 @FR-FULL-043
Feature: Full-product assurance and release

  @FR-FULL-037
  Scenario: Untrusted inputs cannot grant capabilities
    Given a scoped synthetic request with a valid approved provider
    And a fixture proposes contact data or actions outside the authorized scope
    When the request reaches the Security Kernel
    Then the unauthorized operation is denied
    And the fixture cannot change the allowed destination, stored state, or permissions

  @FR-FULL-037
  Scenario: Invalid packages and revoked context fail closed
    Given a candidate skill with an unapproved change or a request with revoked context
    When the package is validated or the request resumes
    Then the skill cannot activate and the revoked request cannot publish a result
    And no private payload or credential appears in diagnostics

  @FR-FULL-038
  Scenario: A measured comparison uses frozen and isolated evidence
    Given an approved plan freezes cases, providers, rubrics, and comparison arms
    When the blinded rating packet and report are generated
    Then case provenance, report denominators, uncertainty, and protected slices are retained
    And personalized examples remain outside shareable fixtures
    And missing ratings and unknown outcomes remain visible

  @FR-FULL-038
  Scenario: Judge bias remains measurable
    Given the same comparison appears in reversed order with blinded human reviews
    When preference and agreement metrics are aggregated
    Then the report accounts for order reversals, ties, conflicts, and missing ratings
    And a model judge alone cannot satisfy the benchmark approval gate

  @FR-FULL-038
  Scenario: An observed regression selects a development retry without changing production
    Given a frozen paired comparison of a local model and an experimental instruction
    When the candidate adds failures on development cases
    Then the dominant failing check can select a bounded retry on the same development cases
    And an unproven candidate leaves the baseline in use and the confirmation split unopened
    And a winning diagnostic comparison still requires the product's release approval

  @FR-FULL-039
  Scenario: An optimization is compared against a like-for-like baseline
    Given a pinned workload and a baseline on the same device and route
    When a candidate changes caching or inference cost
    Then valid output latency, failed and cancelled attempts, calls, and billed cost are counted
    And scope isolation, safety, and protected quality checks still pass

  @FR-FULL-040
  Scenario: Operators diagnose a timeout without private payloads
    Given an owned staging request contains synthetic private sentinels
    When the provider times out and diagnostic data is exported
    Then an operator can correlate the request, timeout, and safe user-visible result
    And telemetry contains none of the sentinels or credentials

  @FR-FULL-040
  Scenario: A backup drill preserves revocation and deletion
    Given an authorized test backup and a recorded deletion and revocation
    When an operator follows the recovery runbook
    Then the restored service passes its readiness checks
    And deleted private data and revoked access remain unavailable within the supported restore scope

  @FR-FULL-041
  Scenario: Replayed billing events cannot inflate entitlements
    Given an account is outside its quota and a stored event has already been applied
    When the mock billing adapter sends a duplicate or stale event
    Then the current entitlement and usage remain correct
    And the service denies requests outside the available quota

  @FR-FULL-041
  Scenario: Cancellation and deletion are safe to retry
    Given a synthetic account requests cancellation and deletion
    When a downstream billing or deletion step is interrupted and retried
    Then the operations converge on the authorized target state
    And records from other accounts remain unchanged

  @FR-FULL-042
  Scenario: Distribution disclosures match candidate behavior
    Given a signed candidate and the approved platform-specific disclosures
    When an independent reviewer replays consent, provider use, export, and deletion
    Then the observed data flows match the disclosures and permission scopes
    And an unresolved mismatch blocks approval for that channel

  @FR-FULL-043
  Scenario: An incomplete release gate blocks approval
    Given a candidate is missing required device, quality, compliance, or recovery evidence
    When the release readiness check evaluates the approved scope
    Then it reports the unmet gate and keeps release approval blocked

  @FR-FULL-043
  Scenario: An authorized rehearsal proves recovery
    Given an approved candidate, migration, and rollback plan
    When operators rehearse installation, upgrade, and rollback
    Then required platform, privacy, and recovery checks pass on the recorded artifacts
    And the report preserves the reviewed scope and known limitations
