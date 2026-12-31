from collections.abc import AsyncGenerator, AsyncIterator
from contextlib import asynccontextmanager, closing
from pathlib import Path
from unittest.mock import AsyncMock
from uuid import uuid4

import duckdb as duckdb_module
import psycopg
import pytest
from psycopg.sql import SQL, Identifier, Literal

from sync.dbos import steps, workflows
from sync.duckdb import DuckDB, limits_sql
from sync.ducklake import (
    DuckLakePaths,
    apply_maintenance,
    attach_catalog,
    commit_table,
    configure_catalog,
    current_snapshot_id,
    publish_tables,
)
from sync.executor import Executor
from sync.models import (
    FullTable,
    LoadedConfig,
    PartitionChange,
    PartitionedTablePlan,
    ProjectConfig,
    SchemaConfig,
    SyncConfig,
    SyncPlan,
)
from sync.postgres import Postgres
from sync.settings import settings
from sync.state import read_table_signature
from sync.types import DatabaseRow, DuckDBParams
from tests.constants import PARQUET
from tests.helpers.dbos import workflow_body
from tests.helpers.ducklake import attach_ducklake, write_tagged_rows
from tests.helpers.state import partition, sync_config


async def test_each_schema_writes_to_its_own_metadata_schema(tmp_path: Path) -> None:
    """Keep the metadata of two schemas apart in one catalog database."""
    names = [f"catalog_{uuid4().hex[:8]}" for _ in range(2)]
    async with await psycopg.AsyncConnection.connect(
        settings.DUCKLAKE_CATALOG_URL.get_secret_value(), autocommit=True
    ) as catalog:
        try:
            with closing(duckdb_module.connect()) as connection:
                duckdb_conn = DuckDB(connection=connection)
                for index, name in enumerate(names):
                    paths = DuckLakePaths(
                        catalog=f"ducklake:postgres:{settings.DUCKLAKE_CATALOG_URL.get_secret_value()}",
                        data=str(tmp_path / name),
                        metadata_schema=name,
                    )
                    await attach_catalog(duckdb_conn, paths, encrypted=False)
                    connection.execute(f"CREATE TABLE dl.items AS SELECT {index} AS id")
                    connection.execute("DETACH dl")

                found = await catalog.execute(
                    "SELECT schema_name FROM information_schema.schemata WHERE schema_name = ANY(%s) ORDER BY 1",
                    [names],
                )
                assert [row[0] for row in await found.fetchall()] == sorted(names)
                for name in names:
                    tables = await catalog.execute(
                        SQL(
                            "SELECT count(*) FROM {}.ducklake_table WHERE table_name = 'items'"
                        ).format(Identifier(name))
                    )
                    assert await tables.fetchone() == (1,)
        finally:
            for name in names:
                await catalog.execute(
                    SQL("DROP SCHEMA IF EXISTS {} CASCADE").format(Identifier(name))
                )


