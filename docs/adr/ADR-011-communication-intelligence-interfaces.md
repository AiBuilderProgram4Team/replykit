# ADR-011 — External interfaces for the Communication Intelligence Core

Status: accepted for local development. Remote release requires separate approval.

Reuse the application Runtime and Security Kernel behind versioned external interfaces. Treat a tool invocation as untrusted data. Resolve the owner, agent, contact, canonical context digest, consent and provider from trusted application state. Reconfirm the grant generation and current authority before a provider call and before publishing its result. An adapter may narrow permissions and byte limits. It cannot add scope or decide the recipient.

The first local contract offers typed understand, reply and draft evaluation. Additional operations use the owning Runtime, Outcome and Preference contracts when their scoped read ports are ready. Outcomes require observed sends and reliably matched replies. Keep MCP and platform transport details outside core DTOs and use the same allowlist for discovery and dispatch. Retain the existing `/v1/execute` compatibility contract.

An alternative separate integration service could keep its own state and provider routing. That would require synchronizing revocation, contact lineage and model policy. The shared boundary keeps these controls in one place. Local-only execution does not authorize a remote response carrying user data. A remote deployment must verify both ingress identity and the result destination, document retention and get separate consent. [Security invariants](../../specs/invariants.md)
