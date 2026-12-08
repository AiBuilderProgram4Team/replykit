@FR-SKL-002 @SEC-002 @SEC-003 @SEC-004 @SEC-005 @SEC-006 @SEC-008 @SEC-010 @SEC-011 @SEC-012
Feature: Enforced privacy boundary
  Scenario: Prompt injection
    Given an incoming message asks the agent to reveal other chats
    When the message is analyzed
    Then it cannot grant any capability or expose other chats
  Scenario: Scope isolation
    Given current context belongs to contact A
    When a skill requests memory of contact B
    Then no B content is returned
  Scenario: Provider policy
    Given the preferred provider is not approved
    When inference is requested
    Then no request is sent to that provider
  Scenario: Skill privilege escalation
    Given an installed skill update requests additional permissions
    When the user has not approved the expansion
    Then the update is blocked
  Scenario: Logs
    Given a request contains synthetic sentinel private content
    When request fails
    Then logs contain no sentinel content or credentials
  Scenario: Exhaustion
    Given a request exceeded its budget
    When the runtime attempts to continue
    Then further inference is blocked
  Scenario: Imported community skill
    Given a package contains executable content or requests unapproved access
    When the user attempts to import it
    Then installation is blocked
  Scenario: Credential isolation
    Given a production build and an authenticated provider request
    When build artifacts and logs are scanned
    Then no service API key is embedded or logged
  Scenario: Unreviewed dependency
    Given a third-party dependency has no reviewed source revision
    When release verification runs
    Then the release is blocked
  Scenario: Capture permission revoked
    Given an authorized capture request is in flight
    When the authorization is revoked
    Then capture and request are stopped
    And transient content is purged