async def test_migration_preserves_scoped_metadata_reader_grants(
    duckdb: DuckDB, catalog_paths: DuckLakePaths
) -> None:
    """Default privileges cover migrated metadata without granting another schema."""
    schema = catalog_paths.metadata_schema
    reader = f"schema_{schema}"
    async with await psycopg.AsyncConnection.connect(
        settings.DUCKLAKE_CATALOG_URL.get_secret_value(), autocommit=True
    ) as catalog:
        await catalog.execute(
            SQL(
                "SELECT provision.create_reader({schema_name}, {signer_login}, {writer_role})"
            )
            .format(
                schema_name=Literal(schema),
                signer_login=Literal("test"),
                writer_role=Literal("test"),
            )
            .as_string(None)
            .encode()
        )
        try:
            await duckdb.execute(
                SQL(
                    "ATTACH {catalog} AS dl (DATA_PATH {data}, METADATA_SCHEMA {schema}, "
                    "DATA_INLINING_ROW_LIMIT 0, DUCKLAKE_VERSION '1.0')"
                )
                .format(
                    catalog=Literal(catalog_paths.catalog),
                    data=Literal(catalog_paths.data),
                    schema=Literal(schema),
                )
                .as_string(None)
            )
            await duckdb.execute("CREATE TABLE dl.items AS SELECT 1 AS id")
            await duckdb.execute("DETACH dl")
            await attach_catalog(duckdb, catalog_paths, encrypted=False)
            await duckdb.execute("DETACH dl")
            cursor = await catalog.execute(
                "SELECT tablename FROM pg_tables WHERE schemaname = %s", [schema]
            )
            tables = await cursor.fetchall()
            await catalog.execute(
                SQL("CREATE SCHEMA {}; CREATE TABLE {}.private (id int)").format(
                    Identifier(f"{schema}_other"), Identifier(f"{schema}_other")
                )
            )
            await catalog.execute(SQL("SET ROLE {}").format(Identifier(reader)))
            cursor = await catalog.execute(
                SQL(
                    "SELECT value FROM {}.ducklake_metadata WHERE key = 'version'"
                ).format(Identifier(schema))
            )
            assert await cursor.fetchall() == [("1.1",)]
            for (table,) in tables:
                await catalog.execute(
                    SQL("SELECT count(*) FROM {}.{}").format(
                        Identifier(schema), Identifier(table)
                    )
                )
            with pytest.raises(psycopg.errors.InsufficientPrivilege):
                await catalog.execute(
                    SQL("SELECT * FROM {}.private").format(
                        Identifier(f"{schema}_other")
                    )
                )
        finally:
            await catalog.execute("RESET ROLE")
            await catalog.execute(
                SQL(
                    "DROP OWNED BY {}; DROP ROLE {}; DROP SCHEMA IF EXISTS {} CASCADE"
                ).format(
                    Identifier(reader),
                    Identifier(reader),
                    Identifier(f"{schema}_other"),
                )
            )


async def test_configure_catalog_sets_the_row_group_size(
    duckdb: DuckDB, catalog_paths: DuckLakePaths
) -> None:
    """DuckDB reads row groups of 100000 rows or more fastest, and the bytes limit bounds the memory of wide rows."""
    await configure_catalog(duckdb, catalog_paths, encrypted=False)

    rows = await duckdb.query(
        "SELECT value FROM dl.options() WHERE option_name = 'parquet_row_group_size'"
    )

    assert rows == [("122880",)]


async def test_wide_rows_are_written_in_row_groups_of_limited_size(
    duckdb: DuckDB, catalog_paths: DuckLakePaths, tmp_path: Path
) -> None:
    """A row group is in memory while DuckDB writes it, so 122880 rows of 10 KB each need more than 1 GB. 8000 rows of 10 KB stay under the rows limit and go over the bytes limit."""
    duckdb.connection.execute(limits_sql(tmp_path / "spill"))
    await configure_catalog(duckdb, catalog_paths, encrypted=False)
    duckdb.connection.execute("CREATE TABLE dl.wide (id INTEGER, body VARCHAR)")
    duckdb.connection.execute(
        "INSERT INTO dl.wide SELECT i, repeat('x', 10000) || i FROM range(8000) t(i)"
    )

    rows = await duckdb.query(
        f"""
        SELECT count(DISTINCT row_group_id)
        FROM parquet_metadata('{catalog_paths.data}/**/*.parquet')
        """
    )

    groups = rows[0][0]
    assert isinstance(groups, int)
    assert groups > 1


async def test_a_failed_publish_keeps_the_state_of_the_tables_that_committed(
    duckdb: DuckDB, dbos_conn: psycopg.AsyncConnection, tmp_path: Path
) -> None:
    """Skip the committed tables in the next run: their signature stays although the third table fails."""
    names = ["p.d.a", "p.d.b", "p.d.c"]
    config = sync_config(
        [FullTable(name=name, resolved_schema="app") for name in names]
    )
    plan = SyncPlan(
        schema_name="app",
        signatures={name: f"sig-{name}" for name in names},
        paths={
            "p.d.a": [PARQUET],
            "p.d.b": [PARQUET],
            "p.d.c": [str(tmp_path / "missing.parquet")],
        },
    )
    pg_conn = Postgres(connection=dbos_conn)
    await attach_ducklake(duckdb, tmp_path)

    with pytest.raises(duckdb_module.Error):
        await publish_tables(duckdb, pg_conn, config, plan, set(names))

    assert [await read_table_signature(pg_conn, name) for name in names] == [
        "sig-p.d.a",
        "sig-p.d.b",
        None,
    ]


