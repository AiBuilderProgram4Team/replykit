@FR-APP-003 @SEC-004 @SEC-011
Feature: Explicit model reply for a confirmed excerpt
  Scenario: Try the managed flow without a provider key
    Given a development device has a short-lived ReplyKit test session and no BYOK credential
    And the confirmed screenshot contains the supported practice excerpt
    When the user reviews and authorizes sending that excerpt to the ReplyKit test service
    Then the authenticated gateway returns two visibly labeled test replies
    And the user can copy a selected reply back to the original chat
    And a different excerpt, session expiry, or cancellation blocks transmission or discards the response

  Scenario: Review real managed inference for an authorized practice excerpt
    Given a development device has an explicitly provisioned live test session
    And the service has a separately approved budget and eligible provider route
    When the user reviews the excerpt and the designated model recipient and confirms submission
    Then the service may dispatch the supported practice excerpt to the pinned model
    And the assistant labels the results as model-generated only when the Gateway returns a validated live result
    And a failure must surface without replacing it with a fixture response

  Scenario: Choose OpenRouter in the iOS screenshot panel
    Given the user has separately set up a dedicated capped screenshot-assistant key
    And they confirmed an edited excerpt in the screenshot panel
    When the user requests an AI reply or a cloud follow-up
    Then the panel previews the exact text and conversation turns that would be shared
    And it identifies OpenRouter, the pinned Azure model, and the cost ceiling
    When the user explicitly approves that request
    Then the approved text uses the existing model privacy and budget checks
    And dismissal, expiry, an excerpt edit, or a key change invalidates pending results and copies
    And existing local tools remain available if the route fails

  Scenario: Withhold cloud consent in the screenshot panel
    Given the screenshot panel displays the exact material for review
    When the user dismisses the confirmation or opens an on-device action instead
    Then no cloud request sends the excerpt, question, or previous turns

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
