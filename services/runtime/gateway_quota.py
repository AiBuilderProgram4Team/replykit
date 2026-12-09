import asyncio
import os
import sqlite3
import stat
from contextlib import closing
from pathlib import Path
from threading import Lock
from uuid import UUID


_APPLICATION_ID = 0x52514B54
_BUSY_TIMEOUT_SECONDS = 0.05


class QuotaUnavailable(RuntimeError):
    pass


class SQLiteDispatchQuota:
    def __init__(self, path: Path, *, store_id: UUID) -> None:
        if not path.is_absolute() or "\0" in os.fspath(path):
            raise ValueError("a quota database requires an absolute path")
        if not isinstance(store_id, UUID) or store_id.version != 4:
            raise ValueError("a quota database requires a provisioned UUIDv4 identity")
        self._store_id = store_id.bytes
        self._path = path
        self._uri = f"{path.as_uri()}?mode=rw"
        self._write_slot = Lock()

    @classmethod
    def initialize(cls, path: Path, *, store_id: UUID) -> "SQLiteDispatchQuota":
        store = cls(path, store_id=store_id)
        store._check_directory()
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        os.close(fd)
        with closing(store._connect()) as connection:
            connection.execute("BEGIN IMMEDIATE")
            connection.execute(f"PRAGMA application_id = {_APPLICATION_ID}")
            connection.execute("""
                CREATE TABLE quota_store (
                    singleton INTEGER PRIMARY KEY CHECK(singleton = 1),
                    store_id BLOB NOT NULL CHECK(typeof(store_id) = 'blob' AND length(store_id) = 16)
                ) WITHOUT ROWID
            """)
            connection.execute("INSERT INTO quota_store VALUES (1, ?)", (store._store_id,))
            connection.execute("""
                CREATE TABLE dispatch_quota (
                    quota_id BLOB PRIMARY KEY NOT NULL CHECK(length(quota_id) = 16),
                    dispatches INTEGER NOT NULL CHECK(typeof(dispatches) = 'integer' AND dispatches > 0),
                    cost_nano_usd INTEGER NOT NULL CHECK(typeof(cost_nano_usd) = 'integer' AND cost_nano_usd >= 0)
                ) WITHOUT ROWID
            """)
            connection.execute("COMMIT")
        return store

    def _check_directory(self) -> None:
        if self._path.parent.stat().st_mode & 0o022:
            raise QuotaUnavailable("quota directory must restrict writes")

    def _connect(self) -> sqlite3.Connection:
        self._check_directory()
        info = self._path.lstat()
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_mode & 0o077:
            raise QuotaUnavailable("quota database requires a private regular file")
        return sqlite3.connect(self._uri, uri=True, timeout=_BUSY_TIMEOUT_SECONDS, isolation_level=None)

    async def reserve(
        self,
        quota_id: UUID,
        max_dispatches: int,
        max_cost_nano_usd: int,
        dispatch_cost_nano_usd: int,
    ) -> bool:
        if not self._write_slot.acquire(blocking=False):
            raise QuotaUnavailable("quota writer is busy")

        def release(result: asyncio.Future[bool]) -> None:
            self._write_slot.release()
            if not result.cancelled():
                result.exception()

        loop = asyncio.get_running_loop()
        try:
            operation = loop.run_in_executor(
                None, self._reserve, quota_id.bytes, max_dispatches, max_cost_nano_usd, dispatch_cost_nano_usd,
            )
        except RuntimeError:
            self._write_slot.release()
            raise QuotaUnavailable("quota writer is unavailable") from None
        operation.add_done_callback(release)
        return await asyncio.shield(operation)

    def _reserve(self, quota_id: bytes, max_dispatches: int, max_cost: int, dispatch_cost: int) -> bool:
        try:
            with closing(self._connect()) as connection:
                connection.execute("PRAGMA synchronous = FULL")
                connection.execute("PRAGMA trusted_schema = OFF")
                connection.execute("BEGIN IMMEDIATE")
                (application_id,) = connection.execute("PRAGMA application_id").fetchone()
                if application_id != _APPLICATION_ID:
                    raise QuotaUnavailable("unexpected quota database")
                identity = connection.execute("SELECT store_id FROM quota_store WHERE singleton = 1").fetchone()
                if identity != (self._store_id,):
                    raise QuotaUnavailable("quota database identity mismatch")
                row = connection.execute(
                    "SELECT dispatches, cost_nano_usd FROM dispatch_quota WHERE quota_id = ?", (quota_id,),
                ).fetchone()
                dispatches, cost = row if row is not None else (0, 0)
                if type(dispatches) is not int or type(cost) is not int or dispatches < 0 or cost < 0:
                    raise QuotaUnavailable("invalid quota counters")
                if dispatches >= max_dispatches or cost + dispatch_cost > max_cost:
                    return False
                connection.execute("""
                    INSERT INTO dispatch_quota VALUES (?, ?, ?)
                    ON CONFLICT(quota_id) DO UPDATE SET
                        dispatches = excluded.dispatches,
                        cost_nano_usd = excluded.cost_nano_usd
                """, (quota_id, dispatches + 1, cost + dispatch_cost))
                connection.execute("COMMIT")
                return True
        except (sqlite3.Error, OSError, OverflowError):
            raise QuotaUnavailable("quota database is unavailable") from None