class TestBatchedPartitionCommit:
    """One file can hold several contiguous partitions, and a commit replaces only the partitions of the batches."""

    @pytest.mark.parametrize(
        ("batches", "expected_new"),
        [
            pytest.param(
                [["0", "10"]],
                list(range(20)),
                id="one-batch-of-contiguous-partitions",
            ),
            pytest.param(
                [["0"], ["20"]],
                [*range(10), *range(20, 30)],
                id="an-unchanged-partition-between-two-batches-keeps-its-rows",
            ),
        ],
    )
    async def test_replaces_only_the_rows_of_the_changed_partitions(
        self,
        duckdb: DuckDB,
        catalog_paths: DuckLakePaths,
        tmp_path: Path,
        batches: list[list[str]],
        expected_new: list[int],
    ) -> None:
        duckdb.connection.execute(limits_sql(tmp_path / "spill"))
        await configure_catalog(duckdb, catalog_paths, encrypted=False)
        table = FullTable(
            name="p.d.people", resolved_schema=catalog_paths.metadata_schema
        )
        physical = {pid: partition(pid) for pid in ("0", "10", "20")}
        first = write_tagged_rows(tmp_path / "first.parquet", 0, 30, "old")
        await commit_table(
            duckdb,
            table,
            [first],
            PartitionedTablePlan(
                table_signature="sig",
                full_rebuild=True,
                current_partitions=physical,
                changes={
                    pid: PartitionChange(
                        kind="add", partition_id=pid, current=item, path=first
                    )
                    for pid, item in physical.items()
                },
            ),
        )

        paths: list[str] = []
        changes: dict[str, PartitionChange] = {}
        for index, batch in enumerate(batches):
            path = write_tagged_rows(
                tmp_path / f"batch-{index}.parquet",
                int(batch[0]),
                int(batch[-1]) + 10,
                "new",
            )
            paths.append(path)
            for pid in batch:
                changes[pid] = PartitionChange(
                    kind="update",
                    partition_id=pid,
                    current=physical[pid],
                    previous=physical[pid],
                    path=path,
                )

        await commit_table(
            duckdb,
            table,
            paths,
            PartitionedTablePlan(
                table_signature="sig",
                full_rebuild=False,
                current_partitions=physical,
                changes=changes,
            ),
        )

        rows = await duckdb.query("SELECT cpf, tag FROM dl.people ORDER BY cpf")
        assert rows == [
            (cpf, "new" if cpf in expected_new else "old") for cpf in range(30)
        ]


class TestApplyMaintenance:
    """Maintenance runs on a real catalog and keeps the table readable."""

    @pytest.mark.parametrize(
        "expiration",
        [pytest.param("7d", id="default"), pytest.param("30d", id="thirty-days")],
    )
    async def test_keeps_the_rows_and_returns_the_current_snapshot(
        self,
        duckdb: DuckDB,
        catalog_paths: DuckLakePaths,
        monkeypatch: pytest.MonkeyPatch,
        expiration: str,
    ) -> None:
        monkeypatch.setattr(
            settings.duckdb_backend.ducklake, "snapshot_expiration", expiration
        )
        await attach_catalog(duckdb, catalog_paths, encrypted=False)
        duckdb.connection.execute("CREATE TABLE dl.items (id INTEGER)")
        duckdb.connection.execute("INSERT INTO dl.items VALUES (1)")
        duckdb.connection.execute("INSERT INTO dl.items VALUES (2)")
        duckdb.connection.execute("DETACH dl")

        snapshot_id = await apply_maintenance(duckdb, catalog_paths, encrypted=False)

        assert snapshot_id == await current_snapshot_id(duckdb)
        rows = duckdb.connection.execute("SELECT id FROM dl.items ORDER BY id")
        assert rows.fetchall() == [(1,), (2,)]


@pytest.fixture
async def maintenance_paths(
    duckdb: DuckDB, catalog_paths: DuckLakePaths
) -> AsyncIterator[DuckLakePaths]:
    """Release the catalog reader before its metadata schema fixture drops the schema."""
    try:
        yield catalog_paths
    finally:
        databases = duckdb.connection.execute(
            "SELECT database_name FROM duckdb_databases()"
        ).fetchall()
        if ("dl",) in databases:
            duckdb.connection.execute("DETACH dl")


