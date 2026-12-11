# Offline Simulator verification

2026-12-09. Candidate `d7d6b72` on macOS 26.5, Xcode 26.6 (`17F113`) and iOS Simulator 26.5 (`23F77`). All app inputs were synthetic.

## Build and core checks

- **PASS.** `./dev doctor` found Python, Git, Codex, Xcode and the pstack lock. `./dev pstack verify` matched the approved 60-skill pstack tree at `16c0dd4f8ba0b3a56e73216298948df6950f2d55`. `./dev test` passed 120 Python checks. `swift test --package-path apps/ios` passed 50 Swift checks on macOS.
- **PASS.** The unmodified Swift package passed 50 checks with zero failures or skips on an iPhone 13 Pro Simulator. Copy `apps/ios/Package.swift`, `Sources` and `Tests/SpikeCoreTests` into a temporary package directory without the app Xcode project. From there, run `xcodebuild -scheme CommunicationSpike-Package -destination 'platform=iOS Simulator,id=<simulator-udid>' -parallel-testing-enabled NO test`. Vision scanned three in-memory synthetic frames in the Simulator. The scan observed all 12 expected lines. Speaker labels matched 12/12 and transcription had 3 edits over 122 reference characters.
- **PASS.** `xcodebuild -project apps/ios/CommunicationSpike.xcodeproj -scheme CommunicationSpike -configuration Release -destination 'generic/platform=iOS Simulator' build` built the app and extension. `codesign --verify --strict --deep` passed. Both generated Simulator entitlement files contain the same App Group. The embedded keyboard's `Info.plist` declares `RequestsOpenAccess=false`. `xcrun simctl install` and `xcrun simctl launch` started the Release app on a fresh iPhone 13 Pro Simulator.

## User workflow

- **PASS on retry.** The five unmodified `CommunicationSpikeSimulator` UI tests passed without skips on a fresh iPhone 17 Simulator. The first invocation of `apps/ios/Tests/SimulatorUITests/run.sh` exited 65 in `testThirdPartyKeyboardPreviewsButOnlyTypesUserKeys`. The runner removed its result bundle. The retry used the same build and test inputs with a retained result bundle for diagnosis. It checked manual staging, keyboard preview and cancellation, post-revocation typing, explicit copy and paste in the separate Synthetic Chat app, memory opt-in and reopening, Session discard, and the unknown Outcome for an unverified send.
- **PASS across supplemental iPhone 13 Pro replays.** A temporary XCUITest copy built the same app and keyboard sources. It verified explicit copy and paste of the alternate reply and checked that deleting memory evidence removed its dependent preference across relaunch. The Outcome checks covered both an unverified send and a confirmed outcome after selecting the speakers, the two linked lines and both observation switches. The keyboard previewed all three actions without editing the composer. After revocation, the extension typed a letter, inserted a space and deleted it. Switching to the English system keyboard preserved the draft, and a system key appended a second letter.
- **Earlier supplemental failures.** The initial run passed 3/6. The first focused retry passed 1/3. The second keyboard attempt reached the system keyboard menu but failed its space-key lookup. Focused replays then passed the positive Outcome and keyboard cases. The temporary tests used scroll gestures above the keyboard, tapped the switches directly and verified actual typing after the keyboard switch.

## Offline services

- **PASS.** `python -m services.runtime.smoke_gateway` exercised local HTTP. The gateway rejected unauthenticated, malformed, oversized and wrong-scope requests. A valid synthetic result matched the originating request and denied insertion.
- **PASS.** `python -m evaluations.benchmark rehearse` exercised 84 pair assignments across the smoke and development splits. It made zero model calls and used zero human labels. `python -m evaluations.benchmark check-ready` exited 1 with live evidence pending.
- A separate verifier reran `./dev test`, the loopback smoke and the benchmark rehearsal from a clean archive of `d7d6b72`. A separate reviewer checked the reported Simulator core and baseline UI counts against the Xcode logs and mapped the UI replay to the requirements.

## Pending evidence

- U12 remains blocked on effective provider retention, approved live A/B/C/D runs, human blind ratings, and validated sample size and regression thresholds. This run made zero billable calls.
- U13 awaits U12. A single signed iPhone replay remains for the P1 workflow, keyboard lifecycle, on-device timing, and lock and unlock protection. Release policy and approval remain pending. Direct capture has separate hardware requirements. This run used no physical device.

