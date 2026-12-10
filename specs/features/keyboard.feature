@FR-KBD-001 @FR-KBD-002 @FR-KBD-004 @SEC-001 @SEC-013
Feature: Safe keyboard interaction
  Scenario: Basic keyboard without full access
    Given Full Access is disabled
    When the keyboard opens
    Then basic offline input and keyboard switching work
    And cloud AI is not invoked
  Scenario: Import selected chat text through the keyboard's system paste control
    Given the user has copied a chat excerpt in the host app
    When the user explicitly pastes it into ReplyKit's keyboard
    Then the keyboard shows the excerpt for local assistance
    And the host composer stays unchanged until the user pastes a chosen reply there
    And the excerpt remains temporary to that keyboard document
  Scenario: A late keyboard paste must not enter another draft
    Given the keyboard is receiving an excerpt for the current document
    When the document changes or the keyboard closes before delivery
    Then the late excerpt cannot provide suggestions
  Scenario: Stale reply
    Given a suggestion is bound to conversation A version 3
    When conversation B becomes active
    Then direct insertion is denied
  Scenario: Unknown recipient
    Given current recipient identity cannot be verified
    When the user applies a suggestion
    Then direct insertion is denied
    And explicit copy fallback is offered with a warning
  Scenario: Copy a fresh reply from within the keyboard
    Given the user confirmed a fresh manual conversation excerpt and the keyboard can write to the local pasteboard
    When the user selects a numbered reply and explicitly taps copy
    Then the selected text is copied locally until its expiry
    And the host draft is unchanged until the user pastes
  Scenario: Compare a reply in the keyboard and copy it from the app
    Given the user confirmed a fresh manual conversation excerpt and keyboard pasteboard access is unavailable
    When the user selects a numbered reply in the keyboard
    Then the keyboard identifies the excerpt and the selected reply
    And the keyboard guides the user to select the same reply in the app and copy it explicitly
    And the host draft is unchanged until the user pastes
  Scenario: Run the keyboard's local tone check
    Given the user confirmed the text they want to check
    When the user asks whether the excerpt is too direct
    Then the keyboard shows advice, an observable reason, and a tradeoff
    And the keyboard hides the result when the excerpt is replaced, revoked, or expires
  Scenario: Valid suggestion
    Given recipient and context and draft versions match and the suggestion is unexpired
    When the user explicitly applies it
    Then text is inserted only
    And no send action is performed
