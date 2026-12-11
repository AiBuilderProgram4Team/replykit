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

  Scenario: Send an edited excerpt in the private managed pilot
    Given the device holds a live session that explicitly permits confirmed excerpts
    When the user edits the recognized text and confirms the visible provider disclosure
    Then one request contains exactly the final edited text
    And the Gateway sends only that text to the pinned model and returns the four workspace sections
    And a blank, oversized, unconfirmed or newly edited excerpt never reaches the provider

  Scenario: Compare model-selected replies and interpretations in the private pilot
    Given the user confirmed the excerpt and approved the indicated provider
    When the managed workspace returns validated model output
    Then each reply option shows a copy-ready message and a conditional recipient reaction
    And the tradeoff is available on demand
    And the understanding page shows each interpretation with evidence and uncertainty
    And copying an option copies the message alone

  Scenario: Choose the language for suggested replies
    Given the managed screenshot preview offers Traditional Chinese, English and the conversation language
    And Traditional Chinese is selected on first use
    When the user selects English and confirms the screenshot
    Then the managed inference asks for English reply options and reactions
    And the screenshot transcript remains in its original language
    And the selected language is remembered on the device

  Scenario: Ask a follow-up in the screenshot workspace
    Given the private pilot has a current managed workspace for a confirmed excerpt
    When the user enters a question and explicitly sends it
    Then the request includes that exact excerpt, the question and at most one bounded prior exchange
    And the AI answer appears in the same discussion
    And changing or revoking the workspace prevents the old follow-up from being displayed

  Scenario: A managed follow-up that repeats the question is unanswered
    Given the user asks a question about a confirmed managed screenshot workspace
    When the model only repeats a question ending in a question mark or an unpunctuated longer question
    And the answer changes only casing, spacing, width or enclosing quotes
    Then the Gateway returns an unanswered error without including the repeated question
    And the app keeps the question editable, with no assistant turn or repeat dispatch
    And the attempted dispatch still counts against the current allowance
    And a new authorized follow-up can return a real answer, including a short confirmation

  Scenario: Confirm an image for direct vision analysis
    Given an iPhone has the explicitly provisioned private image scope
    When the user shares one screenshot to ReplyKit
    Then ReplyKit previews the JPEG that would be sent and identifies the provider
    And it does not require editing recognized text
    When the user confirms the displayed image
    Then only that image goes to the verified Azure vision route
    And a subsequent question uses the bound transcript the model read from that image

  Scenario: Renew expired access while opening an enrolled private screenshot action
    Given the device has open-ended private Demo enrollment with a running pinned HTTPS Gateway
    And its short-lived access has expired
    When the user opens ReplyKit from the screenshot share sheet
    Then the Gateway renews access while preserving usage and the configured dispatch cap
    And ReplyKit shows the managed screenshot preview
    And no screenshot reaches a model before the user confirms it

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

  Scenario: Hide literal writing instructions from the requested follow-up draft
    Given the user asks an on-device or BYOK follow-up with explicit drafting instructions
    When the model repeats the full request in the proposed draft
    Then the panel withholds that draft from copying and follow-up history
    And it displays any separate usable answer with a missing-draft notice
    But if the answer is also an exact copy of the instructions then no turn is stored
    And explicitly quoted recipient text can still be copied as a draft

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
