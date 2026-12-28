import secrets
from asyncio import to_thread
from collections.abc import AsyncGenerator, AsyncIterator, Iterator
from contextlib import asynccontextmanager
from pathlib import Path
from uuid import uuid4

import duckdb
import psycopg
import pytest
from dbos._migration import ensure_dbos_schema, run_dbos_migrations
from psycopg import AsyncConnection
from psycopg.sql import SQL, Identifier, Literal
from pydantic import SecretStr
from sqlalchemy import create_engine

from sync.duckdb import DuckDB
from sync.ducklake import DuckLakePaths, data_path
from sync.models import (
    FullTable,
    ProjectConfig,
    SchemaConfig,
    Strategy,
    SyncConfig,
    TableConfig,
    TableState,
)
from sync.postgres import Postgres as Pg
from sync.settings import settings
from sync.state import write_table_state
from sync.templates import render_template
from sync.views import stages
from sync.views.reconcile import reconcile_views
from tests.constants import (
    DBOS_DATABASE,
    DUCKDB_DATABASE_SETTINGS,
    FILES,
    POSTGRES_URL,
    S3_SECRET_INPUTS,
    TEST_DATABASE,
    TEST_SQL_DIR,
    WORKER,
)
from tests.fixtures.types import (
    Postgres,
    PostgresTestNamespace,
    Psql,
    Storage,
)
from tests.helpers.access import act_as_token, grant_everything
from tests.helpers.core import clone_database, one_worker_at_a_time
from tests.helpers.ducklake import publish_people_catalog
from tests.helpers.state import initialize_schemas


@pytest.fixture(scope="session")
def database(tmp_path_factory: pytest.TempPathFactory) -> str:
    """Give the database that this worker uses. Each xdist worker clones its own from test_template, so workers do not share the functions that the templates install."""
    if WORKER is None:
        return TEST_DATABASE

    return clone_database(
        tmp_path_factory, "test_template", TEST_DATABASE, DUCKDB_DATABASE_SETTINGS
    )


@pytest.fixture(scope="session")
def dbos_database(tmp_path_factory: pytest.TempPathFactory) -> str:
    """Give the DBOS system database of this worker, a clone of dbos_system, because every test that uses it empties the state tables."""
    if WORKER is None:
        return DBOS_DATABASE

    return clone_database(tmp_path_factory, "dbos_system", DBOS_DATABASE)


@pytest.fixture
async def postgres(storage: Storage, database: str) -> AsyncIterator[Postgres]:
    """Own one schema and restore connection settings on every exit path."""
    namespace = PostgresTestNamespace(f"default__test_{secrets.token_hex(8)}")
    dsn = f"{POSTGRES_URL}/{database}"

    async with await psycopg.AsyncConnection.connect(dsn, autocommit=True) as owner:
        await owner.execute(SQL("CREATE SCHEMA {}").format(namespace.identifier))
        try:
            fixture = FILES / "people_partition_10.parquet"
            await to_thread(
                storage.client.fput_object,
                "test-bucket",
                f"{namespace.schema}/people/data.parquet",
                str(fixture),
            )
            async with await psycopg.AsyncConnection.connect(
                dsn, autocommit=True
            ) as connection:
                await connection.execute(
                    render_template(
                        "postgres/create_s3_secret", S3_SECRET_INPUTS, root=TEST_SQL_DIR
                    ).encode()
                )
                await connection.set_autocommit(False)
                await connection.execute(
                    'SELECT config.provision_connections(\'{"test":{"type":"bigquery"}}\')'
                )
                with pytest.MonkeyPatch.context() as patch:
                    patch.setattr(settings, "DBOS_SYSTEM_DATABASE_URL", SecretStr(dsn))
                    try:
                        yield Postgres(
                            connection=connection, dsn=dsn, namespace=namespace
                        )
                    finally:
                        await connection.rollback()
                        await connection.execute("RESET ROLE")
                        await connection.commit()
        finally:
            await owner.execute(
                SQL("DROP SCHEMA {} CASCADE").format(namespace.identifier)
            )


@pytest.fixture(name="duckdb")
def duckdb_connection() -> Iterator[DuckDB]:
    """Provide an isolated in-memory DuckDB facade."""
    connection = duckdb.connect(":memory:")

    try:
        yield DuckDB(connection=connection)
    finally:
        connection.close()


async def drop_catalog_schema(name: str) -> None:
    """Remove one metadata schema from the catalog database."""
    catalog = await psycopg.AsyncConnection.connect(
        settings.DUCKLAKE_CATALOG_URL.get_secret_value(), autocommit=True
    )
    try:
        await catalog.execute(
            SQL("DROP SCHEMA IF EXISTS {} CASCADE").format(Identifier(name))
        )
    finally:
        await catalog.close()


@pytest.fixture
async def catalog_paths(tmp_path: Path) -> AsyncIterator[DuckLakePaths]:
    """Give the test an empty metadata schema of its own in the catalog database."""
    schema = f"default__app_{secrets.token_hex(4)}"
    await drop_catalog_schema(schema)
    try:
        yield DuckLakePaths(
            catalog=f"ducklake:postgres:{settings.DUCKLAKE_CATALOG_URL.get_secret_value()}",
            data=str(tmp_path / "data"),
            metadata_schema=schema,
        )
    finally:
        await drop_catalog_schema(schema)


