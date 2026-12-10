@FR-APP-003 @SEC-004 @SEC-011
Feature: Explicit model reply for a confirmed excerpt
  Scenario: A user approves one prompt
    Given the key is saved and a conversation excerpt remains current
    When the user opens AI Reply
    Then the app shows the exact excerpt and the destination before dispatch
    And canceling or withholding approval sends no excerpt
    When the user approves that excerpt and account scope
    Then the pinned route receives only the approved text after its preflight
    And the app requires an explicit draft selection and copy

  Scenario: A changed scope cannot publish or copy an old draft
    Given a request or draft is bound to one excerpt and credential revision
    When the excerpt expires, is replaced, or revoked, or the credential changes
    Then the old scope is unavailable to the keyboard and app

  Scenario: A permitted model reply is visible from the keyboard
    Given the app generated two typed drafts for the current excerpt
    When the user opens AI Reply from the keyboard
    Then the keyboard shows the model drafts and points to the app for copying by number
    And the keyboard makes no provider request and changes no host draft

  Scenario: Removing a credential clears keyboard drafts first
    Given an authorized key and published drafts in the current excerpt
    When the user removes the credential
    Then the shared drafts are cleared before the credential is removed
    And the user can still type and use the local reply actions
