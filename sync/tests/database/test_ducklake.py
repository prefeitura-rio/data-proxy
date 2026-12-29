from pathlib import Path
from typing import Final

import duckdb as duckdb_module
import pytest
from psycopg.sql import SQL, Identifier, Literal

from sync.duckdb import DuckDB
from sync.ducklake import (
    DuckLakePaths,
    attach_catalog,
    commit_table,
    drop_tables_except,
    ensure_table,
    evolve_table_schema,
)
from sync.executor import Executor
from sync.models import (
    DuckLakePartition,
    DuckLakePartitionTransform,
    DuckLakeTableConfig,
    FullTable,
    PartitionChange,
    PartitionedTablePlan,
)
from sync.settings import settings
from sync.templates import render_template
from sync.types import DatabaseRow, DescribeRow, DuckDBParams
from sync.utils import RemovalLimitError
from tests.constants import PARQUET, TEST_SQL_DIR
from tests.helpers.core import exactly
from tests.helpers.ducklake import (
    attach_ducklake,
    create_ducklake_table,
    data_files,
    ducklake_columns,
    ducklake_row_count,
    snapshot_count,
    write_unsorted_batches,
)
from tests.helpers.state import partition


async def test_writer_creates_ducklake_1_1(duckdb: DuckDB, tmp_path: Path) -> None:
    """New catalogs use the format that the upgraded readers support."""
    await attach_ducklake(duckdb, tmp_path)

    assert await duckdb.query(
        "SELECT value FROM __ducklake_metadata_dl.ducklake_metadata WHERE key = 'version'"
    ) == [("1.1",)]


@pytest.mark.parametrize("backend", ["sqlite", "postgres"])
async def test_writer_migrates_legacy_catalog_without_rewriting_data(
    duckdb: DuckDB, tmp_path: Path, catalog_paths: DuckLakePaths, backend: str
) -> None:
    """Migration preserves rows, deletions and historical snapshots, even without a new publish."""
    paths = (
        catalog_paths
        if backend == "postgres"
        else DuckLakePaths(
            catalog=f"ducklake:sqlite:{tmp_path / 'catalog.sqlite'}",
            data=str(tmp_path / "data"),
            metadata_schema="main",
        )
    )
    await duckdb.execute(
        SQL(
            "ATTACH {catalog} AS dl (DATA_PATH {data}, METADATA_SCHEMA {schema}, "
            "DATA_INLINING_ROW_LIMIT 0, DUCKLAKE_VERSION '1.0')"
        )
        .format(
            catalog=Literal(paths.catalog),
            data=Literal(paths.data),
            schema=Literal(paths.metadata_schema),
        )
        .as_string(None)
    )
    await duckdb.execute("CREATE TABLE dl.items AS SELECT 1 AS id")
    await duckdb.execute("INSERT INTO dl.items VALUES (2), (3)")
    await duckdb.execute("DELETE FROM dl.items WHERE id = 2")
    snapshots = await duckdb.query(
        "SELECT snapshot_id FROM ducklake_snapshots('dl') ORDER BY snapshot_id"
    )
    files = await duckdb.query(
        "SELECT filename, sha256(content) FROM read_blob(?) ORDER BY filename",
        params=[str(tmp_path / "**/*.parquet")],
    )
    assert await duckdb.query(
        "SELECT value FROM __ducklake_metadata_dl.ducklake_metadata WHERE key = 'version'"
    ) == [("1.0",)]
    await duckdb.execute("DETACH dl")

    for _ in range(2):
        await attach_catalog(duckdb, paths, encrypted=False)
        assert await duckdb.query(
            "SELECT value FROM __ducklake_metadata_dl.ducklake_metadata WHERE key = 'version'"
        ) == [("1.1",)]
        assert await duckdb.query("SELECT id FROM dl.items ORDER BY id") == [(1,), (3,)]
        assert await duckdb.query("SELECT id FROM dl.items AT (VERSION => 1)") == [(1,)]
        assert (
            await duckdb.query(
                "SELECT snapshot_id FROM ducklake_snapshots('dl') ORDER BY snapshot_id"
            )
            == snapshots
        )
        assert (
            await duckdb.query(
                "SELECT filename, sha256(content) FROM read_blob(?) ORDER BY filename",
                params=[str(tmp_path / "**/*.parquet")],
            )
            == files
        )
        await duckdb.execute("DETACH dl")