@pytest.fixture
async def ducklake_catalog(postgres: Postgres) -> Postgres:
    """Publish two DuckLake snapshots of people: 10 rows, then 20 rows.

    The catalog comes from the DuckDB that the sync worker uses, in the catalog
    database. The serving database only reads it, with the reader secrets that the test
    database setup creates. The metadata schema stays after the test, because the reader keeps it locked.
    Each statement commits alone, so each one creates its own snapshot.
    """
    schema = postgres.namespace.schema
    publish_people_catalog(
        schema,
        data_path(schema),
    )
    writer = await psycopg.AsyncConnection.connect(postgres.dsn, autocommit=True)
    try:
        script = render_template(
            "postgres/create_s3_secret",
            S3_SECRET_INPUTS,
            root=TEST_SQL_DIR,
        )
        for statement in filter(str.strip, script.split(";\n")):
            await writer.execute(statement.encode())
    finally:
        await writer.close()
    return postgres


@pytest.fixture
async def ducklake_view(
    ducklake_catalog: Postgres, monkeypatch: pytest.MonkeyPatch
) -> AsyncIterator[Postgres]:
    """Reconcile the people view over the real DuckLake catalog.

    The table has no row rules, so the subject holds the grant (*, *) to read it.

    The published state commits on its own connection, because pg_duckdb refuses
    a transaction that writes both a PostgreSQL table and DuckDB.
    """
    schema = ducklake_catalog.namespace.schema
    table = f"p.{schema}.people"
    config = SyncConfig(
        projects={
            schema.split("__", 1)[0]: ProjectConfig(
                schemas={
                    schema.split("__", 1)[1]: SchemaConfig(
                        connection="test", tables=[FullTable(name=f"p.{schema}.people")]
                    )
                }
            )
        }
    )

    async def source_columns(pg_conn: Pg, table: TableConfig) -> list[tuple[str, str]]:
        return [("cpf", "BIGINT"), ("name", "VARCHAR")]

    monkeypatch.setattr(stages, "column_types_from_duckdb", source_columns)
    await initialize_schemas(ducklake_catalog.backend, config)
    await reconcile_views(ducklake_catalog.backend, config)
    await ducklake_catalog.connection.execute(
        "INSERT INTO config.schemas (connection, project,short_name) VALUES ('test', 'default',%s)",
        (schema.removeprefix("default__"),),
    )
    await ducklake_catalog.connection.execute(
        "INSERT INTO config.tables(name,schema) VALUES (%s,%s)", (table, schema)
    )
    await act_as_token(ducklake_catalog, "dp_api", schema)
    await grant_everything(ducklake_catalog)
    publisher = await psycopg.AsyncConnection.connect(
        ducklake_catalog.dsn, autocommit=True
    )
    try:
        await write_table_state(
            Pg(connection=publisher),
            table,
            TableState(strategy=Strategy.FULL, signature="s"),
        )
        yield ducklake_catalog
    finally:
        await publisher.execute(
            SQL("DELETE FROM {}.state WHERE table_name = {}").format(
                Identifier("data_proxy"), Literal(table)
            )
        )
        await publisher.close()


@pytest.fixture(scope="session")
def dbos_schema(tmp_path_factory: pytest.TempPathFactory, database: str) -> str:
    """Create the DBOS system tables in the test database once for each worker, one worker at a time."""
    engine = create_engine(
        POSTGRES_URL.replace("postgresql://", "postgresql+psycopg://", 1)
        + f"/{database}"
    )
    try:
        with one_worker_at_a_time(tmp_path_factory):
            ensure_dbos_schema(engine, "dbos")
            run_dbos_migrations(engine, "dbos", use_listen_notify=True)
    finally:
        engine.dispose()
    return "dbos"


@pytest.fixture
def psql(database: str) -> Psql:
    """Provide psql against the test database of the PostgreSQL test server."""
    return Psql(database=database)


@asynccontextmanager
async def _prepared_postgres(
    factory: pytest.TempPathFactory, template: str, schema: str
) -> AsyncGenerator[Postgres]:
    name = f"runtime_{uuid4().hex[:8]}"
    await to_thread(clone_database, factory, template, name, DUCKDB_DATABASE_SETTINGS)
    dsn = f"{POSTGRES_URL}/{name}"
    try:
        async with await AsyncConnection.connect(dsn) as connection:
            try:
                yield Postgres(connection, dsn, PostgresTestNamespace(schema))
            finally:
                await connection.rollback()
    finally:
        async with await AsyncConnection.connect(
            f"{POSTGRES_URL}/postgres", autocommit=True
        ) as admin:
            await admin.execute(
                SQL("DROP DATABASE {} WITH (FORCE)").format(Identifier(name))
            )


@pytest.fixture
async def isolated_postgres(
    tmp_path_factory: pytest.TempPathFactory,
) -> AsyncIterator[Postgres]:
    """Provide committed-session isolation over the prepared application schema."""
    async with _prepared_postgres(
        tmp_path_factory, "test_template", "data_proxy"
    ) as pg:
        yield pg


@pytest.fixture
async def catalog_postgres(
    tmp_path_factory: pytest.TempPathFactory,
) -> AsyncIterator[Postgres]:
    """Provide the prepared catalog schema without sharing rows with other tests."""
    async with _prepared_postgres(tmp_path_factory, "catalog_template", "signer") as pg:
        yield pg
