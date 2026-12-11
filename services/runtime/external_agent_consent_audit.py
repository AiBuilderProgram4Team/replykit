import os
import sqlite3
import stat
from contextlib import closing, contextmanager
from dataclasses import dataclass
from datetime import datetime, timezone
from hashlib import sha256
from hmac import compare_digest
from pathlib import Path
from typing import Literal
from uuid import UUID


_BINDING_SCHEMA = """CREATE TABLE audit_binding (
    singleton INTEGER PRIMARY KEY CHECK(singleton = 1),
    digest BLOB NOT NULL CHECK(typeof(digest) = 'blob' AND length(digest) = 32)
) WITHOUT ROWID"""
_EVENT_SCHEMA = """CREATE TABLE audit_event (
    sequence INTEGER PRIMARY KEY CHECK(sequence > 0),
    action TEXT NOT NULL CHECK(action IN ('issued', 'revoked')),
    at TEXT CHECK((at IS NULL AND action = 'revoked') OR typeof(at) = 'text')
)"""
_SCHEMA = {"audit_binding": _BINDING_SCHEMA, "audit_event": _EVENT_SCHEMA}


@dataclass(frozen=True)
class ConsentAuditEvent:
    action: Literal["issued", "revoked"]
    at: datetime | None


class ConsentAuditUnavailable(RuntimeError):
    pass


def _binding(owner_id: str, store_id: UUID) -> bytes:
    if not isinstance(owner_id, str) or not owner_id.strip() or len(owner_id) > 256:
        raise ValueError("an audit owner is required")
    if not isinstance(store_id, UUID) or store_id.version != 4:
        raise ValueError("the audit database requires a provisioned UUIDv4 identity")
    return sha256(b"replykit.external-consent-audit.v1\0" + store_id.bytes + owner_id.encode("utf-8")).digest()


def _check_path(path: Path) -> None:
    if not path.is_absolute() or "\0" in os.fspath(path):
        raise ValueError("the audit database requires an absolute path")
    directory = path.parent.stat()
    if directory.st_uid != os.geteuid() or directory.st_mode & 0o022:
        raise ConsentAuditUnavailable("the audit directory must restrict writes")


def _file_identity(path: Path) -> tuple[int, int]:
    _check_path(path)
    info = path.lstat()
    if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid()
            or info.st_nlink != 1 or info.st_mode & 0o077):
        raise ConsentAuditUnavailable("the audit database must be a private regular file")
    return info.st_dev, info.st_ino


def _event(action: str, timestamp: str | None) -> ConsentAuditEvent:
    if (action not in ("issued", "revoked") or (timestamp is None and action != "revoked")
            or (timestamp is not None and type(timestamp) is not str)):
        raise ConsentAuditUnavailable("invalid audit event")
    at = datetime.fromisoformat(timestamp) if timestamp is not None else None
    if at is not None and (at.tzinfo != timezone.utc or at.isoformat() != timestamp):
        raise ConsentAuditUnavailable("invalid audit timestamp")
    return ConsentAuditEvent(action, at)


class SQLiteConsentAudit:
    def __init__(self, path: Path, *, owner_id: str, store_id: UUID) -> None:
        self._binding = _binding(owner_id, store_id)
        self._store_id = store_id
        self._path = path
        self._uri = f"{path.as_uri()}?mode=rw"
        try:
            self._bound_file = _file_identity(path)
        except OSError:
            raise ConsentAuditUnavailable("the audit database is unavailable") from None

    @classmethod
    def initialize(cls, path: Path, *, owner_id: str, store_id: UUID) -> "SQLiteConsentAudit":
        binding = _binding(owner_id, store_id)
        _check_path(path)
        descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        try:
            info = os.fstat(descriptor)
            created = info.st_dev, info.st_ino
        finally:
            os.close(descriptor)
        try:
            store = cls(path, owner_id=owner_id, store_id=store_id)
            if store._bound_file != created:
                raise ConsentAuditUnavailable("the audit database was replaced")
            with store._transaction(write=True, initialize=True) as connection:
                for sql in _SCHEMA.values():
                    connection.execute(sql)
                connection.execute("INSERT INTO audit_binding VALUES (1, ?)", (binding,))
        except (OSError, ConsentAuditUnavailable):
            try:
                if _file_identity(path) == created:
                    path.unlink()
            except (OSError, ConsentAuditUnavailable):
                pass
            raise
        return store

    def matches_owner(self, owner_id: str) -> bool:
        return compare_digest(self._binding, _binding(owner_id, self._store_id))

    @contextmanager
    def _transaction(self, *, write: bool, initialize: bool = False):
        try:
            if _file_identity(self._path) != self._bound_file:
                raise ConsentAuditUnavailable("the audit database was replaced")
            with closing(sqlite3.connect(self._uri, uri=True, timeout=0.05, isolation_level=None)) as connection:
                connection.execute("PRAGMA trusted_schema = OFF")
                if write:
                    connection.execute("PRAGMA synchronous = FULL")
                    connection.execute("PRAGMA secure_delete = ON")
                connection.execute("BEGIN IMMEDIATE" if write else "BEGIN")
                if not initialize:
                    schema = dict(connection.execute("SELECT name, sql FROM sqlite_schema LIMIT 3"))
                    if schema != _SCHEMA:
                        raise ConsentAuditUnavailable("unexpected audit database schema")
                    identity = connection.execute("SELECT digest FROM audit_binding WHERE singleton = 1").fetchone()
                    if identity != (self._binding,):
                        raise ConsentAuditUnavailable("audit database identity mismatch")
                yield connection
                if _file_identity(self._path) != self._bound_file:
                    raise ConsentAuditUnavailable("the audit database was replaced")
                connection.execute("COMMIT")
        except (OSError, sqlite3.Error, ValueError, OverflowError):
            raise ConsentAuditUnavailable("the audit database is unavailable") from None

    @staticmethod
    def _recent(connection: sqlite3.Connection, limit: int) -> tuple[ConsentAuditEvent, ...]:
        if type(limit) is not int or limit <= 0:
            raise ValueError("audit capacity must be a positive integer")
        rows = connection.execute("SELECT action, at FROM audit_event ORDER BY sequence DESC LIMIT ?", (limit,))
        return tuple(reversed([_event(action, at) for action, at in rows]))

    def snapshot(self, limit: int) -> tuple[ConsentAuditEvent, ...]:
        with self._transaction(write=False) as connection:
            return self._recent(connection, limit)

    def append(self, event: ConsentAuditEvent, limit: int) -> None:
        at = event.at.isoformat() if event.at is not None else None
        _event(event.action, at)
        with self._transaction(write=True) as connection:
            self._recent(connection, limit)
            connection.execute("INSERT INTO audit_event (action, at) VALUES (?, ?)", (event.action, at))
            connection.execute("""
                DELETE FROM audit_event WHERE sequence < (
                    SELECT sequence FROM audit_event ORDER BY sequence DESC LIMIT 1 OFFSET ?
                )
            """, (limit - 1,))
