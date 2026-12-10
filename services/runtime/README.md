# Runtime harness

`harness.execute` is an async, offline entry point for synthetic request JSON. The caller supplies the authenticated owner and an authoritative lease for the active context. Resolve these independently of request bytes. A missing, modified or expired lease prevents publication. Cancel the enclosing task when capture or consent is revoked. The harness also rechecks the lease and expiry before dispatch and publication.

Reply, understand and review share one configured provider call. The provider sees the task, approved-context messages, draft and caller intent. It returns UTF-8 JSON with `status`, `candidates`, `facts`, `hypotheses` and `limitations`. The harness builds the result identifiers, version and expiry before validating the result. Request-supplied skill or personal-data enrichment is blocked pending a trusted source in a later Unit.

A provider must use nonblocking async I/O and cooperate with cancellation to release resources. The harness never publishes results after its execution deadline. It can return while a non-cooperative coroutine finishes. It does not expose tools or retry through another provider. Input and provider output have byte caps. The result cap counts compact UTF-8 JSON including the envelope.

After installing the locked test dependencies, run `python -m unittest discover -s tests -p test_runtime.py -v` for the synthetic integration tests.

## Local HTTP gateway

Install the locked environments using the [repository README](../../README.md). From the repository root, run `python -m services.runtime.smoke_gateway`. The smoke starts and stops the real loopback HTTP server, generates an ephemeral bearer without printing it and samples validated synthetic results. It bypasses client proxy configuration.

For persistent local development, set `COMM_GATEWAY_TOKEN` to a newly generated URL-safe token of at least 32 characters and run `python -m services.runtime.dev_gateway`. The binding is `127.0.0.1:8765`; `COMM_GATEWAY_PORT` overrides only the port. The route is `POST /v1/execute` with JSON and the bearer header. The built-in dev host admits only the `request` object from [the synthetic exchange](../../tests/fixtures/contracts/execute.json) and uses its fixture clock. The shared gateway can be tested with a separately injected trusted lease and mock provider. Each local process admits one request at a time. If a cancelled provider is still cleaning up, new requests receive HTTP 429.

`python -m services.runtime.smoke_gateway --limited-fixture` starts the same loopback fixture with finite account limits and runs a concurrent HTTP replay. `GET /healthz` reports process liveness. `create_account_app` binds each server-provisioned bearer to an owner, context authorization callback, pinned provider, and usage limits. An admitted attempt counts towards the rate window. Only an authorized dispatch reserves one call and its configured cost ceiling in integer nano-USD. Failed or cancelled dispatches retain their reservation.

The fixture uses static credentials and process-local counters. For a single-host service, generate a database UUIDv4 once and save it in trusted service configuration. Provision a quota database with `SQLiteDispatchQuota.initialize(path, store_id=store_id)`. Pass `SQLiteDispatchQuota(path, store_id=store_id)` as `quota_store` to `create_account_app`. Give each account a separate stable random UUID in `quota_id`. Use the same absolute path, database ID, account IDs, and account limits in every worker. Keep the database in a trusted directory on a local filesystem and preserve the IDs across restarts and token rotation.

SQLite holds the database ID, account quota IDs, reserved call counts, and reserved costs. Each successful reservation commits before provider invocation. Admission counters for the short rate window stay in process memory. A missing, busy, or differently provisioned database returns a sanitized 503. The service never recreates the file as part of processing a request.

Stop all quota writers before an administrative restore. Keep the database ID and reconcile reserved calls and costs before reopening. A stale backup with the same database ID can roll back counters. The runtime has no external record for detecting that rollback or issuing automatic repairs or refunds.

Hosted login, credential lifecycle, shared rate limits, multi-host quota storage, cloud routing, and deployment verification remain pending in [U32](../../units/U32.md). The gateway in this section refuses cloud providers. Device-local execution uses the runtime directly. Self-hosted and managed deployments will share the HTTP contract and configure their own authentication. BYOK controls ownership of the provider credential independently of the deployment mode.

The AnyJev experiment uses a bounded injected transport with the published choice shape. It is separate from the one-call generation route. The launcher uses only offline mocks, denies cloud providers and does not consume upstream API keys. See [provider verification](providers.md) for verified wire shapes, retention policy limits and blocked live checks.

## Simulator model Reply demo

Run `apps/ios/Tests/SimulatorUITests/run-model-demo.sh` for the Debug Simulator replay. The runner starts the loopback fixture server, creates a random bearer and exercises the main app. The server builds the model prompt from the checked-in practice exchange. The app sends a request UUID and receives a preview with a short expiry.

For a separately authorized live replay, verify the effective OpenRouter retention settings and record approval for one synthetic request with a US$0.01 ceiling. The demo host uses `OPENROUTER_API_KEY` from its environment or the local `.env`. Keep the provider key on the Mac. Generate the loopback bearer and start the live launcher in the same shell.

```sh
export COMM_MODEL_DEMO_TOKEN="$(.venv/bin/python -c 'import secrets; print(secrets.token_urlsafe())')"
export COMM_MODEL_DEMO_PORT=8765
.venv/bin/python -m services.runtime.openrouter_demo \
  --approval-id "$approved_uuid" --confirm-retention &
model_demo_pid=$!
```

Set `approved_uuid` to the UUID of the recorded approval. The launcher creates a local attempt marker before dispatch. A timeout, cancellation or upstream error still uses the attempt. The request caps the provider's token rates and output tokens. The launcher checks reported usage and cost before returning the model's reply. The pre-dispatch USD estimate uses the fixed prompt size and capped rates. Provider-level spending locks are a separate account control.

Build and install the app with the Debug Simulator scheme. In the shell with the same loopback token and port, run the following command. In ReplyKit, open **設定 → 模型與連線 → 模型回覆展示（合成資料）**, then tap **Generate practice replies** once.

```sh
SIMCTL_CHILD_COMM_MODEL_DEMO_TOKEN="$COMM_MODEL_DEMO_TOKEN" \
SIMCTL_CHILD_COMM_MODEL_DEMO_PORT="$COMM_MODEL_DEMO_PORT" \
  xcrun simctl launch --terminate-running-process <simulator-udid> local.communication.spike
```

Stop the demo with `kill "$model_demo_pid"` when the replay ends.
