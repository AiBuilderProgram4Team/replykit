# ADR-010 — Shared domain contracts and native adapters

Status: accepted product architecture.

The main app, keyboards, floating assistants and later integrations share wire contracts and expected behavior. Each platform implements its own capture, secure storage, interaction and lifecycle adapters. An adapter reports unsupported capabilities explicitly. Platform approval or local test coverage cannot establish support on another platform.

The Context Plane emits a scoped immutable capsule and can retain related coverage metadata locally. Execution validates that capsule against authoritative consent and renders typed results. Learning stores attributed evidence under the same local scope. Evolution creates reviewable candidates separately from runtime traffic. Only the Security Kernel can enforce capability decisions, and platform or model outputs cannot grant them.

Introduce a versioned contract and producer/consumer compatibility tests before changing a boundary. Keep required-outcome and runtime check requirements in their owning Unit. Share wire contracts and evaluation fixtures before sharing implementations. New services or infrastructure require a measured reason and a separate decision.
