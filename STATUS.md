# Project status

- Product decisions and specifications: drafted, candidate baseline.
- U00: done. Human accepted the runtime smoke evidence for approved mirror `16c0dd4f8ba0b3a56e73216298948df6950f2d55`. See [U00 evidence](evidence/U00.md).
- U01: done. The offline contract and scope/expiry checks passed independent review and verification. See [U01 evidence](evidence/U01.md).
- U02: done on the manual import and copy-only fallback. The iPhone passed staging, cross-app keyboard use, explicit copy/paste and revoke checks. See [U02 evidence](evidence/U02.md).
- U03: done. Local parser and correction checks passed, with independent Vision replay on fresh synthetic images. See [U03 evidence](evidence/U03.md).
- U04: done. Offline previews, cancellation, explicit copy, revocation and ordinary typing passed on Simulator and were confirmed by the user on the signed iPhone build. See [U04 evidence](evidence/U04.md).
- U05: done. The scoped offline runtime passed independent review and verification. See [U05 evidence](evidence/U05.md).
- U06: done. The authenticated loopback gateway and synthetic AnyJev mapping passed independent verification. See [U06 evidence](evidence/U06.md).
- U07: done. The declarative built-in registry passed independent synthetic verification. All shipped candidates remain unapproved. See [U07 evidence](evidence/U07.md).
- U08: development done after independent Simulator UI replay, offline tests and loopback HTTP. Signed iPhone UI and local Reply timing remain required for P1 release. See [U08 evidence](evidence/U08.md).
- U09: development done. Encrypted local preferences, deletion lineage and Session passed offline tests and independent Simulator UI replay. Hardware lock-state behavior remains in U13. See [U09 evidence](evidence/U09.md).
- U10: development done. Scoped outcome review passed the frozen synthetic cases and independent Simulator verification. The app keeps each review within the Session. See [U10 evidence](evidence/U10.md).
- U11: development done. The offline skill evolution and rollback harness passed independent synthetic verification. Product skill activation requires real evaluation and human approval. See [U11 evidence](evidence/U11.md).
- U12: one authorized OpenRouter synthetic generation passed. The frozen inputs, offline metrics and synthetic rehearsal passed independent verification. The full live benchmark and human blinded ratings remain blocked. See [U12 evidence](evidence/U12.md).
- U13 awaits U12. The consolidated signed iPhone workflow, on-device timing, lock-state protection and release approvals remain pending. Direct screen capture and account-level retention remain unverified.
- The current offline candidate passed all 50 iOS Simulator core tests, the five baseline UI tests on retry, and a Release Simulator build and launch. See [Simulator evidence](evidence/SIMULATOR.md).
- The local iOS 26.5 spike uses explicit manual import. iOS 27 ScreenCaptureKit and ReplayKit need separate hardware evidence. See [ADR-002](docs/adr/ADR-002-manual-context-spike.md).
- `units/state.json` records Unit state. Local benchmark smoke timings do not establish release thresholds or model performance.
