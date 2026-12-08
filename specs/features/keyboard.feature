@FR-KBD-001 @FR-KBD-002 @FR-KBD-004 @SEC-001 @SEC-013
Feature: Safe keyboard interaction
  Scenario: Basic keyboard without full access
    Given Full Access is disabled
    When the keyboard opens
    Then basic offline input and keyboard switching work
    And cloud AI is not invoked
  Scenario: Stale reply
    Given a suggestion is bound to conversation A version 3
    When conversation B becomes active
    Then direct insertion is denied
  Scenario: Unknown recipient
    Given current recipient identity cannot be verified
    When the user applies a suggestion
    Then direct insertion is denied
    And explicit copy fallback is offered with a warning
  Scenario: Valid suggestion
    Given recipient and context and draft versions match and the suggestion is unexpired
    When the user explicitly applies it
    Then text is inserted only
    And no send action is performed
