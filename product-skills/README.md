# Product skills

The bundled reply, understand and review skills are candidates for synthetic evaluation. Each directory holds immutable instructions in `core.txt` and mutable strategy text in a schema-validated `manifest.json`. All bundled manifests declare only `selected_context` and reference the existing [communication rubric](../evaluations/rubrics/communication.json).

`BuiltInRegistry.preview_candidate` lets offline evaluation inspect the selected candidate without approving it. `resolve_approved` requires a manifest approval flag and a separate trusted approval for the exact skill ID, version and artifact hash. The artifact hash is SHA-256 of the core bytes, a NUL separator and the manifest bytes. The default trusted catalog is empty. U11 owns approval and promotion.

The registry selects files by its built-in task mapping and treats their content as data. The runtime remains separate from candidate preview. Use only synthetic context and an offline mock in development.
