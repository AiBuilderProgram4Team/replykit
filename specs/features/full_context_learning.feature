@FR-FULL-014 @FR-FULL-015 @FR-FULL-016 @FR-FULL-017 @FR-FULL-018 @FR-FULL-019 @FR-FULL-020 @FR-FULL-021 @FR-FULL-022 @FR-FULL-023 @FR-FULL-024
Feature: Verified context, learning, decision routing, and skills

  @FR-FULL-014
  Scenario: Use a shared screenshot from the chat app
    Given the user shares one screenshot into ReplyKit from the iOS share sheet
    When the user checks and confirms the selected or corrected OCR text
    Then local reply strategies, an uncertainty-aware explanation, and a draft tone check are available in the sheet
    And copying an explicitly selected reply leaves the original chat draft unchanged until the user pastes

  @FR-FULL-014
  Scenario: A selected share-sheet block keeps its original screenshot source
    Given the user explicitly shares screenshots that contain separate OCR blocks
    When the user selects and confirms one block in the screenshot assistant
    Then review and analysis identify the screenshot and block by share order
    And original uncertain OCR lines are marked in the source description
    And editing an excerpt distinguishes the edited text from the original screenshot
    And no other block is joined automatically

  @FR-FULL-014
  Scenario: Discuss the confirmed screenshot with the on-device model
    Given the user confirmed a screenshot excerpt and the on-device model is available
    When the user asks a follow-up in the share sheet
    Then the model receives only the confirmed excerpt, the question, and recent turns from the same sheet
    And a late answer is discarded after the excerpt changes, the action closes, or the session expires
    And an unavailable on-device model leaves the local tools available without cloud inference

  @FR-FULL-014
  Scenario: Repeated text from different times survives the merge
    Given two authorized frames from one confirmed room that show identical text at different times
    When the context engine collects a new frame in the same session
    Then both observations remain traceable to their distinct sources
    And uncertain overlaps remain separate
    And neither frame is treated as proof of a complete history

  @FR-FULL-014
  Scenario: A room change cannot append to the previous room
    Given an authorized capture session with context for one room
    When a frame appears from a room that has not been confirmed
    Then the frame does not join the earlier room
    And a sender without evidence remains Unknown
    And uncertain OCR and gaps remain visible as uncertainty

  @FR-FULL-014
  Scenario: Each screenshot needs its own room confirmation
    Given the active session has a screenshot preview for a new import
    When the user leaves the screenshot's conversation unconfirmed
    Then the preview cannot join the session
    And confirmation of any earlier screenshot does not apply
    And a later confirmation only permits this import while its session and revision are current

  @FR-FULL-014
  Scenario: A confirmed screenshot overlap extends the last segment
    Given the user imports a screenshot from the same room as the last segment
    When the user confirms the room and identifies the displayed matching boundary lines as the same occurrences
    Then the matched lines retain both source references in one segment
    And unselected occurrences remain distinct in conversation order

  @FR-FULL-014
  Scenario: An uncertain visual break remains visible after joining a screenshot
    Given an imported screenshot contains visibly separated blocks of recognized text
    When the user previews the screenshot and then confirms an exact overlap
    Then the preview and saved segment show that the messages may be discontinuous
    And the coverage report points to the surviving adjacent message IDs
    And it does not claim a complete conversation history

  @FR-FULL-014
  Scenario: Mismatched screenshot boundaries leave the last segment unchanged
    Given the active screenshot preview shows an overlap with different text or speaker evidence
    When the user attempts to append that overlap
    Then the last segment stays unchanged
    And the user can revise the overlap or save the screenshot as a separate segment

  @FR-FULL-014
  Scenario: A selected screenshot segment becomes an editable reply excerpt
    Given the assistant opens conversation import and the user confirms a screenshot belongs to the current Session
    When the user chooses one current segment to use for a reply
    Then the assistant shows the selected text for review and editing
    And the keyboard has no usable context while the selected text awaits confirmation
    And the exact reviewed text becomes available to the keyboard only after explicit confirmation

  @FR-FULL-014
  Scenario: A Session can reuse recognition for its two most recent chosen regions
    Given one active Capture Session and a previously recognized screenshot region
    When a new image has the same selected pixels and full-frame geometry
    Then recognition can reuse those lines without running OCR again
    And the new import has fresh source identities and requires its own room confirmation
    But uncached regions, changed selected pixels or different full-frame geometry require fresh recognition

  @FR-FULL-014
  Scenario: Revocation stops collection and invalidates cached context
    Given a capture session with temporary frames and a pending OCR result
    When the user withdraws capture consent
    Then collection stops
    And late OCR results cannot publish
    And session caches are cleared under the retention policy

  @FR-FULL-014
  Scenario: A backward clock reading ends the current session
    Given a capture session has observed a time later than its latest captured message
    When the clock moves backward to a time after that message but before the last session check
    Then the existing session cannot provide or accept context
    And clock recovery cannot restore the ended session

  @FR-FULL-014
  Scenario: A manual append leaves the session review controls reachable
    Given the user is entering a segment in the active session
    When the user successfully adds the segment
    Then the keyboard dismisses
    And the user can reach the saved messages and review controls

  @FR-FULL-015
  Scenario: Choose or add the local recipient from screenshot review
    Given the user shared a screenshot and ReplyKit has initialized its local People store
    When the user selects an authorized person or enters a new name and confirms the screenshot
    Then the confirmed text is queued for that specific person using the same action
    And the original chat remains in the foreground while the share panel is open
    And selecting the destination does not add its name or local identifier to the model request
    And the app imports the encrypted text to the chosen person on its next activation
    And a revoked grant or a replay of a deleted person cannot restore the conversation

  @FR-FULL-015
  Scenario: Save a confirmed screenshot after viewing the replies
    Given the user analyzed a screenshot without choosing a destination
    When the user opens the results' People controls and explicitly saves to a person
    Then the reviewed text is queued for that person without rerunning inference
    And the same confirmed excerpt cannot silently attach to a second person

  @FR-FULL-015
  Scenario: A screenshot may be analyzed without saving it to a person
    Given the screenshot panel offers an optional People destination
    When the user confirms analysis without choosing a person or cancels before confirmation
    Then no People memory or new person is queued
    And a direct image analysis without a valid transcript cannot create a memory entry

  @FR-FULL-015
  Scenario: Retrieval is scoped and cites stored evidence
    Given same-name contacts with different consent and evidence
    When the authorized contact requests personal memory for a context
    Then retrieved rows cite sources from that contact and context
    And no unconsented record, assumption or other contact is returned as fact

  @FR-FULL-015
  Scenario: Find saved conversation text under one person
    Given a person has authorized local screenshot excerpts, copied replies, and categorized observations
    And another person has similar text in their records
    When the user submits a keyword and optionally selects a category in the first person's records
    Then matching observations show their original source, saved date, and any matching quotation
    And further pages can reach older matches without including any of the other person's records
    And turning off automatic saves leaves records available for review and deletion during their authorized retention period
    And a deleted record or expired or revoked consent cannot appear in a new result page

  @FR-FULL-015
  Scenario: An opted-in person receives a classified local memory
    Given two local people have the same name and separate identifiers
    And automatic memory is authorized for only the first person
    When the user confirms typed text or recognized screenshot text for the first person
    Then accepted model observations are stored only for that person with their categories and verbatim evidence
    And an unsupported quotation, stale authorization or changed person cannot be used to write memory
    And removing the person's authorization removes the retained evidence

  @FR-FULL-015
  Scenario: Only individually confirmed observations appear in confirmed memory retrieval
    Given an authorized person has two locally organized observations and their exact quotations
    When the user confirms one observation
    Then confirmed memory search returns that observation with its source, evidence and confirmation time
    And the other observation is still available for review
    And retracting confirmation removes it from confirmed search while retaining its evidence
    And a stale selection cannot confirm a replacement record or another person's observation

  @FR-FULL-015
  Scenario: Correcting a category retains the observation and its original evidence
    Given an authorized person has an organized observation with its exact quotation
    When the user changes the category of that observation
    Then the original quotation, source, save time and confirmation remain intact
    And search, category review and export use the corrected category
    And changing back to the original category removes the correction
    And stale selections, copied drafts, raw excerpts and other people's observations cannot be reclassified

  @FR-FULL-015
  Scenario: A reply can reference an explicitly selected local observation
    Given a confirmed conversation excerpt and two separately scoped people
    When the user selects one person's confirmed observation in the reply workbench
    Then the workbench shows the person, source, date and quotation alongside a local follow-up question
    And copying the question leaves the source quotation on the device and does not send a message
    And changing the excerpt or leaving the workbench clears the reference
    And expiry, deletion or retraction blocks a later copy

  @FR-FULL-015
  Scenario: Exporting one person's memory requires a confirmed scope and destination
    Given the user is viewing a person with authorized local memory
    When the user confirms export for that person and chooses a Files folder
    Then one complete JSON file contains the active records, sources, dates, quotations and confirmation states for that person
    And the folder receives no conversation data if the consent expires before publication begins
    And a failed write leaves no incomplete file at the final export path

  @FR-FULL-015
  Scenario: Screenshot sharing offers recent authorized people
    Given ReplyKit has a recent person with authorized local memory
    When the user shares a screenshot and chooses that person before confirming
    Then the screenshot panel can queue encrypted summaries and their quotations without opening ReplyKit
    And the next authorized import checks the person's exact consent and revision before saving the record
    And a revoked or replaced selection does not receive the record

  @FR-FULL-015
  Scenario: Forgetting evidence invalidates retrieval and export
    Given a preference derived from a locally indexed observation
    When that evidence is deleted or corrected
    Then dependent knowledge is rechecked
    And deleted material is absent from retrieval, exports and the search index after reopening

  @FR-FULL-015
  Scenario: Forgetting follows the reviewed scope and evidence
    Given an authorized preference and another preference use the same evidence
    When the user asks to remove the first preference
    Then confirmation shows how many current preferences depend on the evidence
    And choosing only the first preference preserves the other preference and their evidence
    And a change to the reviewed dependents requires a fresh confirmation before removing the evidence

  @FR-FULL-015
  Scenario: Evidence correction follows the reviewed dependents
    Given two authorized preferences share the same evidence
    When the user reviews the correction
    Then confirmation shows how many current preferences depend on the evidence
    And a dependent added or changed before confirmation prevents the replacement
    And a fresh confirmation preserves only the preference the user explicitly reconfirms

  @FR-FULL-015
  Scenario: Goal export uses only the authorized conversation
    Given the user has stored a communication goal and evidence for the current conversation
    When the user confirms goal export and selects a Files directory
    Then the export includes the goal, declared source, evidence and expiry for that conversation
    And the preference export format remains unchanged
    And expired or revoked content cannot reach the writer

  @FR-FULL-015
  Scenario: Goal search stays in the authorized conversation
    Given the current conversation and another conversation have similarly worded goals
    When the user searches goals by their wording or declared evidence
    Then only current goals from the authorized conversation appear
    And a corrected or removed goal is reflected in the active results
    And changing the conversation clears the search

  @FR-FULL-015
  Scenario: An outcome review can use an explicitly selected stored goal
    Given the active review is scoped to a conversation with an authorized saved goal
    When the user opens the goal chooser and selects a goal
    Then the review may use only that goal revision under the current consent and time limits
    And editing, deleting or revoking it prevents further evaluation with the stale selection
    And the review still requires observed send and reply evidence to determine an outcome

  @FR-FULL-015
  Scenario: A People review covers the selected saved interaction evidence
    Given one authorized person has complete saved excerpts, confirmed quotations, pending observations and copied drafts
    And another person has similarly worded records
    When the user explicitly requests a review of all saved evidence, one category or one record
    Then the on-device model receives all eligible evidence in that scope with its source and save time
    And a category includes only its individually confirmed literal quotations
    And pending observations, copied drafts and the other person's records are excluded
    And retrospective findings link to the saved sources and never offer a new reply
    And oversized selections fail before presenting a partial review
    And expired, revoked or changed evidence cannot be published

  @FR-FULL-015
  Scenario: A private managed People review requires one-time consent for the exact saved lines
    Given the containing development app has a current pinned managed enrollment with the review capability
    And an authorized person has an eligible saved excerpt in the selected scope
    When the user opens the managed review preview
    Then the provider and the exact outgoing lines are visible before any analysis request
    And cancelling sends no saved lines
    When the user confirms the unchanged preview
    Then only those lines and a new request identifier go to the authorized managed endpoint
    And a response may cite only eligible lines in that request
    And the result is temporary and opens the corresponding local original
    And opening a local review, changing or revoking evidence, or using an enrollment without this capability never dispatches the preview

  @FR-FULL-015
  Scenario: The OpenRouter model chosen in Settings governs People analysis and replies
    Given the private managed enrollment permits review and explicitly permits saved-record replies
    And the OpenRouter catalog has two eligible pinned Azure model routes
    When the user chooses the second model in Settings and confirms one disclosed scope
    Then the selected route receives exactly the approved saved lines with no fallback
    And analysis shows each interpretation and uncertainty separately from its saved evidence
    And a reply uses only one selected record and offers manually copyable alternatives
    And replacing the selection or revoking it cannot publish or copy an old result
    And cancellation, unavailable models and review-only enrollments cannot dispatch a saved-record reply

  @FR-FULL-016
  Scenario: One observation cannot classify a new contact
    Given a new contact with one authorized response
    When relationship evidence is summarized
    Then the contact stays in cold start
    And the response is shown as an observation with its context
    And no personality or relationship score is produced

  @FR-FULL-016
  Scenario: Counterevidence changes only the supported context
    Given a contextual strategy preference tied to multiple observations
    When authorized counterevidence arrives in that context
    Then confidence in that preference may fall
    And the user can inspect its contributing and contrary evidence
    And other contexts are not silently rewritten

  @FR-FULL-017
  Scenario: Accepting a suggestion does not establish an outcome
    Given an accepted suggestion with no independently observed send
    When feedback is evaluated
    Then the outcome remains Unknown
    And it cannot update preference or relationship knowledge

  @FR-FULL-017
  Scenario: Delayed feedback stays bound to an observed send
    Given an observed send with a scoped intent and candidate record
    When authorized feedback arrives that matches the same contact and interaction
    Then review cites the actual feedback and original intent
    And new knowledge requires verified evidence and scope
    But missing or ambiguous feedback leaves the outcome Unknown

  @FR-FULL-018
  Scenario: Missing operation support cannot cause silent provider fallback
    Given a provider verified for Choice but without verified Noul or batch support
    When the runtime requests Noul or a batch of decisions
    Then the operation returns an explicit unsupported or abstain result
    And no unapproved provider receives the request

  @FR-FULL-018
  Scenario: The exact pinned adapter advertises its own top-level operations
    Given synthetic Choice, numeric and Batch adapter bindings
    When a caller reads the capabilities for each exact provider, revision and endpoint
    Then each binding reports the top-level operations and circuit behavior it actually admits
    And an unsupported operation cannot dispatch or consume the account's reserved cost
    And the capability report confers no authority to execute a request

  @FR-FULL-018
  Scenario: The synthetic Decider Batch route uses the common contract and spend gate
    Given the pinned Decider binding advertises Batch and has one dispatch reservation
    When a caller tries an unsupported operation, an incorrect revision, and an authorized Batch
    Then only the authorized Batch reaches its synthetic executor
    And a second authorized Batch cannot dispatch after the reservation is spent

  @FR-FULL-018
  Scenario: A local grounding evaluation is bound to the supplied evidence
    Given an exact local model lease for a claim and selected evidence
    When the pinned model evaluates whether the evidence supports the claim
    Then a supported verdict cites at least one of the supplied evidence IDs
    And an unknown evidence ID, a different model revision or uncertainty yields abstention
    And withdrawal of the lease before completion withholds the verdict

  @FR-FULL-018
  Scenario: Malformed, late or ambiguous decisions fail closed
    Given a decision request with pinned option identities, a deadline and a budget
    When a provider returns mismatched options, misses the deadline or cannot be verified
    Then the runtime does not publish that decision
    And escalation happens only within an independently authorized fallback policy

  @FR-FULL-018
  Scenario: The runtime requires a trustworthy clock to authorize a model result
    Given a pinned request with a current consent deadline
    When the trusted clock is unavailable before dispatch
    Then the runtime returns a scoped denial and makes zero provider calls
    And if the clock becomes unavailable after dispatch the runtime withholds the result
    And the decision gateway retains the spent reservation

  @FR-FULL-019
  Scenario: A deterministic route satisfies a simple request
    Given a task covered by deterministic rules and complete authorized context
    When the runtime selects a route
    Then the task runs without starting a multi-step agent loop
    And the selected route and stop reason can be verified

  @FR-FULL-019
  Scenario: A late or invalid result cannot be applied
    Given a streaming or cached result for one revision and intent
    When the user cancels, the context expires or validation rejects the payload
    Then no stale candidate can be displayed as current or applied
    And execution stops within the configured limits

  @FR-FULL-020
  Scenario: A candidate cannot define the test it must pass
    Given an active champion and a candidate that changes its core or frozen evaluation
    When independent review checks the candidate
    Then the candidate is rejected
    And the champion stays active

  @FR-FULL-020
  Scenario: Activation and rollback preserve traceable approved versions
    Given several proposed strategies tied to the same approved parent
    When one candidate clears frozen quality and safety checks and receives approval
    Then only the approved version can activate
    And runtime can keep serving an authorized snapshot during evolution
    And monitoring can restore a previously approved version without widening permissions

  @FR-FULL-021
  Scenario: A profile narrows policy but never grants permissions
    Given a profile that requests an unavailable provider or broader privacy permissions
    When a user imports or activates the profile
    Then the unauthorized settings cannot take effect
    And authorized profiles still run on the same runtime

  @FR-FULL-021
  Scenario: A shareable profile excludes private memory and supports rollback
    Given a personal profile with an authorized local overlay and pinned skill versions
    When the user exports a shareable copy or restores a prior profile version
    Then the export contains no private memory
    And the restored version is validated against current permission and dependency state

  @FR-FULL-022
  Scenario: Packages are verified before loading offline
    Given a declarative skill package with pinned dependencies and integrity data
    When validation runs without network access
    Then only a compatible package with matching hashes may load
    And unsupported fields and packages with changed files are rejected

  @FR-FULL-022
  Scenario: Skill capability increases need renewed authorization
    Given an approved skill version
    When a candidate adds a declared capability or includes executable instructions
    Then capability increases wait for renewed approval
    And executable behavior cannot load

  @FR-FULL-023
  Scenario: Forking preserves source revision and isolates edits
    Given an imported skill with pinned source, version and license
    When the user forks it and edits the fork
    Then the imported version remains intact
    And the fork retains provenance, compatible dependencies and a rollback path

  @FR-FULL-023
  Scenario: A moved Git reference keeps the original skill acquisition intact
    Given a skill quarantined from an exact Git commit with an approved package digest
    When a tracking reference moves to a different package with the same skill version
    Then the original approval can only read the pinned commit and package
    And the changed package cannot replace the staged version
    And importing identical package bytes again preserves the first acquisition record

  @FR-FULL-023
  Scenario: Repacking a local repository preserves the pinned skill acquisition
    Given a skill quarantined from an exact local Git commit with an approved package digest
    When Git packs the required objects and removes their loose copies
    Then a new import and a checkpoint replay resolve the same approved package
    And a linked, corrupt or oversized required object fails closed
    And the import executes no Git commands or repository hooks

  @FR-FULL-023
  Scenario: Deselecting a staged skill preserves dependency and permission gates
    Given an approved staged skill has a selected dependent
    When the operator deselects the exact skill pin in the same scope
    Then the selection and pending share review stay intact until the dependent is deselected
    And a successful deselection invalidates the pending share review and preserves provenance
    And reopening a checkpoint preserves the deselection
    And restoring a pin requires the exact dependency selections and current permission ceiling

  @FR-FULL-023
  Scenario: A shared archive requires its own recipient approval
    Given a verified declarative share archive and a separate recipient scope
    When the recipient provides an approval for the exact package and capabilities
    Then the archive is verified and staged without filesystem extraction
    And reopening the quarantine requires the recorded acquisition type
    And a malformed archive leaves the previous selection intact

  @FR-FULL-023
  Scenario: Sharing and updates fail closed on private data or added permission
    Given a proposed export with private memory or a skill update with broader permissions
    When the export or update is validated
    Then no private material is shared
    And the previously installed version stays active until required approval and validation succeed

  @FR-FULL-023
  Scenario: An exact installation approval enables local guidance for the authorized owner
    Given a selected declarative skill and a current explicit approval for its exact installation review
    When the host runs a compatible request with a local adapter configured to accept skill guidance
    Then the adapter receives only the selected guidance body and the authorized context
    And the result records the exact skill revision and digest
    And a request body cannot select or install a skill

  @FR-FULL-023
  Scenario: A withdrawn permission invalidates a pending skill result
    Given a request is pinned to the current installed generation and dependency grants
    When a grant is revoked or that generation is removed during execution
    Then the runtime discards the result without falling back to an unapproved path

  @FR-FULL-023
  Scenario: A locally selected archive needs an exact installation confirmation
    Given an opted-in local operator and a user-selected canonical skill ZIP
    When the user requests its archive review
    Then the review returns its verified permissions, provenance, guidance and digest
    And the installed set remains unchanged until a separate confirmation
    And an expired, superseded or already consumed review cannot install the package

  @FR-FULL-023
  Scenario: A skill update compares against the exact installed generation
    Given a skill is installed and a staged candidate has different permissions or capabilities
    When the user reviews the candidate
    Then the preview identifies the installed revision and shows each added and removed permission and capability
    And cancelling keeps the installed version
    And a changed installed generation requires another review before installation

  @FR-FULL-023
  Scenario: A development phone reviews an archive through a private pairing
    Given the development app and local operator share a distinct expiring pairing
    When the user chooses a skill ZIP and explicitly sends it for review
    Then the client verifies the paired HTTPS host and pinned certificate before uploading the selected bytes
    And the operator accepts only the paired peer and exact request authority
    And expiry during upload or validation prevents installation
    And a separate confirmation is required for the exact reviewed archive

  @FR-FULL-023
  Scenario: A paired operator can roll back the latest installed update
    Given the latest install updated one skill and its prior revision fits the current permissions and dependencies
    When the operator requests a rollback review for the current installed generation
    Then the catalog and review show exact current and prior pins without changing the installed skills
    And separate confirmation restores the prior revision in a new generation and preserves other installed pins
    And a stale, expired, consumed or permission-expanding restore cannot publish a generation

  @FR-FULL-023
  Scenario: A paired user can remove one exact installed revision
    Given two independently installed skills and a current generation
    When the user reviews one exact revision and separately confirms removal
    Then the other installed pin remains in the new generation
    And the removed revision's committed history remains available
    And the previous generation's reviews and activation leases are invalid
    And a dependency on the selected revision prevents removal without changing the installed set
    And reinstalling the exact removed artifact requires a fresh archive review and confirmation

  @FR-FULL-023
  Scenario: A paired user explicitly activates one installed skill action
    Given an exact installed pin with a compatible declared action and an active pairing
    When the user reviews its guidance and separately confirms activation
    Then the operator issues a short-lived lease for that exact pin, action and generation
    And the user explicitly runs the action on a confirmed excerpt through the device-local model
    And pairing requests carry identity and approval metadata only
    And expiry, revocation, changed installation or changed context prevent publishing or copying a stale result

  @FR-FULL-023
  Scenario: An operator restarts with an explicitly authorized installed checkpoint
    Given an operator installed two revisions and only previewed a third
    When it shuts down and reopens with the exact checkpoint digest and independently approved original archives
    Then only its committed installation and history are recovered under a fresh generation
    And the old review, pairing and activation grants cannot be used
    And an offered historical revision still requires a separate rollback confirmation

  @FR-FULL-024
  Scenario: A controlled catalog entry can be reviewed and installed through the existing confirmation
    Given a private development operator has pinned compatible standalone archives
    When a paired user looks up a skill and selects its exact listed version
    Then the catalog shows verified package metadata and does not transmit the archive body
    And a changed archive digest or unlisted pin cannot begin a review
    And browsing or reviewing does not install or activate the skill
    And the user can install the reviewed version through separate confirmation

  @FR-FULL-024
  Scenario: A registry entry provides evidence before installation
    Given a controlled registry with versions and evaluation reports
    When a user selects a compatible skill by context, capability or publisher
    Then the listing exposes version, permission, limitation, provenance, license and reproducible evidence
    And installation still requires valid package integrity

  @FR-FULL-024
  Scenario: Revocation removes a skill from eligible installation and execution
    Given an installed skill that a moderated registry withdraws
    When installation or new execution is requested
    Then the revoked version is denied
    And installation is denied if withdrawal occurs after review and before confirmation
    And an active skill requiring the withdrawn revision stops delivering results
    And rollback to a version requiring that revision is unavailable
    And unaffected revisions remain eligible
    And provenance and authorized rollback evidence remain reviewable
    And unrestricted publishing remains gated on verified moderation and revocation

  @FR-FULL-024
  Scenario: An unavailable controlled withdrawal ledger blocks protected operations
    Given a paired development operator with an approved catalog
    When the operator cannot validate its withdrawal ledger
    Then marketplace discovery, installation and execution are unavailable
    And installed package provenance remains reviewable

  @FR-FULL-024
  Scenario: A paired user can report a specific controlled catalog revision
    Given a paired user has an available listing from the controlled catalog
    When the user selects a problem category and explicitly submits the report
    Then the local report queue records the exact pin, archive digest and selected category
    And retrying the same request returns the same receipt
    And choosing a category and cancelling does not create a report
    And reporting cannot install, activate or withdraw a skill
    And a request that includes conversation content is rejected

  @FR-FULL-024
  Scenario: A local operator can explicitly withdraw the exact revision reported
    Given the private queue retains a report for one verified revision
    When the local operator withdraws the revision using that report receipt
    Then the withdrawal ledger records only the report's exact pin and keeps prior withdrawals
    And repeating the decision preserves the same ledger
    And an unknown receipt leaves the ledger unchanged