async def test_maintenance_limits_snapshot_count_without_losing_current_rows(
    duckdb: DuckDB, maintenance_paths: DuckLakePaths, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Expire by count even when every snapshot is younger than the age cap."""
    monkeypatch.setattr(settings.duckdb_backend.ducklake, "max_snapshots", 5)
    await attach_catalog(duckdb, maintenance_paths, encrypted=False)
    duckdb.connection.execute("CREATE TABLE dl.items (id INTEGER)")
    for value in range(8):
        duckdb.connection.execute("INSERT INTO dl.items VALUES (?)", [value])
    before = duckdb.connection.execute(
        "SELECT snapshot_id FROM dl.snapshots() ORDER BY snapshot_id"
    ).fetchall()
    assert len(before) > 5
    duckdb.connection.execute("DETACH dl")

    current = await apply_maintenance(duckdb, maintenance_paths, encrypted=False)

    retained = duckdb.connection.execute(
        "SELECT snapshot_id FROM dl.snapshots() ORDER BY snapshot_id"
    ).fetchall()
    assert len(retained) == 5
    assert retained[-1] == (current,)
    assert retained[0][0] > before[0][0]
    assert duckdb.connection.execute(
        "SELECT id FROM dl.items ORDER BY id"
    ).fetchall() == [(i,) for i in range(8)]


@pytest.mark.parametrize("maximum", [5, 100], ids=["age-and-count", "age-only"])
async def test_retention_expires_old_snapshots_even_inside_the_count_window(
    duckdb: DuckDB,
    maintenance_paths: DuckLakePaths,
    monkeypatch: pytest.MonkeyPatch,
    maximum: int,
) -> None:
    monkeypatch.setattr(settings.duckdb_backend.ducklake, "max_snapshots", maximum)
    await attach_catalog(duckdb, maintenance_paths, encrypted=False)
    duckdb.connection.execute("CREATE TABLE dl.items(id INTEGER)")
    for i in range(8):
        duckdb.connection.execute("INSERT INTO dl.items VALUES (?)", [i])
    ids = duckdb.connection.execute(
        "SELECT snapshot_id FROM dl.snapshots() ORDER BY snapshot_id"
    ).fetchall()
    old = ids[-2][0]
    duckdb.connection.execute("DETACH dl")
    async with await psycopg.AsyncConnection.connect(
        settings.DUCKLAKE_CATALOG_URL.get_secret_value(),
        autocommit=True,
        options="-c statement_timeout=10000",
    ) as catalog:
        await catalog.execute(
            SQL(
                "UPDATE {}.ducklake_snapshot SET snapshot_time = now() - interval '8 days' WHERE snapshot_id = %s"
            ).format(Identifier(maintenance_paths.metadata_schema)),
            (old,),
        )
    current = await apply_maintenance(duckdb, maintenance_paths, encrypted=False)
    retained = duckdb.connection.execute(
        "SELECT snapshot_id FROM dl.snapshots()"
    ).fetchall()
    assert (old,) not in retained
    assert (current,) in retained
    assert len(retained) <= maximum
    assert duckdb.connection.execute("SELECT count(*) FROM dl.items").fetchone() == (8,)


async def test_snapshot_count_uses_actual_rows_when_identifiers_have_gaps(
    duckdb: DuckDB, maintenance_paths: DuckLakePaths
) -> None:
    await attach_catalog(duckdb, maintenance_paths, encrypted=False)
    duckdb.connection.execute("CREATE TABLE dl.items(id INTEGER)")
    for i in range(8):
        duckdb.connection.execute("INSERT INTO dl.items VALUES (?)", [i])
    ids = duckdb.connection.execute(
        "SELECT snapshot_id FROM dl.snapshots() ORDER BY snapshot_id"
    ).fetchall()
    duckdb.connection.execute(
        "CALL ducklake_expire_snapshots('dl', versions => ?)",
        [[ids[-2][0], ids[-4][0]]],
    )
    duckdb.connection.execute("DETACH dl")
    current = await apply_maintenance(duckdb, maintenance_paths, encrypted=False)
    retained = duckdb.connection.execute(
        "SELECT snapshot_id FROM dl.snapshots() ORDER BY snapshot_id"
    ).fetchall()
    assert len(retained) == 5
    assert retained[-1] == (current,)


async def test_expiration_keeps_the_current_snapshot_even_when_it_is_old(
    duckdb: DuckDB, maintenance_paths: DuckLakePaths
) -> None:
    await attach_catalog(duckdb, maintenance_paths, encrypted=False)
    duckdb.connection.execute("CREATE TABLE dl.items(id INTEGER)")
    duckdb.connection.execute("INSERT INTO dl.items VALUES (1)")
    current = await current_snapshot_id(duckdb)
    duckdb.connection.execute("DETACH dl")
    async with await psycopg.AsyncConnection.connect(
        settings.DUCKLAKE_CATALOG_URL.get_secret_value(), autocommit=True
    ) as catalog:
        await catalog.execute(
            SQL(
                "UPDATE {}.ducklake_snapshot SET snapshot_time = now() - interval '8 days'"
            ).format(Identifier(maintenance_paths.metadata_schema))
        )
    await attach_catalog(duckdb, maintenance_paths, encrypted=False)
    executor = Executor[DuckDBParams, list[DatabaseRow]](conn=duckdb)
    expired = await executor.query(
        "duckdb/expired_snapshots",
        mapping={
            "retention_interval": Literal("7 days"),
            "max_snapshots": Literal(5),
        },
        expect=tuple[int],
    )
    assert (current,) not in expired
    assert len(expired) > 0
    await executor.execute(
        "duckdb/expire_snapshots", params=[[row[0] for row in expired]]
    )
    assert duckdb.connection.execute(
        "SELECT snapshot_id FROM dl.snapshots()"
    ).fetchall() == [(current,)]
    assert duckdb.connection.execute("SELECT id FROM dl.items").fetchall() == [(1,)]


@pytest.mark.parametrize("initialized", [True, False], ids=["idle", "uninitialized"])
async def test_scheduled_maintenance_preserves_idle_data_without_creating_catalogs(
    duckdb: DuckDB,
    maintenance_paths: DuckLakePaths,
    monkeypatch: pytest.MonkeyPatch,
    initialized: bool,
) -> None:
    """The timer expires idle history but does not create a missing catalog."""
    schema = maintenance_paths.metadata_schema
    old = None
    if initialized:
        await attach_catalog(duckdb, maintenance_paths, encrypted=False)
        duckdb.connection.execute("CREATE TABLE dl.items (id INTEGER)")
        for value in range(8):
            duckdb.connection.execute("INSERT INTO dl.items VALUES (?)", [value])
        ids = duckdb.connection.execute(
            "SELECT snapshot_id FROM dl.snapshots() ORDER BY snapshot_id"
        ).fetchall()
        old = ids[-2][0]
        duckdb.connection.execute("DETACH dl")
        async with await psycopg.AsyncConnection.connect(
            settings.DUCKLAKE_CATALOG_URL.get_secret_value(), autocommit=True
        ) as catalog:
            await catalog.execute(
                SQL(
                    "UPDATE {}.ducklake_snapshot SET snapshot_time = now() - interval '8 days' WHERE snapshot_id = %s"
                ).format(Identifier(schema)),
                (old,),
            )

    @asynccontextmanager
    async def connect() -> AsyncGenerator[DuckDB]:
        yield duckdb

    document = SyncConfig(
        projects={
            schema.split("__", 1)[0]: ProjectConfig(
                schemas={
                    schema.split("__", 1)[1]: SchemaConfig(
                        connection="test",
                    )
                }
            )
        }
    ).model_dump_json()
    monkeypatch.setattr(
        workflows,
        "load_sync_config",
        AsyncMock(return_value=LoadedConfig(revision="r", document=document)),
    )
    monkeypatch.setattr(
        workflows, "catalog_exists", workflow_body(steps.catalog_exists)
    )
    monkeypatch.setattr(
        workflows,
        "apply_ducklake_maintenance",
        workflow_body(steps.apply_ducklake_maintenance),
    )

    def paths(name: str) -> DuckLakePaths:
        assert name == schema
        return maintenance_paths

    monkeypatch.setattr(DuckLakePaths, "for_schema", staticmethod(paths))
    monkeypatch.setattr(DuckDB, "connect", connect)

    await workflow_body(workflows.maintain_schema)(schema)

    assert await workflow_body(steps.catalog_exists)(schema) is initialized
    if initialized:
        retained = duckdb.connection.execute(
            "SELECT snapshot_id FROM dl.snapshots()"
        ).fetchall()
        assert len(retained) <= 5
        assert (old,) not in retained
        assert (await current_snapshot_id(duckdb),) in retained
        assert duckdb.connection.execute(
            "SELECT id FROM dl.items ORDER BY id"
        ).fetchall() == [(i,) for i in range(8)]
