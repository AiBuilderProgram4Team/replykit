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
- U12: the authorized live single-Decision diagnostic passed for US$0.0000168, and the earlier authorized single-case generation passed. The A/B/C/D rehearsal, response-bound blind review and baseline pilot pass offline. The full benchmark awaits separate live authorization, verified study endpoint retention and spending caps, reviewed study design and human ratings. See [U12 evidence](evidence/U12.md).
- U13 awaits U12. Unsigned Simulator and iPhoneOS Release packaging pass, including the privacy link with a fixture URL. Confirmed local memory reset passed on Simulator. The approved public privacy URL, release review and consolidated signed iPhone acceptance remain pending. See [U13 preparation](evidence/U13.md).
- I01: done for the Debug Simulator's synthetic Reply demo. One authorized App-to-OpenRouter request passed with US$0.001017 reported cost. Production model egress and U12 benchmarking have their own gates. See [I01 evidence](evidence/I01.md).
- I02: done. The Traditional Chinese workspace adds a numbered copy handoff from the offline keyboard, an excerpt-bound Agent tone check and unified connection settings. Full U25 and U26 remain separate. See [I02 evidence](evidence/I02.md) and [keyboard evidence](evidence/U04.md).
- I03: in progress. The iOS Simulator share sheet sent a confirmed synthetic image to the pinned OpenRouter/Azure vision route in an earlier replay. The managed text path and in-panel questions passed on iPhone. Signed iPhone Build 24 is installed with reply-language selection, copy-ready suggestions and open-ended private Demo enrollment. Automatic renewal, language selection and manual paste passed on Simulator. The signed-device vision UI replay, hosted enrollment, screenshot cloud release review and signed live keyboard replay remain pending. See [I03 evidence](evidence/I03.md).
- The first offline candidate passed 50 Swift tests, five Simulator UI tests on retry, and a Release Simulator build and launch. See [baseline Simulator evidence](evidence/SIMULATOR.md) and current unit evidence below.
- The local iOS 26.5 spike uses explicit manual import. iOS 27 ScreenCaptureKit and ReplayKit need separate hardware evidence. See [ADR-002](docs/adr/ADR-002-manual-context-spike.md).
- `units/state.json` records Unit state. Local benchmark smoke timings do not establish release thresholds or model performance.

## Full product execution

U13 remains the MVP release milestone. [U14–U49](units/index.json) cover the core Agent, Skills, native interfaces, provider modes, production acceptance and external interoperability. Current checkpoints include [Assistant paste, screenshot OCR and explicit reply handoff](evidence/U14.md), [scoped memory and explicit preference conflicts](evidence/U15.md), [pinned AnyJev batch mapping](evidence/U18.md), [exact skill installation selection and permission review](evidence/U23.md) and [a deterministic Python lockfile SBOM](evidence/U37.md). [U22's offline package validator](evidence/U22.md) is done. Run `./dev next --all` for ready or resumable work and `./dev status` for waiting dependencies and external blockers.

| Surface | Verified today | Release dependency |
|---|---|---|
| iOS | Signed iPhone 13 Pro verified editable OCR, live managed reply comparison, interpretations, a draft and in-panel follow-ups using a synthetic screenshot. Manual paste into the original composer passed on an earlier build. Apple device-model follow-ups and direct keyboard paste passed on Simulator. The main app supports area-selected OCR and scoped encrypted goals and preferences. [U14](evidence/U14.md) · [I03](evidence/I03.md) · [U31](evidence/U31.md) | Eligible-device model follow-ups, signed keyboard model replay, resource measurements, approved privacy policy and release review. U31 native Live awaits platform verification. |
| Android | Native Debug build with offline typing, screenshot import, on-device Chinese and English OCR, and local reply templates. [U28 checkpoint](evidence/U28.md) | Shared AI runtime integration, full U25 and U27, signed lifecycle and protected-content verification, and Play review. |
| macOS and Windows | Native adapters in scope in U29–U30. | Native build, lifecycle, privacy and platform review evidence for the claimed capabilities. |
| Models and deployment | Settings shows local, self-hosted and managed availability. The Debug Simulator can check loopback gateway liveness. The gateway has account-bound routes, rate limits and optional single-host SQLite dispatch quota. Linux Compose fixture replays startup and recreation. Prior authorized OpenRouter calls used synthetic Reply and Jev inputs. [U32 checkpoint](evidence/U32.md) · [U34 checkpoint](evidence/U34.md) | U12 live study and reviews, U32–U36 hosted authentication, multi-host usage controls, local models and sync, U43 release evidence. |

Owner decisions still include the licensed distribution scope, pricing, public privacy policy, supported OS versions and authorized release channels. Paid runs, private-data access and public deployment require their own approvals.

### Confirmed product direction · 2026-12-11

- The iOS Skills page opens the built-in Reply, Understand and Draft Review workflows. These use the existing local actions. Personal imports and the marketplace are follow-up work.
- The private managed Demo uses a server-side OpenRouter key. Its iOS share panel can show usage, set an optional dispatch cap and accept up to three screenshots. Open-ended enrollment automatically renews short-lived access on opening the share panel while the pinned Gateway remains running. Hosted enrollment and monthly account usage remain open. [I03 evidence](evidence/I03.md)
- The iOS Settings page can check and remember a self-hosted HTTPS gateway. The probe sends no conversation or credentials. Authenticated routing and QR pairing remain open.
- iOS can add a named person and opt in to saving categorized AI observations. The screenshot share panel offers recent authorized people through a dedicated local App Group and queues an encrypted summary with evidence. The main app confirms the authorization again at import. Copied replies can be saved separately for an explicitly selected person. [U15 evidence](evidence/U15.md)

Phase 9 has three local [Communication Intelligence operations](evidence/U44.md), [scoped and revocable grants](evidence/U46.md), an opt-in [POSIX MCP fixture](evidence/U45.md), authenticated synthetic loopback with [Python and TypeScript clients](evidence/U48.md), and a separate [comparison rehearsal](evidence/U49.md). Run `./dev verify external-agents` to replay the local gates. The [Muse evidence](evidence/U47.md) records the official connector path, Taiwan iOS listing and the unverified account and retention gates. No connector is published. No measured external-agent comparison has run.

## Resume development

Run `./dev next --all`. I03 needs a signed keyboard replay and its cloud release review. U14 can extend local source/layout coverage and U15 still needs broader memory types, agent retrieval and consolidation. U18 can extend contract and calibration coverage. U23 can extend the local installed-package lifecycle while remote acquisition awaits a licensed source. U44 and U46 have scoped local entry points with consumer contracts, durable permissions and external authentication still open. Native Live still awaits U14 and U25. Hosted and self-hosted runtime integration still awaits U18 and U19. Run `./dev verify gateway` or `./dev verify self-host` to reproduce the current service checkpoints.
