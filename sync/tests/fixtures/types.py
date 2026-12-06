import subprocess
from collections.abc import AsyncIterator, Callable, Mapping
from dataclasses import dataclass, field
from os import environ
from typing import ClassVar, Self, TypedDict, final
from unittest.mock import AsyncMock

from dbos import error as dbos_error
from google.cloud.bigquery import Row
from minio import Minio
from psycopg import AsyncConnection
from psycopg.sql import SQL, Identifier
from pydantic import JsonValue

from sync.postgres import Postgres as Pg
from sync.sources.partitions import PhysicalPartition
from tests.constants import POSTGRES_HOST, POSTGRES_PORT


@dataclass(frozen=True, slots=True)
class Postgres:
    """Async PostgreSQL test boundary for one isolated schema."""

    connection: AsyncConnection
    dsn: str
    namespace: PostgresTestNamespace

    @property
    def backend(self) -> Pg:
        """Return the application Postgres backend wrapping this connection."""
        return Pg(connection=self.connection)


@dataclass(frozen=True, slots=True)
class Storage:
    """Object storage endpoint and S3-compatible client."""

    host: str
    port: int
    client: Minio


@dataclass(frozen=True, slots=True)
class PostgresTestNamespace:
    """One per-test PostgreSQL schema and its related identifiers."""

    schema: str

    @property
    def identifier(self) -> Identifier:
        """Return the safely quoted schema identifier."""
        return Identifier(self.schema)

    def table(self, name: str) -> Identifier:
        """Return a safely quoted table identifier in this namespace."""
        return Identifier(self.schema, name)


@dataclass(frozen=True, slots=True)
class BigQueryQueryResult:
    """Concrete query job result for the BigQuery fixture."""

    rows: list[dict[str, str | int | None]]

    def result(self) -> list[Row]:
        """Return fixture rows as the BigQuery query job does, as driver rows."""
        return [
            Row(tuple(row.values()), {name: index for index, name in enumerate(row)})
            for row in self.rows
        ]


@final
@dataclass(frozen=True, slots=True)
class NoFallbackSource:
    """Source test double without PostgreSQL fallback support."""

    name: str = "no-fallback"
    fallback: None = None
    load: str = ""
    extensions: tuple[str, ...] = ()

    def with_settings(self, settings: dict[str, JsonValue] | None) -> NoFallbackSource:
        """Build a settings-free test source."""
        return NoFallbackSource()

    def validate(self, table: str) -> None:
        """Accept every test source reference."""

    def scan(self, table: str) -> SQL:
        """Return a safe test scan expression."""
        return SQL("no_fallback_scan")

    async def modified(self, table: str) -> str:
        """Return a stable modification value."""
        return "modified"

    async def close(self) -> None:
        """Release no resources."""


@final
@dataclass(frozen=True, slots=True)
class FullOnlySource:
    """Source test double without physical partition support."""

    name: str = "full-only"
    fallback: None = None
    load: str = ""
    extensions: tuple[str, ...] = ()

    def with_settings(self, settings: dict[str, JsonValue] | None) -> FullOnlySource:
        """Build a settings-free test source."""
        return FullOnlySource()

    def validate(self, table: str) -> None:
        """Accept every test table reference."""

    def scan(self, table: str) -> SQL:
        """Return a safe test scan expression."""
        return SQL("full_only_scan")

    async def modified(self, table: str) -> str:
        """Return a stable modification value."""
        return "modified"

    async def close(self) -> None:
        """Release no resources."""


@dataclass(slots=True)
class Calls:
    """Workflow steps in the order they run, with the outcomes they return."""

    snapshot_id: int | None = 42
    maintained_snapshot_id: int = 45
    maintenance_error: Exception | None = None
    names: list[str] = field(default_factory=list)


@dataclass(frozen=True, slots=True)
class Psql:
    """psql against the PostgreSQL test server, as the Helm jobs run it."""

    database: str

    def run(self, script: str, variables: Mapping[str, str] | None = None) -> str:
        """Run one psql script, stop at the first error, and return its output."""
        chosen: Mapping[str, str] = {} if variables is None else variables
        settings = [f"--set={name}={value}" for name, value in chosen.items()]
        result = subprocess.run(
            [
                "psql",
                "--no-psqlrc",
                "--quiet",
                "--set=ON_ERROR_STOP=1",
                f"--host={POSTGRES_HOST}",
                f"--port={POSTGRES_PORT}",
                "--username=test",
                f"--dbname={self.database}",
                *settings,
            ],
            input=script,
            capture_output=True,
            text=True,
            env={**environ, "PGPASSWORD": "test"},
            check=False,
        )
        output = result.stdout + result.stderr
        assert result.returncode == 0, output
        return output