async def test_writer_keeps_positional_deletes_readable_as_parquet(
    duckdb: DuckDB, tmp_path: Path
) -> None:
    """Notebook readers require positional Parquet deletes, not deletion vectors."""
    await attach_ducklake(duckdb, tmp_path)
    await duckdb.execute("CREATE TABLE dl.items AS SELECT i AS id FROM range(10) t(i)")
    await duckdb.execute("DELETE FROM dl.items WHERE id = 0")
    files = await duckdb.query(
        "SELECT delete_file FROM ducklake_list_files('dl', 'items')"
    )
    assert len(files) == 1
    deleted = files[0][0]
    assert isinstance(deleted, str)
    assert await duckdb.query("SELECT pos FROM read_parquet(?)", params=[deleted]) == [
        (0,)
    ]


class TestDucklakePartitionCommit:
    """Incremental DuckLake publication behavior."""

    @pytest.mark.asyncio
    async def test_deletes_removed_partition_without_new_paths(
        self, duckdb: DuckDB, tmp_path: Path
    ) -> None:
        """Remove rows for a deleted partition without an insert task."""
        await attach_ducklake(duckdb, tmp_path)
        table = FullTable(name="p.d.people", resolved_schema="app")
        physical = partition("10")
        added = PartitionedTablePlan(
            table_signature="sig",
            full_rebuild=False,
            current_partitions={"10": physical},
            changes={
                "10": PartitionChange(
                    kind="add",
                    partition_id="10",
                    current=physical,
                    path=PARQUET,
                )
            },
        )

        await commit_table(duckdb, table, [PARQUET], added)
        assert await ducklake_row_count(duckdb, "people") == 10

        removed = PartitionedTablePlan(
            table_signature="sig",
            full_rebuild=False,
            current_partitions={},
            changes={
                "10": PartitionChange(
                    kind="remove",
                    partition_id="10",
                    previous=physical,
                )
            },
        )
        await commit_table(duckdb, table, [], removed)

        assert await ducklake_row_count(duckdb, "people") == 0


class TestSortedCommitInsertsOneBatchAtATime:
    """A sorted or partitioned table inserts each batch file by itself, so an insert holds one batch and not the whole table."""

    @pytest.mark.asyncio
    async def test_a_sorted_table_gets_one_file_for_each_batch_with_sorted_row_groups(
        self, duckdb: DuckDB, tmp_path: Path
    ) -> None:
        await attach_ducklake(duckdb, tmp_path)
        paths = write_unsorted_batches(tmp_path, 3)
        table = FullTable(
            name="p.d.people",
            resolved_schema="app",
            ducklake=DuckLakeTableConfig(sort=["cpf"]),
        )

        await commit_table(duckdb, table, paths, None)

        assert await ducklake_row_count(duckdb, "people") == 90000
        assert await data_files(duckdb) == 3
        overlaps = await duckdb.query(
            f"""
            WITH groups AS (
                SELECT file_name, row_group_id,
                       stats_min_value::BIGINT AS lo, stats_max_value::BIGINT AS hi
                FROM parquet_metadata('{tmp_path}/data/**/*.parquet')
                WHERE path_in_schema = 'cpf'
            )
            SELECT count(*) FROM groups AS a JOIN groups AS b
              ON a.file_name = b.file_name AND a.row_group_id < b.row_group_id
             AND a.lo <= b.hi AND b.lo <= a.hi
            """
        )
        assert overlaps == [(0,)]

    @pytest.mark.asyncio
    async def test_a_partitioned_table_gets_one_insert_for_each_batch(
        self, duckdb: DuckDB, tmp_path: Path
    ) -> None:
        """A partitioned insert keeps every row of the insert in memory until it writes the partition files, so it holds one batch and not the whole table."""
        await attach_ducklake(duckdb, tmp_path)
        paths = write_unsorted_batches(tmp_path, 3)
        table = FullTable(
            name="p.d.people",
            resolved_schema="app",
            ducklake=DuckLakeTableConfig(
                partitioning=[
                    DuckLakePartition(
                        column="cpf",
                        transform=DuckLakePartitionTransform.BUCKET,
                        buckets=2,
                    )
                ]
            ),
        )

        await commit_table(duckdb, table, paths, None)

        assert await ducklake_row_count(duckdb, "people") == 90000
        assert await data_files(duckdb) == 6

    @pytest.mark.asyncio
    async def test_a_table_without_sort_columns_keeps_one_insert(
        self, duckdb: DuckDB, tmp_path: Path
    ) -> None:
        await attach_ducklake(duckdb, tmp_path)
        paths = write_unsorted_batches(tmp_path, 3)
        table = FullTable(name="p.d.people", resolved_schema="app")

        await commit_table(duckdb, table, paths, None)

        assert await ducklake_row_count(duckdb, "people") == 90000
        assert await data_files(duckdb) == 1

    @pytest.mark.asyncio
    async def test_a_failed_second_insert_rolls_the_whole_commit_back(
        self, duckdb: DuckDB, tmp_path: Path
    ) -> None:
        await attach_ducklake(duckdb, tmp_path)
        first, second = write_unsorted_batches(tmp_path, 2)
        table = FullTable(
            name="p.d.people",
            resolved_schema="app",
            ducklake=DuckLakeTableConfig(sort=["cpf"]),
        )

        with pytest.raises(duckdb_module.IOException):
            await commit_table(
                duckdb, table, [first, second, str(tmp_path / "missing.parquet")], None
            )

        assert await ducklake_row_count(duckdb, "people") == 0
        assert await data_files(duckdb) == 0


