# Project status

- Product decisions and specifications: drafted, candidate baseline.
- U00: done. Human accepted the runtime smoke evidence for approved mirror `16c0dd4f8ba0b3a56e73216298948df6950f2d55`. See [U00 evidence](evidence/U00.md).
- U01: done. The offline contract and scope/expiry checks passed independent review and verification. See [U01 evidence](evidence/U01.md).
- U02 and U05: ready. Later Units still depend on those branches of work.
- iOS capture, App Groups, keyboard lifecycle, real provider calls, policy/legal review, calibration, latency, distribution: not tested.
- Scope changes: iOS 27 ScreenCaptureKit is a spike candidate, ReplayKit / manual share fallback. No guarantee of cross-app capture in every OS/app configuration. No raw image upload by default. No Telegram/Matrix/Beeper bridge in MVP.
- Use `units/state.json` for unit state; evidence required before changing state. Product code starts after U00. All numeric gates are proposed, not measured.
