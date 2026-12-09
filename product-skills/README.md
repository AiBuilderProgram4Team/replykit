# Product skills

The bundled reply, understand and review skills are candidates for synthetic evaluation. Each directory holds immutable instructions in `core.txt` and mutable strategy text in a schema-validated `manifest.json`. All bundled manifests declare only `selected_context` and reference the existing [communication rubric](../evaluations/rubrics/communication.json).

`BuiltInRegistry.preview_candidate` lets offline evaluation inspect the selected candidate without approving it. `resolve_approved` requires a manifest approval flag and a separate trusted approval for the exact skill ID, version and artifact hash. The artifact hash is SHA-256 of the core bytes, a NUL separator and the manifest bytes. The default trusted catalog is empty. U11 owns approval and promotion.

The registry selects files by its built-in task mapping and treats their content as data. The runtime remains separate from candidate preview. Use only synthetic context and an offline mock in development.

## Offline evolution

`EvolutionHarness` builds a strategy-only proposal from a named parent version and hash. It returns the exact reviewed and activation artifacts. Independent regression evidence binds the reviewed artifact, parent revision and frozen suite. Activation requires a separate trusted human record for the exact activation artifact and evidence digest. The harness starts disabled and maintains its version history in process. Rollback checks the current activation, including its revision, and the retained approvals on the prior version. A restored artifact receives a new activation revision.

Run `./dev test` to exercise the harness and the isolated U07 consumer with synthetic approvals. The bundled skills remain candidates. Production activation requires its own reviewed evidence and human approval.
