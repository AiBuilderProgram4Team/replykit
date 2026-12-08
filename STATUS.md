# Project status

- Product decisions and specifications: drafted, candidate baseline.
- U00: approved mirror `16c0dd4f8ba0b3a56e73216298948df6950f2d55` installed on macOS. Lock verification and a fresh Codex CLI smoke test passed. U00 remains pending human acceptance of the runtime evidence. See [U00 evidence](evidence/U00.md). `./dev next` still selects U00.
- U01–U13: planned, blocked by dependencies. A minimal executable safety reference and offline tests are included; not production code.
- iOS capture, App Groups, keyboard lifecycle, real provider calls, policy/legal review, calibration, latency, distribution: not tested.
- Scope changes: iOS 27 ScreenCaptureKit is a spike candidate, ReplayKit / manual share fallback. No guarantee of cross-app capture in every OS/app configuration. No raw image upload by default. No Telegram/Matrix/Beeper bridge in MVP.
- Use `units/state.json` for unit state; evidence required before changing state. Product code starts after U00. All numeric gates are proposed, not measured.