class FilterCase(TypedDict):
    """One case of the shared fixture that the Lua parser specs and the filter tests read."""

    name: str
    expected: dict[str, JsonValue] | None


@dataclass(frozen=True, slots=True)
class RunCase:
    """One grouping case: the partitions, the changed ids, the byte limit and the expected ids of each run."""

    partitions: dict[str, PhysicalPartition]
    changed: set[str]
    max_bytes: int | None
    expected: list[list[str]]


class Counted:
    """Stand-in for an OpenTelemetry counter that remembers each increase."""

    def __init__(self) -> None:
        """Start with no increase."""
        self.adds: list[tuple[int, dict[str, str]]] = []

    def add(self, amount: int, attributes: dict[str, str]) -> None:
        """Remember one increase."""
        self.adds.append((amount, attributes))


class RecordingDbos:
    """Stand-in for the DBOS class that records how the application sets itself up."""

    queues: ClassVar[list[tuple[str, str]]] = []
    concurrency: ClassVar[dict[str, object]] = {}
    enqueued: ClassVar[list[tuple[str, str]]] = []
    listened: ClassVar[list[str]] = []
    deduplicated: ClassVar[bool] = False
    options: ClassVar[list[dict[str, object]]] = []
    destroyed: ClassVar[list[int]] = []

    def __init__(self, **_: object) -> None:
        """Accept the configuration."""

    @classmethod
    def destroy(cls, *, workflow_completion_timeout_sec: int) -> None:
        """Record the time that the shutdown waits for running workflows."""
        cls.destroyed.append(workflow_completion_timeout_sec)

    @classmethod
    def listen_queues(cls, queues: list[str]) -> None:
        """Record the queues to listen to."""
        cls.listened = queues

    @classmethod
    def launch(cls) -> None:
        """Ignore the launch."""

    @classmethod
    async def set_latest_application_version_async(cls, *_: object) -> None:
        """Ignore the promotion of the version."""

    @classmethod
    async def register_queue_async(
        cls,
        name: str,
        *,
        on_conflict: str = "always_update",
        concurrency: object = None,
        **_: object,
    ) -> None:
        """Record the queue, how it treats an existing one, and its concurrency."""
        cls.queues.append((name, on_conflict))
        cls.concurrency[name] = concurrency

    @classmethod
    async def enqueue_workflow_async(
        cls, queue: str, workflow: Callable[..., object]
    ) -> None:
        """Record the workflow that startup queued, and refuse it when the test says that one waits."""
        cls.options.append(RecordedOptions.active)

        if cls.deduplicated:
            raise dbos_error.DBOSQueueDeduplicatedError("w", queue, "id")

        cls.enqueued.append((queue, workflow.__name__))


class ReturnsAtOnce:
    """An event that never blocks, so that serve returns."""

    def set(self) -> None:
        """Ignore the signal."""

    async def wait(self) -> None:
        """Return at once."""


class RecordedOptions:
    """Stand in for SetEnqueueOptions and remember the options that are active."""

    active: ClassVar[dict[str, object]] = {}
    options: dict[str, object]

    def __init__(self, **options: object) -> None:
        """Keep the options of one enqueue."""
        self.options = options

    def __enter__(self) -> Self:
        """Make the options active."""
        RecordedOptions.active = self.options
        return self

    def __exit__(self, *_: object) -> None:
        """Clear the options."""
        RecordedOptions.active = {}


STORE_KEYS = ["a", "b", "c"]


class StoreStub:
    """An object store with one page of keys. Its delete answers with the keys that it refuses."""

    def __init__(self, refused: dict[str, str]) -> None:
        self.delete_objects = AsyncMock(
            return_value={
                "Errors": [{"Key": key, "Code": code} for key, code in refused.items()]
            }
        )

    def get_paginator(self, name: str) -> StoreStub:
        assert name == "list_objects_v2"
        return self

    async def paginate(
        self, **_: str
    ) -> AsyncIterator[dict[str, list[dict[str, str]]]]:
        yield {"Contents": [{"Key": key} for key in STORE_KEYS]}


@dataclass(slots=True)
class RecordedConnection:
    """A database connection that records its statements, answers queries with fixed rows, and counts the commits."""

    rows: list[object] = field(default_factory=list)
    statements: list[tuple[str, str, object]] = field(default_factory=list)
    commits: int = 0

    async def execute(self, sql: str, *, params: object = None) -> None:
        """Record the statement."""
        self.statements.append(("execute", sql, params))

    async def query(self, sql: str, *, params: object = None) -> list[object]:
        """Record the query and return the fixed rows."""
        self.statements.append(("query", sql, params))
        return self.rows

    async def commit(self) -> None:
        """Count the commit."""
        self.commits += 1
