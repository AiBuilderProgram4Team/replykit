# Repository instructions

Goal: ship the smallest verified Personal Communication Agent increment, using real pstack in Codex.

- Read START_HERE.md, STATUS.md, then `./dev next`. U00 is mandatory. Use installed `$poteto-mode` and its relevant leaf skills; do not fabricate installation or substitute local prose for pstack.
- Scope work to one ready Unit. See `engineering/constitution.md` and `engineering/verification.md` for review and evidence; requirements map in `specs/traceability.json`.
- Test behavior first; prefer types, boundary validation, deterministic checks and simple code over prose. No redundant comments; keep necessary legal/API/platform/invariant rationale. No speculative abstraction.
- Never read real chats in dev fixtures; never log raw context, keys, or screenshots. No automatic message sending, no unauthorized model fallback, no executable product skills. Fail closed on stale or unverified recipient.
- Do not change release tests to make a candidate pass. Keep product skills separate from engineering skills. Do not auto-deploy or merge, change privacy policy, approve skills or skip human gates.
- Run `./dev test` and relevant real verification. Evidence must distinguish pass, fail, blocked, not run. Use independent review when available; otherwise mark pending human review. Do not report a mock as real-device evidence.
- Keep AGENTS.md short; encode repeat failures as checks. No secrets in repo. Never install unreviewed third-party scripts. Use minimal read scope and no unrelated edits.