class TestRangeSourceKeepsTheTableUnpartitioned:
    """A table from an integer range source gets no partition key, so the commit makes few files."""

    @pytest.mark.asyncio
    async def test_commit_of_a_range_source_sets_no_partition_key(
        self, duckdb: DuckDB, tmp_path: Path
    ) -> None:
        """The column cpf has a different value in each row, and a key on it would make one partition for each row."""
        await attach_ducklake(duckdb, tmp_path)
        table = FullTable(name="p.d.people", resolved_schema="app")
        physical = partition("10")
        plan = PartitionedTablePlan(
            table_signature="sig",
            full_rebuild=True,
            current_partitions={"10": physical},
            changes={
                "10": PartitionChange(
                    kind="add", partition_id="10", current=physical, path=PARQUET
                )
            },
        )

        await commit_table(duckdb, table, [PARQUET], plan)

        keys = await duckdb.query(
            """
            SELECT count(*)
            FROM __ducklake_metadata_dl.ducklake_partition_column AS key
            JOIN __ducklake_metadata_dl.ducklake_partition_info AS info
              ON key.partition_id = info.partition_id
            WHERE info.end_snapshot IS NULL
            """
        )
        files = await duckdb.query(
            "SELECT count(*) FROM ducklake_list_files('dl', 'people')"
        )
        assert (keys, files) == ([(0,)], [(1,)])


class TestDucklakeEvolveSchema:
    """DuckLake schema evolution behavior against a real catalog."""

    async def test_interval_text_change_names_the_column_before_any_alteration(
        self, duckdb: DuckDB, tmp_path: Path
    ) -> None:
        """Reject the hard cut without changing rows, columns or snapshots."""
        await attach_ducklake(duckdb, tmp_path)
        await duckdb.execute("CREATE TABLE dl.people (id INTEGER, period INTERVAL)")
        await duckdb.execute("INSERT INTO dl.people VALUES (1, INTERVAL '1 day')")
        snapshots = await snapshot_count(duckdb)
        path = tmp_path / "interval-text.parquet"
        await duckdb.execute(
            f"COPY (SELECT '-1 day' AS period) TO '{path}' (FORMAT PARQUET)"
        )
        with pytest.raises(
            ValueError, match=r"Column 'period' of table 'people'.*Recreate the table"
        ):
            await ensure_table(
                duckdb,
                FullTable(name="p.d.people", resolved_schema="app"),
                str(path),
                None,
            )
        assert await duckdb.query("SELECT id, period::VARCHAR FROM dl.people") == [
            (1, "1 day")
        ]
        assert await ducklake_columns(duckdb, "people") == {"id", "period"}
        assert await snapshot_count(duckdb) == snapshots

    @pytest.mark.asyncio
    async def test_adds_drops_and_promotes_columns(
        self, duckdb: DuckDB, tmp_path: Path
    ) -> None:
        """Add new columns, drop removed columns, and promote types."""
        await attach_ducklake(duckdb, tmp_path)
        await create_ducklake_table(duckdb, "people", PARQUET)

        evolved = tmp_path / "evolved.parquet"
        await duckdb.execute(
            render_template("duckdb/write_evolved_parquet", {}, root=TEST_SQL_DIR),
            params=[str(evolved)],
        )

        await evolve_table_schema(duckdb, "people", str(evolved))
        rows = await Executor[DuckDBParams, list[DatabaseRow]](conn=duckdb).query(
            "duckdb/describe_table",
            mapping={"table": Identifier("people")},
            expect=DescribeRow,
        )
        columns = {row[0]: row[1] for row in rows}
        assert set(columns) == {"cpf", "active", "score"}
        assert columns["cpf"].upper() == "DOUBLE"


