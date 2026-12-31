from collections.abc import AsyncIterator, Awaitable, Callable
from contextlib import closing
from dataclasses import dataclass, field
from datetime import UTC, datetime
from types import SimpleNamespace
from typing import final
from unittest.mock import AsyncMock

import duckdb
import psycopg
import pytest
from psycopg.sql import SQL, Identifier
from pydantic import SecretStr

from sync import extraction
from sync.dbos import steps, workflows
from sync.duckdb import DuckDB
from sync.models import (
    DumpTask,
    FullTable,
    LoadedConfig,
    ProjectConfig,
    SchemaConfig,
    SyncConfig,
)
from sync.settings import settings
from sync.sources import registry
from sync.sources.connections import Connection
from sync.views import stages
from tests.constants import S3_ACCESS_KEY, S3_ENDPOINT, S3_SECRET_KEY
from tests.fixtures.types import Postgres, RecordedOptions
from tests.helpers.access import act_as_token, grant_everything
from tests.helpers.core import one_worker_at_a_time, scalar
from tests.helpers.dbos import workflow_body
from tests.helpers.state import initialize_schemas


@final
@dataclass(frozen=True, slots=True)
class RangeSource:
    """A source of 20 rows. A table named broken fails when DuckDB reads it, and not when it plans."""

    name: str = "range"

    def configure(self, name: str, connection: Connection) -> RangeSource:
        """Build a settings-free test source."""
        return RangeSource()

    def validate(self, table: str) -> None:
        """Accept every test table reference."""

    def prepare(self, table: str) -> SQL:
        """Require no external setup for the test source."""
        return SQL("SELECT 1;")

    def scan(self, table: str) -> SQL:
        """Return the rows of the table as a DuckDB expression."""
        if table.endswith(".broken"):
            return SQL(
                "(SELECT i AS cpf, 'name_' || i AS name FROM range(20) AS t(i) WHERE error('extraction exploded'))"
            )

        if table.endswith(".documents"):
            return SQL(
                "(SELECT i AS id, 'g' || (i % 3) AS grp, i % 10 AS qty,"
                " to_json({'k': 'k' || (i % 3), 'n': i % 5})::JSON AS payload,"
                " {'a': i % 4, 'b': 's' || (i % 2)} AS doc,"
                " ['t' || (i % 2), 'common'] AS tags,"
                " (i % 100 / 4.0)::DECIMAL(18, 2) AS amount,"
                " TIMESTAMP '2026-01-01 00:00:00' + to_seconds(i) AS stamp FROM range(60) AS t(i))"
            )

        return SQL("(SELECT i AS cpf, 'name_' || i AS name FROM range(20) AS t(i))")

    async def modified(self, table: str) -> str:
        """Return a value that never changes, so a second run finds nothing to do."""
        return "modified"

    async def close(self) -> None:
        """Release no resources."""


# The columns of the table of documents: a JSON column, a struct, a list and a decimal.
DOCUMENT_COLUMNS = [
    ("id", "BIGINT"),
    ("grp", "VARCHAR"),
    ("qty", "BIGINT"),
    ("payload", "JSON"),
    ("doc", "STRUCT(a BIGINT, b VARCHAR)"),
    ("tags", "VARCHAR[]"),
    ("amount", "DECIMAL(18,2)"),
    ("stamp", "TIMESTAMP"),
]

# The steps that the run performs for real. The others reach Kubernetes, Redis or PostgREST.
REAL_STEPS = (
    "build_sync_work",
    "record_scope",
    "seed_schemas",
    "reconcile_idle_schemas",
    "extract_task",
    "record_dump_failure",
    "commit_ducklake_snapshot",
    "apply_ducklake_maintenance",
)


@dataclass
class Pipeline:
    """One schema with a table that dumps well and a table that fails, and the run over them."""

    pg: Postgres
    schema: str
    config: SyncConfig
    reloads: AsyncMock
    load: AsyncMock
    extractions: list[str] = field(default_factory=list)

    @property
    def good(self) -> str:
        """The table that dumps well."""
        return f"p.{self.schema}.people"

    @property
    def broken(self) -> str:
        """The table that fails when DuckDB reads it."""
        return f"p.{self.schema}.broken"

    @property
    def documents(self) -> str:
        """The table with a JSON column, a struct, a list and a decimal."""
        return f"p.{self.schema}.documents"

    def only_the_documents_table(self) -> None:
        """Serve only the table of documents in the next runs."""
        schema = self.config.schemas[self.schema]
        documents = SyncConfig(
            projects={
                self.schema.split("__", 1)[0]: ProjectConfig(
                    schemas={
                        self.schema.split("__", 1)[1]: schema.model_copy(
                            update={"tables": [FullTable(name=self.documents)]}
                        )
                    }
                )
            }
        )
        self.config = documents
        self.load.return_value = LoadedConfig(
            revision="3", document=documents.model_dump_json()
        )

    def only_the_good_table(self) -> None:
        """Take the table that fails out of the configuration of the next runs."""
        schema = self.config.schemas[self.schema]
        good = SyncConfig(
            projects={
                self.schema.split("__", 1)[0]: ProjectConfig(
                    schemas={
                        self.schema.split("__", 1)[1]: schema.model_copy(
                            update={
                                "tables": [
                                    t for t in schema.tables if t.name == self.good
                                ]
                            }
                        )
                    }
                )
            }
        )
        self.load.return_value = LoadedConfig(
            revision="2", document=good.model_dump_json()
        )

    async def run(self, context: dict[str, list[str]] | None = None) -> None:
        """Run the sync workflow body once."""
        await workflow_body(workflows.run_sync)(datetime.now(UTC), context)


