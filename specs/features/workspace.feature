@FR-APP-002 @FR-CTX-001 @SEC-001
Feature: ReplyKit workspace

  Scenario: A first-time user can find the workflow
    When the user opens the app
    Then they see a Traditional Chinese conversation entry and a usage guide
    And a blank conversation cannot be staged

  Scenario: A user controls which reply is copied
    Given a fresh manually staged conversation
    When the user asks for reply suggestions
    Then two strategies and their tradeoffs are available
    And copying requires the user to choose one strategy
    When the user selects a strategy and explicitly copies it
    Then the selected text is copied for manual paste
    And replacing or revoking the conversation invalidates the suggestions
