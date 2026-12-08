@FR-CTX-001 @FR-CTX-002 @FR-CTX-003
Feature: Authorized context collection
  Scenario: Capture without consent
    Given capture authorization is absent
    When the user requests a snapshot
    Then no screen content is collected
    And manual input is offered
  Scenario: Unknown speaker
    Given a synthetic frame with ambiguous speaker positions
    When the parser returns a snapshot
    Then uncertain speakers are marked unknown
    And the user may correct the parsed context
  Scenario: Repeated text in overlapping frames
    Given two frames share a sequence of messages
    And separate messages contain identical text
    When frames are stitched
    Then only verified overlap is deduplicated
    And ambiguous fragments remain separate
  Scenario: Revocation
    Given an authorized capture session is active
    When consent is revoked
    Then capture stops and transient buffers are purged
    And outstanding requests are invalidated