@pytest.fixture(scope="session")
def duckdb_extensions(tmp_path_factory: pytest.TempPathFactory) -> None:
    """Install the extensions that `DuckDB.connect` loads. The image has them, and a machine without them gets them once."""
    with (
        one_worker_at_a_time(tmp_path_factory),
        closing(duckdb.connect()) as connection,
    ):
        for extension in ("httpfs", "ducklake", "postgres_scanner"):
            connection.install_extension(extension)


@pytest.fixture
async def pipeline(
    postgres: Postgres, monkeypatch: pytest.MonkeyPatch, request: pytest.FixtureRequest
) -> AsyncIterator[Pipeline]:
    """Wire run_sync to its real steps, and clean the data that the run leaves behind."""
    request.getfixturevalue("duckdb_extensions")
    schema = postgres.namespace.schema
    monkeypatch.setattr(registry.sources, "sources", {"range": RangeSource()})
    monkeypatch.setitem(settings.connections, "range", Connection(type="range"))
    config = SyncConfig(
        projects={
            schema.split("__", 1)[0]: ProjectConfig(
                schemas={
                    schema.split("__", 1)[1]: SchemaConfig(
                        connection="range",
                        tables=[
                            FullTable(name=f"p.{schema}.people"),
                            FullTable(name=f"p.{schema}.broken"),
                        ],
                    )
                }
            )
        }
    )
    reloads = AsyncMock()
    load = AsyncMock(
        return_value=LoadedConfig(revision="1", document=config.model_dump_json())
    )
    pipeline = Pipeline(
        pg=postgres, schema=schema, config=config, reloads=reloads, load=load
    )

    monkeypatch.setattr(settings, "PG_DATABASE_URL", SecretStr(postgres.dsn))
    monkeypatch.setattr(settings, "S3_ENDPOINT", S3_ENDPOINT)
    monkeypatch.setattr(settings, "S3_ACCESS_KEY", S3_ACCESS_KEY)
    monkeypatch.setattr(settings, "S3_SECRET_KEY", SecretStr(S3_SECRET_KEY))

    async def source_columns(pg_conn: object, table: object) -> list[tuple[str, str]]:
        if str(getattr(table, "name", "")).endswith(".documents"):
            return DOCUMENT_COLUMNS

        return [("cpf", "BIGINT"), ("name", "VARCHAR")]

    monkeypatch.setattr(stages, "column_types_from_duckdb", source_columns)

    real_extraction = extraction.run_extraction

    async def counted(
        duckdb_conn: DuckDB, task: DumpTask, report: Callable[..., Awaitable[None]]
    ) -> None:
        pipeline.extractions.append(task.table)
        await real_extraction(duckdb_conn, task, report)

    monkeypatch.setattr(steps, "run_extraction", counted)

    for name in REAL_STEPS:
        body = workflow_body(getattr(steps, name))
        monkeypatch.setattr(steps, name, body)
        if hasattr(workflows, name):
            monkeypatch.setattr(workflows, name, body)

    async def enqueue(
        queue: str, workflow: Callable[..., Awaitable[object]], *args: object
    ) -> object:
        result = await workflow_body(workflow)(*args)

        async def get_result() -> object:
            return result

        return SimpleNamespace(
            get_result=get_result, workflow_id=f"workflow-{id(result)}-{len(args)}"
        )

    monkeypatch.setattr(
        workflows,
        "DBOS",
        SimpleNamespace(workflow_id="run-1", enqueue_workflow_async=enqueue),
    )
    monkeypatch.setattr(workflows, "SetEnqueueOptions", RecordedOptions)
    monkeypatch.setattr(workflows, "run_provision", AsyncMock())
    monkeypatch.setattr(workflows, "publish_swagger_schemas", AsyncMock())
    monkeypatch.setattr(workflows, "finalize_run", AsyncMock())
    monkeypatch.setattr(workflows, "reload_postgrest", reloads)
    monkeypatch.setattr(workflows, "load_sync_config", load)

    await initialize_schemas(postgres.backend, config)
    try:
        yield pipeline
    finally:
        cleanup = await psycopg.AsyncConnection.connect(postgres.dsn, autocommit=True)
        try:
            app = Identifier("data_proxy")
            for table in (pipeline.good, pipeline.broken, pipeline.documents):
                await cleanup.execute(
                    SQL("DELETE FROM {}.state WHERE table_name = %s").format(app),
                    (table,),
                )
            await cleanup.execute(
                "DELETE FROM syncs.scope WHERE schema_name = %s",
                (schema,),
            )
            await cleanup.execute(
                "DELETE FROM syncs.error_log WHERE fields ->> 'table' LIKE %s",
                (f"p.{schema}.%",),
            )
        finally:
            await cleanup.close()


async def served(pipeline: Pipeline, table: str) -> int:
    """Count the rows that a client of the data API reads from the view of a table.

    The tables of the pipeline have no row rules, so the client holds the grant (*, *) to read them.
    """
    pg = pipeline.pg
    await act_as_token(pg, "dp_api", pipeline.schema)
    await grant_everything(pg)
    count = await scalar(pg, f'SELECT count(*) FROM "{pipeline.schema}"."{table}"')
    assert isinstance(count, int)

    return count


async def read_signature(pipeline: Pipeline, table: str) -> str | None:
    """Return the signature that the sync worker stored for a table, or None."""
    row = await (
        await pipeline.pg.connection.execute(
            b"SELECT state ->> 'signature' FROM data_proxy.state WHERE table_name = %s",
            (table,),
        )
    ).fetchone()

    return None if row is None else str(row[0])
