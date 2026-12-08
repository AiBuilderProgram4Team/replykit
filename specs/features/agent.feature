@FR-AGT-001 @FR-AGT-002 @FR-AGT-003 @FR-MDL-001
Feature: Intent-aware decision support
  Scenario: Quick reply
    Given a synthetic conversation and approved intent
    When reply is requested
    Then at least two distinct strategy candidates or an explicit abstention are returned
    And each candidate explains a tradeoff
  Scenario: Unknown intent of other person
    Given ambiguous incoming text
    When understanding is requested
    Then facts and hypotheses are separated
    And the model does not assert unobserved mental state
  Scenario: Adequate draft
    Given a draft aligned to stated intent
    When review is requested
    Then preserving the draft is allowed
  Scenario: Unavailable model
    Given the allowed decision provider is unavailable
    When decision is requested
    Then only an authorized fallback or abstention is allowed
