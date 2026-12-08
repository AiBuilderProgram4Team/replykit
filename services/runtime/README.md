# Runtime harness

`harness.execute` is an async, offline entry point for synthetic request JSON. The caller supplies the authenticated owner and an authoritative lease for the active context. Resolve these independently of request bytes. A missing, modified or expired lease prevents publication. Cancel the enclosing task when capture or consent is revoked. The harness also rechecks the lease and expiry before dispatch and publication.

Reply, understand and review share one configured provider call. The provider sees the task, approved-context messages, draft and caller intent. It returns UTF-8 JSON with `status`, `candidates`, `facts`, `hypotheses` and `limitations`. The harness builds the result identifiers, version and expiry before validating the result. Request-supplied skill or personal-data enrichment is blocked pending a trusted source in a later Unit.

A provider must use nonblocking async I/O and cooperate with cancellation to release resources. The harness never publishes results after its execution deadline. It can return while a non-cooperative coroutine finishes. It does not expose tools or retry through another provider. Input and provider output have byte caps. The result cap counts compact UTF-8 JSON including the envelope.

After installing the locked test dependencies, run `python -m unittest discover -s tests -p test_runtime.py -v` for the synthetic integration tests.

## Local HTTP gateway

Install the locked environments using the [repository README](../../README.md). From the repository root, run `python -m services.runtime.smoke_gateway`. The smoke starts and stops the real loopback HTTP server, generates an ephemeral bearer without printing it and samples validated synthetic results. It bypasses client proxy configuration.

For persistent local development, set `COMM_GATEWAY_TOKEN` to a newly generated URL-safe token of at least 32 characters and run `python -m services.runtime.dev_gateway`. The binding is `127.0.0.1:8765`; `COMM_GATEWAY_PORT` overrides only the port. The route is `POST /v1/execute` with JSON and the bearer header. The built-in dev host admits only the `request` object from [the synthetic exchange](../../tests/fixtures/contracts/execute.json) and uses its fixture clock. The shared gateway can be tested with a separately injected trusted lease and mock provider. Each local process admits one request at a time. If a cancelled provider is still cleaning up, new requests receive HTTP 429.

The AnyJev experiment uses a bounded injected transport with the published choice shape. It is separate from the one-call generation route. The launcher uses only offline mocks, denies cloud providers and does not consume upstream API keys. See [provider verification](providers.md) for verified wire shapes, retention policy limits and blocked live checks.
