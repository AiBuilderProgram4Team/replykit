FROM docker.io/library/python:3.14.6-slim-bookworm@sha256:4c92ffcde4dd6f1ff72a24518f49fd4990b27134987dfa31a733badde66df9f8

WORKDIR /opt/replykit
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
COPY engineering/dependency-lock/contracts.txt engineering/dependency-lock/gateway.txt /tmp/locks/
RUN python -m pip --isolated install --no-cache-dir --require-hashes --only-binary=:all: -r /tmp/locks/contracts.txt -r /tmp/locks/gateway.txt && python -m pip check
COPY starter/ starter/
COPY specs/contracts/ specs/contracts/
COPY services/runtime/container_fixture.py services/runtime/dev_gateway.py services/runtime/gateway*.py services/runtime/harness.py services/runtime/
COPY tests/fixtures/contracts/execute.json tests/fixtures/contracts/execute.json

USER 65534:65534
RUN python -c "from starter.contracts import check_contracts; check_contracts()"
CMD ["python", "-m", "services.runtime.container_fixture"]
