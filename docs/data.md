# Data architecture
All IDs opaque UUIDs in implementation; every private row scoped by owner + local conversation ID. Display name is not identity. Time UTC; source timestamp may be absent. No raw frame durable storage by default. Retention: session TTL configurable; prototype default 5 minutes for transient snapshots (candidate); long-term off by default, explicit per-conversation opt-in and deletion. Offline skill evaluation fixtures synthetic only.

| Entity | Fields / relation |
|---|---|
| Conversation | id, user-confirmed contact, platform hint, consent version, created_at |
| CaptureSession | id, conversation_id?, authorization scope, expiry, state |
| Snapshot | id, session_id, conversation_id, version, draft_version, observed_at, complete=false |
| MessageObservation | id, snapshot_id, speaker=self/other/unknown, text, position/order, timestamp?, confidence?, source span |
| Run | request_id, snapshot ID/version, expiry, intent, provider/model/skill versions, result metadata |
| ActionObservation | run ID, selected text?, actual observed text?, verification status, evidence refs |
| Outcome | action_id, reply observation refs, goal status, alternative explanations, rubric/model version |
| Memory | id, scope, type=fact/observation/hypothesis, value, evidence refs, approval, validity |
| Preference | id, scope global/contact/situation, candidate/approved, provenance, version |
| RelationshipObservation | id, scope, strategy, context conditions, observed outcome, limitations, evidence |
| SkillVersion | id, version, core hash, patch parent, permissions, tests and eval result ref, approval |
| LearningEvent | id, kind, evidence refs, status, timestamp, deletion linkage; no irrevocable private content |

Data lineage edge (source -> derived). Delete source in transaction, invalidate/recompute all derived conclusions lacking support, evict caches and queued capsules, revoke active context, handle backups/provider retention separately and disclose limitations. Don't guarantee deletion of copies already sent to another service. Use idempotent deletion/retry, scope all queries, test isolation. Export only user's authorized local content, review sensitive data. Avoid cross-contact identity merge without explicit confirmation. See [ADR-003](adr/ADR-003-local-preference-storage.md) for the preference schema, encryption and deletion decisions.
