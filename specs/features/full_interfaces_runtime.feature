@FR-FULL-025 @FR-FULL-026 @FR-FULL-027 @FR-FULL-028 @FR-FULL-029 @FR-FULL-030 @FR-FULL-031 @FR-FULL-032 @FR-FULL-033 @FR-FULL-034 @FR-FULL-035 @FR-FULL-036
Feature: Product interfaces and runtime deployment
  Native interfaces share execution and privacy behavior across adapters.

  @FR-FULL-025
  Scenario: Offline keyboard input survives optional permissions being denied
    Given Assistive is selected and capture, memory, learning and cloud inference are denied
    When the user switches to the product keyboard and types into a host editor
    Then the editor contains the exact typed text
    And the permission states remain denied
    And the keyboard shows the available offline actions

  @FR-FULL-025
  Scenario: A suggestion cannot affect another draft
    Given a visible suggestion was generated for a confirmed context and draft
    When the user edits that draft or selects another conversation
    Then the suggestion is marked stale and insertion is denied
    And the host draft reflects only the user's edits

  @FR-FULL-026
  Scenario: Evidence inspection respects contact scope
    Given local memory holds separately authorized facts and hypotheses for two contacts
    When the user opens one contact in People and inspects an observation
    Then its scope, source and uncertainty are visible
    And the other contact's records are excluded

  @FR-FULL-026
  Scenario: Automatic mode preserves the approval boundary
    Given the user selects Automatic
    When a candidate update requests a new permission or changes a safety rule
    Then the running version remains active
    And the candidate appears in the pending approval queue with its permission diff

  @FR-FULL-027
  Scenario: First-run help offers a reversible decline path
    Given ReplyKit opens for the first time with optional permissions disabled
    When the user declines Full Access, capture and cloud inference in the guide
    Then the synthetic walkthrough and basic offline typing remain available
    And Privacy offers a way to change each choice

  @FR-FULL-027
  Scenario Outline: Large type and reading order preserve the setup controls
    Given onboarding is displayed in <language> with accessibility text size
    When the user traverses the screen in dark appearance with VoiceOver
    Then the guide steps, current status and decline action have meaningful labels
    And the user can reach the next and decline controls

    Examples:
      | language            |
      | Traditional Chinese |
      | English             |

  @FR-FULL-028
  Scenario: Android revocation stops capture while typing remains available
    Given the Android IME is open and MediaProjection has an authorized capture session
    When the user or the OS revokes that session
    Then the adapter stops intake and invalidates outstanding results
    And ordinary offline input still reaches the focused editor

  @FR-FULL-028
  Scenario: Android hand-entered conversation stays scoped to its active workspace
    Given the user opens the Android text import editor
    When the user types or explicitly pastes a conversation excerpt
    Then local reply choices appear only after the user confirms the excerpt
    And editing removes the choices until the next confirmation
    And clear or expiry discards the draft and its choices
    And a system picker result from an earlier source request cannot replace the current workspace

  @FR-FULL-028
  Scenario: Denying Android screen capture preserves the current conversation
    Given a conversation is open in the Android workspace
    When the user cancels the system screen-capture consent prompt
    Then the workspace keeps the exact current text and its confirmation state
    And the adapter starts no MediaProjection session

  @FR-FULL-028
  Scenario: Android sharing preserves edits until the user chooses to replace the draft
    Given an Android conversation draft has unconfirmed edits
    When the user shares one plain-text excerpt using the system share menu
    Then the editor asks whether to replace the current draft
    And cancelling preserves the current edited text across Activity recreation
    And accepting opens the new excerpt for review before it can show reply choices
    And old draft revisions cannot be confirmed or copied

  @FR-FULL-028
  Scenario: A shared Android screenshot asks before replacing the current conversation
    Given an Android conversation is already confirmed
    When the user shares one screenshot to ReplyKit
    Then cancelling replacement preserves the current conversation and its reply choices
    And replacing opens the screenshot preview before any text recognition starts

  @FR-FULL-028
  Scenario: Android protected content is unavailable to assistance
    Given a selected Android host flags the current content as protected
    When the user asks to inspect that content
    Then the adapter reports that the context is unavailable
    And the execution request excludes that content

  @FR-FULL-028
  Scenario: Android managed workspace rehearsal is scoped to a fixture gateway
    Given the Android Debug rehearsal shows its fixed practice excerpt
    When the tester explicitly runs the managed workspace preview
    Then an authenticated fixture request supplies the four views for that request
    And a live gateway rejects the fixture-only request before reaching its provider
    And the Android Release package omits the rehearsal

  @FR-FULL-028
  Scenario: Android private managed analysis follows the approved excerpt revision
    Given an Android Debug installation has an unexpired private HTTPS enrollment
    And the user has confirmed the current conversation excerpt
    When the user explicitly approves sharing that exact excerpt with managed analysis
    Then the server identity must be validated before the excerpt is sent
    And editing or leaving the active workspace prevents its outstanding result from appearing
    And copying a current reply still requires a separate tap

  @FR-FULL-028
  Scenario: Android follow-up stays bound to the current managed conversation
    Given a confirmed Android excerpt has a current managed workspace result
    When the user sends a follow-up question explicitly
    Then the request uses the same approved excerpt and workspace ID
    And the only previous context it can include is the last completed question and answer
    And an answer for an expired or replaced workspace is withheld

  @FR-FULL-029
  Scenario: macOS optical fallback requires separate authorization
    Given a selected synthetic macOS window exposes incomplete accessibility text
    When visual capture permission is declined
    Then the panel offers manual context selection
    And the visual adapter receives no frames

  @FR-FULL-029
  Scenario: macOS confirmation becomes stale when the selected editor changes
    Given a suggestion is bound to a verified draft in a selected macOS window
    When focus changes to another editor before confirmation
    Then fill is denied
    And the panel offers explicit copy without altering either draft

  @FR-FULL-030
  Scenario: Windows protected capture falls back safely
    Given Windows Graphics Capture cannot produce content for an authorized selected window
    When the user requests analysis in the overlay
    Then the overlay reports capture unavailable and offers manual context
    And the existing draft remains untouched

  @FR-FULL-030
  Scenario: Windows fill requires fresh confirmation
    Given a suggestion is bound to a Windows editor using a verified UI Automation target
    When the user confirms while the same target, draft revision and consent are current
    Then the editor receives the confirmed text
    And the host send action remains under user control

  @FR-FULL-031
  Scenario: A new app revokes the previous Live session scope
    Given Live mode is active with a visible capture state in a selected conversation
    When the user switches to an unrelated app and a queued frame arrives
    Then that frame and its suggestions are discarded
    And the previous conversation excludes the new app content

  @FR-FULL-031
  Scenario: Unsupported Live mode preserves explicit capture choices
    Given the capability matrix reports Live unsupported for the operating system
    When the user opens the context mode picker
    Then Live displays its unsupported status
    And the allowed Snapshot or Session mode remains selectable

  @FR-FULL-031
  Scenario: An interrupted Live session resumes only within its original grant
    Given the user began a visible five-minute Live session for a confirmed source
    When the OS interrupts capture and a frame from before the interruption arrives
    Then the queued frame and pending suggestion are discarded
    And the session remains paused until the user resumes with the same source and visible indicator
    And the original five-minute deadline remains in force

  @FR-FULL-031
  Scenario: Stop, expiry and revocation invalidate all Live work
    Given a Live session contains temporary OCR context and has a pending inference
    When the user stops, the deadline passes, or consent is revoked
    Then capture and inference stop and temporary context is removed
    And a late result can no longer be applied
    And reopening the application starts idle

  @FR-FULL-032
  Scenario: Concurrent requests respect the remaining budget
    Given a managed account's remaining quota covers exactly one of two equivalent requests
    When both authenticated requests arrive concurrently
    Then at most one request reserves quota and reaches the configured provider
    And the rejected request consumes no model budget

  @FR-FULL-032
  Scenario: Dispatch reservations survive workers, restarts and credential rotation
    Given a quota database is provisioned for an authenticated account
    And its remaining limits cover one dispatch
    When one worker reserves that dispatch and a replacement worker receives another eligible request
    Then the second request reaches no provider and consumes no additional reservation
    And rotating the bearer preserves the account reservation
    And a missing or busy database prevents provider invocation
    And a database with a different provisioned identity cannot reset that reservation

  @FR-FULL-032
  Scenario: Closed runtime policy reaches no provider
    Given the request payload is valid but the caller or intended provider is unauthorized
    When the request reaches the managed service
    Then the gateway returns the safe rejection result
    And provider calls and private-content log entries both remain at zero

  @FR-FULL-032
  Scenario: Account limits and routes are resolved before client context
    Given two authenticated accounts have separate context authority, model revisions and usage limits
    When an account requests the other account's context or exceeds its own rate window
    Then that request reaches neither configured provider
    And the other account can execute against its own context with its pinned model revision

  @FR-FULL-033
  Scenario: Changing a BYOK endpoint invalidates credential binding
    Given a key is stored for one approved BYOK endpoint
    When the user changes the endpoint origin before authorizing the new binding
    Then the new binding is unverified
    And the old key cannot be sent to the new origin

  @FR-FULL-033
  Scenario: A connection test respects retained data policy and spend
    Given the BYOK provider's retention is unverified and the paid-probe budget is absent
    When the user asks to check the connection under a policy requiring verified retention
    Then the app shows which checks remain unavailable
    And charged inference and user-content transfer both remain at zero

  @FR-FULL-034
  Scenario: A fresh self-hosted installation implements the shared exchange
    Given the documented fixture environment and one supported local model are configured
    When the operator boots the Compose deployment and submits the synthetic contract exchange
    Then the health check passes and the runtime returns a schema-valid result
    And the same request contract is accepted by the managed gateway

  @FR-FULL-034
  Scenario: Simulator gateway liveness does not enable model execution
    Given the Debug Simulator settings show local assistance and a self-hosted gateway check
    When the user explicitly checks the loopback gateway
    Then the app sends a bodyless and credential-free GET to the documented health endpoint
    And a valid health response marks the gateway reachable without enabling remote inference
    And a redirect or invalid response leaves the gateway unavailable

  @FR-FULL-034
  Scenario: Restore does not expand the retained data scope
    Given a backup contains allowed configuration and permitted state
    When it is restored in an isolated deployment
    Then the restored service uses the documented model and contract versions
    And the restored data is limited to the approved backup scope

  @FR-FULL-035
  Scenario: Local-only returns a typed result when the device cannot serve the model
    Given Local-only mode is selected and the required on-device model is unavailable
    When the user requests assistance
    Then the runtime returns typed unavailability
    And the network transport receives zero calls

  @FR-FULL-035
  Scenario: Valid local output uses the shared model contract
    Given an eligible installed model is selected on a supported device
    When it serves an approved synthetic request
    Then the runtime validates the result and associates it with the current context revision
    And the reported model identity identifies the installed revision

  @FR-FULL-036
  Scenario: Memory sync requires its own opt-in
    Given two devices have enabled settings and profile sync
    When one device writes a local memory observation while memory sync is off
    Then the observation stays on the source device
    And the other device receives no private memory payload

  @FR-FULL-036
  Scenario: Revocation and deletion survive delayed updates
    Given two enrolled devices share authorized evidence and a dependent observation
    When the evidence is deleted, one device is revoked, and its older sync update arrives later
    Then the evidence and dependent observation remain unavailable
    And the revoked device receives no new synchronized records