class TestDucklakeMaintenance:
    """DuckLake maintenance against a real catalog and real data files."""

    COMMITS: Final = 4

    @pytest.mark.asyncio
    async def test_expires_snapshots_merges_files_and_keeps_every_row(
        self, duckdb: DuckDB, tmp_path: Path
    ) -> None:
        """After four commits and a maintenance run with no retention, the old snapshots and files are gone and every row is kept."""
        await attach_ducklake(duckdb, tmp_path)
        await create_ducklake_table(duckdb, "people")
        executor: Executor[DuckDBParams, list[DatabaseRow]] = Executor(conn=duckdb)
        for _ in range(self.COMMITS):
            await executor.execute(
                "duckdb/insert_parquet",
                mapping={"table": Identifier("people")},
                params=[[PARQUET]],
            )
        rows = await ducklake_row_count(duckdb, "people")
        snapshots_before = await snapshot_count(duckdb)
        assert len(list((tmp_path / "data").rglob("*.parquet"))) == self.COMMITS

        await executor.execute(
            "duckdb/maintenance",
            mapping={
                "interval": "0 seconds",
                "max_compacted_files": Literal(10),
                "rewrite_delete_threshold": Literal(0.5),
            },
        )

        expired = await executor.query(
            "duckdb/expired_snapshots",
            mapping={
                "retention_interval": Literal("0 seconds"),
                "max_snapshots": Literal(1),
            },
            expect=tuple[int],
        )
        assert len(expired) > 0
        await executor.execute(
            "duckdb/expire_snapshots", params=[[row[0] for row in expired]]
        )
        await executor.execute(
            "duckdb/cleanup_files", mapping={"grace_interval": Literal("0 seconds")}
        )

        assert await snapshot_count(duckdb) < snapshots_before
        assert await ducklake_row_count(duckdb, "people") == rows
        assert len(list((tmp_path / "data").rglob("*.parquet"))) == 1


class TestDropTablesExcept:
    """Drop the tables that the config no longer lists."""

    @pytest.mark.asyncio
    async def test_drops_the_unlisted_tables_and_returns_their_names(
        self, duckdb: DuckDB, tmp_path: Path
    ) -> None:
        """A listed table stays, and each other table goes."""
        await attach_ducklake(duckdb, tmp_path)
        for name in ("people", "orders", "items"):
            await create_ducklake_table(duckdb, name)

        dropped = await drop_tables_except(duckdb, {"people"})

        assert dropped == ["items", "orders"]
        assert len(await ducklake_columns(duckdb, "people")) > 0

    @pytest.mark.asyncio
    async def test_does_nothing_when_every_table_is_listed(
        self, duckdb: DuckDB, tmp_path: Path
    ) -> None:
        """A second run finds nothing to drop."""
        await attach_ducklake(duckdb, tmp_path)
        await create_ducklake_table(duckdb, "people")

        assert await drop_tables_except(duckdb, {"people"}) == []

    @pytest.mark.asyncio
    async def test_drops_nothing_when_it_would_drop_more_than_the_limit(
        self, duckdb: DuckDB, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """An empty configuration lists every table as removed, so the step stops before the first drop."""
        monkeypatch.setattr(settings, "MAX_REMOVALS", 1)
        await attach_ducklake(duckdb, tmp_path)
        for name in ("people", "orders"):
            await create_ducklake_table(duckdb, name)

        with pytest.raises(
            RemovalLimitError,
            match=exactly(
                "2 tables would be removed, above MAX_REMOVALS=1: orders, people"
            ),
        ):
            await drop_tables_except(duckdb, set())

        assert len(await ducklake_columns(duckdb, "people")) > 0
        assert len(await ducklake_columns(duckdb, "orders")) > 0
