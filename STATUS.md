# Project status

- Product decisions and specifications: drafted, candidate baseline.
- U00: done. Human accepted the runtime smoke evidence for approved mirror `16c0dd4f8ba0b3a56e73216298948df6950f2d55`. See [U00 evidence](evidence/U00.md).
- U01: done. The offline contract and scope/expiry checks passed independent review and verification. See [U01 evidence](evidence/U01.md).
- U02: blocked on physical-device signing and verification. The manual stage, offline keyboard, copy and revoke paths passed on Simulator. U03 and U04 still depend on U02. See [U02 evidence](evidence/U02.md).
- U05: done. The scoped offline runtime passed independent review and verification. See [U05 evidence](evidence/U05.md).
- U06: local gateway verification is in progress.
- U07: done. The declarative built-in registry passed independent synthetic verification. All shipped candidates remain unapproved. See [U07 evidence](evidence/U07.md).
- iOS capture, App Groups, keyboard lifecycle, real provider calls, policy/legal review, calibration, latency, distribution: not tested.
- Scope changes: iOS 27 ScreenCaptureKit is a spike candidate, ReplayKit / manual share fallback. No guarantee of cross-app capture in every OS/app configuration. No raw image upload by default. No Telegram/Matrix/Beeper bridge in MVP.
- Use `units/state.json` for unit state; evidence required before changing state. Product code starts after U00. All numeric gates are proposed, not measured.