## December 11 iOS 26.5 regression

The full `96a5a04` run finished with 34 UI passes and three failures. A retained iPhone 17 result bundle on `d7e8774` independently replayed all three. The local memory conflict and offline copy and revocation cases passed. The screenshot edit and copy case reproduced a tap in the keyboard area rather than on the settled review button. Explicitly dismissing the editor reached the tone result and exposed a second tap at the preceding settings geometry. The updated test confirms the entered draft and focus transition, waits for settings, then uses the settled native controls.

The corrected screenshot case passed on the same Simulator with no skips and all existing tone, confirmation, removal and copy assertions. The case used a synthetic screenshot and a fixture credential. It made no provider call. This focused result does not replace the full integrated replay.

The subsequent full run for `291e6f0` finished with 36 passes, two failures and no skips. The three previous failures passed in this run. The failures were `testModelReplyNeedsSharingApprovalAndExplicitCopy` and `testSessionCustomRectangleDisclosesBoundsAndExcludesOutsideText`. The runner recorded generic assertion failures and removed its temporary result bundle. Both unchanged methods passed together on an isolated iPhone 17 / iOS 26.5 Simulator using archived `3714285`, with zero skips. The first full run's failure causes remain unidentified.

The runner now keeps the failed synthetic `.xcresult` if Xcode produced one. It still removes the dedicated simulator and build artifacts. A shell fixture reproduced the missing bundle on a failed Xcode run, then verified retention for Xcode and summary failures, cleanup on success, and cleanup when no bundle was created. The native test list and pass criteria are unchanged.

The subsequent `0bf3beb` full replay passed 37 of 38 cases with no skips. Its retained bundle showed the speaker popover still open after the recorded tap on the group member. The old speaker remained checked, covering the quote picker. The Session correction test now waits for the group member's name field, with one retry only if the exact menu option remains hittable. It still checks the saved name, the second of two identical quotes and clearing on stop. The corrected case passed three successive repetitions on iPhone 17 / iOS 26.5 Simulator.

The next full iPhone 17 / iOS 26.5 run passed 35 of 38 cases with no skips, including the corrected group-speaker case. The retained bundle showed offscreen or moving confirmation buttons during screenshot and People text editing. The crop test selected the custom region but did not wait for the picker to commit. Reusing the settled picker helper passed both focused repetitions with the original crop, OCR and room confirmation assertions.

The screenshot editor and the People editor now place a Done Editing control above their scrolling content while a field has focus. It dismisses the keyboard and preserves the text. The associated confirmation stays a separate action. Both native Red cases stopped on the missing Done Editing control. The first corrected focused run passed screenshot editing, review, explicit copy and return, as well as custom crop. The People case dismissed the keyboard and successfully stored real on-device model output. Its provenance assertion required scrolling to the retained record.

A later result reached the People provenance assertion and failed because the file picker tap was obscured by navigation. The UI test now taps the visible portion of the import control. The final People and custom crop replay passed both cases with zero skips. It included the retained source, Files import and OCR, and explicit contact deletion. The screenshot editing and copy case passed on the same application code in the earlier focused run. Unsigned Release Simulator packaging passed. The next complete UI run is tracked separately.

The complete `433f907` candidate passed 181 Swift tests and all 38 native iPhone 17 / iOS 26.5 Simulator UI tests, with zero failures and skips. This includes the group speaker, custom crop, screenshot edit and copy, and People import cases. The unsigned Release Simulator bundle check passed in the same invocation.

The complete People export checkpoint `1a1253b` passed 184 Swift tests, all 39 native iPhone 17 / iOS 26.5 Simulator UI tests without failures or skips, and the unsigned Release Simulator bundle check. The suite includes the People export confirmation and local Files destination. Independent local Files readback for the person JSON and both existing export formats is recorded in [U15 evidence](U15.md). The later Debug skill update preview has its own [focused native replay](U23.md).

The follow-up integration run passed 185 Swift tests and 38 of 39 native iPhone 17 / iOS 26.5 Simulator UI cases. There were no skips. The retained result shows that `testThirdPartyKeyboardPreviewsButOnlyTypesUserKeys` timed out waiting for the Reply control after keyboard installation. Its unchanged isolated native replay passed with zero skips. The independent unsigned Release bundle check also passed. [Signed-device People provisioning](I03.md) is recorded separately.
