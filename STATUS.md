# Project status

- Product decisions and specifications: drafted, candidate baseline.
- U00: done. Human accepted the runtime smoke evidence for approved mirror `16c0dd4f8ba0b3a56e73216298948df6950f2d55`. See [U00 evidence](evidence/U00.md).
- U01: done. The offline contract and scope/expiry checks passed independent review and verification. See [U01 evidence](evidence/U01.md).
- U02: device build, installation and launch passed. The real-device staging failure was fixed and the physical store passed write, read, protection and revoke probes. The normal candidate and Synthetic Chat fixture are installed. Cross-app shared state and copy-only UI still need physical verification. U03 and U04 remain gated by U02. See [U02 evidence](evidence/U02.md).
- U05: done. The scoped offline runtime passed independent review and verification. See [U05 evidence](evidence/U05.md).
- U06: done. The authenticated loopback gateway and synthetic AnyJev mapping passed independent verification. See [U06 evidence](evidence/U06.md).
- U07: done. The declarative built-in registry passed independent synthetic verification. All shipped candidates remain unapproved. See [U07 evidence](evidence/U07.md).
- U03–U04 and U08–U13 remain dependency-gated by U02. Physical capture, App Group and keyboard lifecycle, live providers, account-level retention, AI evaluation and release were not verified.
- The local iOS 26.5 spike uses explicit manual import. iOS 27 ScreenCaptureKit and ReplayKit need separate hardware evidence. See [ADR-002](docs/adr/ADR-002-manual-context-spike.md).
- `units/state.json` records Unit state. Local benchmark smoke timings do not establish release thresholds or model performance.
