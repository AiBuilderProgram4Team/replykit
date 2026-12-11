@FR-FULL-044 @FR-FULL-045 @FR-FULL-046 @FR-FULL-047 @FR-FULL-048 @FR-FULL-049
Feature: Scoped communication help for external agents
  Scenario: Versioned invocation uses the shared runtime
    Given an authenticated synthetic agent and a current grant for an exact contact and capsule
    When the agent requests a supported operation with the matching version and task
    Then the shared Runtime validates the request and returns its typed result
    And an unsupported operation or API version never dispatches to a provider

  Scenario: Scope and revocation survive transport boundaries
    Given a grant for one owner, agent, contact, tool and context revision
    When an external adapter changes any part of that scope or the grant is revoked during execution
    Then the changed invocation or in-flight result is withheld
    And no tool exposes sending, memory writes or skill writes

  Scenario: Local-only mode stays local
    Given an external adapter has only a local synthetic grant
    When it tries a cloud provider or a remote response destination
    Then the request is denied before egress
    And no credentials or raw conversation appear in audit metadata

  Scenario: Discovery and execution use the same approved tools
    Given a versioned client with a limited current grant
    When it discovers and calls a tool through an adapter
    Then discovery offers only authorized supported tools
    And the tool call rechecks authorization before execution

  Scenario: Durable local audit retains minimized events and keeps revocation effective
    Given the local owner configured a private audit database for consent events
    When a grant is issued or revoked
    Then only bounded action and timestamp records survive a restart
    And reopening the audit cannot restore a live grant
    When the database becomes unavailable
    Then a new grant is denied
    And revocation still removes active authority and marks the live audit incomplete

  @FR-FULL-046
  Scenario: An owner revokes the exact generation selected in the current grant review
    Given the trusted local owner reviews active grants for the selected agent and contact
    When the owner revokes the selected grant generation
    Then any in-flight result for that generation is withheld
    And an expired or reissued grant cannot be revoked by the old selection
    And reviewing grants reveals no raw chat, capsule digest or credential

  Scenario: A connector cannot use a region or account without verified support
    Given synthetic connector replay works and real account eligibility remains unknown
    When the route is considered for release
    Then real capability and retention remain unverified
    And linking and publishing require the approved account and separate release authorization

  Scenario: Rehearsal evidence is distinct from comparative results
    Given frozen synthetic cases and five external-agent study arms
    When the evaluator rehearses randomized positions and one-factor ablations without live calls
    Then it reports assignments and privacy gates without fabricating human labels or model quality
    And longitudinal claims require separately verified opt-in outcomes
