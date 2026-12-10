import http.client
import json
import re
import socket
from contextlib import suppress
from datetime import datetime, timezone
from threading import Timer
from time import monotonic
from typing import Any, Literal, cast, get_args

Operation = Literal["understand_conversation", "generate_reply", "evaluate_reply"]
OPERATIONS = frozenset(get_args(Operation))
MAX_BYTES = 65_536
TIMEOUT_SECONDS = 2.0
INSTANT = re.compile(
    r"([0-9]{4}-[0-9]{2}-[0-9]{2}[Tt][0-9]{2}:[0-9]{2}:[0-9]{2})"
    r"(?:\.([0-9]+))?([Zz]|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])"
)


class CommunicationHTTPError(Exception):
    def __init__(self, status: int):
        self.status = status
        super().__init__(f"Communication API returned HTTP {status}")


def _interrupt(connection: socket.socket) -> None:
    with suppress(OSError):
        connection.shutdown(socket.SHUT_RDWR)


def _instant(value: object) -> tuple[datetime, str] | None:
    match = INSTANT.fullmatch(value) if isinstance(value, str) else None
    if match is None:
        return None
    whole, fraction, offset = match.groups()
    try:
        seconds = datetime.fromisoformat((whole + offset).upper()).astimezone(timezone.utc)
    except (ValueError, OverflowError):
        return None
    return seconds, (fraction or "").rstrip("0")


def _matches_result(request: dict[str, Any], result: dict[str, Any]) -> bool:
    context = request.get("context")
    if not isinstance(context, dict) or result.get("status") not in ("ok", "abstain"):
        return False
    for field, expected in (
        ("request_id", request.get("request_id")),
        ("conversation_id", context.get("conversation_id")),
        ("session_id", context.get("session_id")),
    ):
        if not isinstance(expected, str) or not expected.strip() or result.get(field) != expected:
            return False
    for field, expected in (
        ("context_version", context.get("version")),
        ("draft_version", context.get("draft_version")),
    ):
        actual = result.get(field)
        if type(expected) is not int or type(actual) is not int or expected < 0 or actual != expected:
            return False
    observed = _instant(context.get("observed_at"))
    requested = _instant(request.get("expires_at"))
    received = _instant(result.get("expires_at"))
    return (
        observed is not None and requested is not None and received is not None
        and observed < received <= requested
    )


class CommunicationClient:
    def __init__(self, origin: str, bearer_token: str):
        address = re.fullmatch(r"http://127\.0\.0\.1:([1-9][0-9]{0,4})", origin)
        if address is None or int(address[1]) > 65535:
            raise ValueError("a literal IPv4 loopback origin and port are required")
        if not re.fullmatch(r"[A-Za-z0-9_-]{32,}", bearer_token):
            raise ValueError("a URL-safe fixture bearer is required")
        self._port = int(address[1])
        self.__bearer = bearer_token

    def discover(self) -> tuple[Operation, ...]:
        result = self._request("GET", "/v1/communication/capabilities")
        operations = result.get("operations")
        if (result.get("version") != "1" or not isinstance(operations, list)
                or any(not isinstance(item, str) or item not in OPERATIONS for item in operations)
                or len(set(operations)) != len(operations)):
            raise ValueError("incompatible Communication API capabilities")
        return cast(tuple[Operation, ...], tuple(operations))

    def invoke(self, operation: Operation, request: dict[str, Any]) -> dict[str, Any]:
        if not isinstance(operation, str) or operation not in OPERATIONS or not isinstance(request, dict):
            raise ValueError("known operation and Runtime request object required")
        body = json.dumps(
            {"version": "1", "operation": operation, "request": request},
            ensure_ascii=False, allow_nan=False, separators=(",", ":"),
        ).encode("utf-8")
        if len(body) > MAX_BYTES:
            raise ValueError("Communication API request exceeds size limit")
        result = self._request("POST", "/v1/communication", body)
        if not _matches_result(json.loads(body)["request"], result):
            raise ValueError("Communication API result does not match the request")
        return result

    def _request(self, method: str, path: str, body: bytes | None = None) -> dict[str, Any]:
        deadline = monotonic() + TIMEOUT_SECONDS
        headers = {"Authorization": f"Bearer {self.__bearer}", "Accept": "application/json"}
        if body is not None:
            headers["Content-Type"] = "application/json"
        connection = http.client.HTTPConnection("127.0.0.1", self._port, timeout=TIMEOUT_SECONDS)
        try:
            connection.connect()
            timer = Timer(max(0, deadline - monotonic()), _interrupt, args=(connection.sock,))
            timer.daemon = True
            timer.start()
            try:
                connection.request(method, path, body=body, headers=headers)
                with connection.getresponse() as response:
                    if response.status != 200:
                        raise CommunicationHTTPError(response.status)
                    if response.headers.get_content_type() != "application/json":
                        raise ValueError("Communication API returned a non-JSON response")
                    received = response.read(MAX_BYTES + 1)
            finally:
                timer.cancel()
        except (OSError, http.client.HTTPException):
            raise ConnectionError("Communication API connection failed or exceeded its deadline") from None
        finally:
            connection.close()
        if monotonic() >= deadline:
            raise TimeoutError("Communication API response exceeded its deadline")
        if len(received) > MAX_BYTES:
            raise ValueError("Communication API response exceeds size limit")
        try:
            result = json.loads(received.decode("utf-8"))
        except (ValueError, RecursionError):
            raise ValueError("Communication API returned invalid JSON") from None
        if not isinstance(result, dict):
            raise ValueError("Communication API response must be a JSON object")
        return result
