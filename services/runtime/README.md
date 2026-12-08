# Runtime harness

`harness.execute` is an async, offline entry point for synthetic request JSON. The caller supplies the authenticated owner and an authoritative lease for the active context. Resolve these independently of request bytes. A missing, modified or expired lease prevents publication. Cancel the enclosing task when capture or consent is revoked. The harness also rechecks the lease and expiry before dispatch and publication.

Reply, understand and review share one configured provider call. The provider sees the task, approved-context messages, draft and caller intent. It returns UTF-8 JSON with `status`, `candidates`, `facts`, `hypotheses` and `limitations`. The harness builds the result identifiers, version and expiry before validating the result. Request-supplied skill or personal-data enrichment is blocked pending a trusted source in a later Unit.

A provider must use nonblocking async I/O and cooperate with cancellation to release resources. The harness never publishes results after its execution deadline. It can return while a non-cooperative coroutine finishes. It does not expose tools or retry through another provider. Input and provider output have byte caps. The result cap counts compact UTF-8 JSON including the envelope.

After installing the locked test dependencies, run `python -m unittest discover -s tests -p test_runtime.py -v` for the synthetic integration tests. Transport authentication, live provider adapters, upstream retention and token budgets belong to U06.
