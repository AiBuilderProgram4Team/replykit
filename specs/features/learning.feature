@FR-APP-001 @FR-MEM-001 @FR-REL-001 @FR-SKL-001 @SEC-007 @SEC-009
Feature: Evidence-driven learning
  Scenario: Selection is not proof of sending
    Given a reply was selected but actual sent text was not observed
    When later interaction is analyzed
    Then no outcome learning is applied
  Scenario: Observed response
    Given actual sent text and a subsequent reply are reliably matched to the same contact
    When outcome is evaluated
    Then the observation and original goal are recorded with limitations
    And no causal claim is made
  Scenario: No reply observed
    Given no subsequent response is visible
    When outcome is evaluated
    Then outcome is unknown rather than negative
  Scenario: Deletion
    Given a memory depends solely on an evidence item
    When the evidence item is deleted
    Then derived memory and cached copies are invalidated
  Scenario: Skill regression
    Given a candidate improves new cases but fails a protected regression or privacy test
    When it is evaluated
    Then the champion remains active
  Scenario: User inspects a learning proposal
    Given a candidate preference has evidence and a conversation scope
    When the user opens the Agent management screen
    Then its evidence and approval status are visible
    And the user may reject or remove it
