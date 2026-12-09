# Self-host development fixture

Run `python -m deploy.fixture.verify` from the repository root with the locked Python environment and Docker Compose. It builds the pinned Linux image, mounts a temporary bearer, checks the shared HTTP contract, repeats the check after recreating the container, and removes its isolated Compose project.

Keep an instance running with a newly generated fixture token file outside the repository. Keep its parent directory private and make the file readable by the container's unprivileged UID. Set `REPLYKIT_FIXTURE_TOKEN_FILE` to the absolute path and optionally set `REPLYKIT_FIXTURE_PORT` (default `8765`).

```sh
docker compose --env-file /dev/null -f deploy/fixture/compose.yaml up --build --wait
docker compose --env-file /dev/null -f deploy/fixture/compose.yaml down
```

The port binds to `127.0.0.1`. Query `GET /healthz` for process liveness and `POST /v1/execute` with the Bearer header and the `request` object from [the bundled synthetic exchange](../../tests/fixtures/contracts/execute.json). The single allowed dispatch per container uses the fixture provider. The project bridge uses Docker's standard outbound routing. The fixture image contains no live model adapters and attaches no persistent data volume.

Builds fetch a digest-pinned Python image and hash-locked wheels. Runtime model integration, operator authentication, TLS and persistent-state restoration are tracked in [U34](../../units/U34.md).
