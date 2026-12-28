import asyncio
from unittest.mock import AsyncMock

import pytest
from psycopg.sql import Identifier

from sync import ducklake as ducklake_module
from sync.duckdb import DuckDB
from sync.ducklake import (
    DuckLakePaths,
    affected_predicates,
    apply_partitioning,
    custom_partitioning_expression,
    empty_incremental_tables,
    failed_partition_ids,
    plan_publication,
    planned_paths,
    restore_partition,
    same_column_type,
    source_partition_column,
    table_prefix,
    table_sort,
    validate_sort_columns,
)
from sync.executor import Executor
from sync.models import (
    DuckLakePartition,
    DuckLakePartitionTransform,
    DuckLakeTableConfig,
    FullTable,
    PartitionChange,
    PartitionedTablePlan,
    SyncPlan,
)
from sync.settings import settings
from sync.sources.partitions import (
    RangeSelection,
    RemainderSelection,
    TimeRangeSelection,
)
from sync.types import DatabaseRow, DuckDBParams
from tests.helpers.core import exactly
from tests.helpers.state import (
    add_change,
    partition,
    plan_of_kinds,
    remove_change,
    table_plan,
)


class TestPlannedPaths:
    def test_returns_plan_paths_for_full_table(self) -> None:
        plan = SyncPlan(
            schema_name="app",
            signatures={"p.d.t": "sig"},
            paths={"p.d.t": ["s3://b/t.parquet"]},
        )
        assert planned_paths(plan, "p.d.t", None) == ["s3://b/t.parquet"]

    def test_lists_each_batch_file_once_in_order(self) -> None:
        changes = {
            pid: PartitionChange(
                kind="add", partition_id=pid, current=partition(pid), path=path
            )
            for pid, path in (("0", "a"), ("10", "a"), ("20", "b"), ("30", "b"))
        }
        plan = table_plan(
            current={pid: partition(pid) for pid in changes}, changes=changes
        )

        assert planned_paths(SyncPlan(schema_name="app"), "t", plan) == ["a", "b"]

    def test_leaves_out_a_removed_partition(self) -> None:
        changes = {
            "0": PartitionChange(
                kind="add", partition_id="0", current=partition("0"), path="a"
            ),
            "10": PartitionChange(
                kind="remove", partition_id="10", previous=partition("10")
            ),
        }

        plan = table_plan(current={"0": partition("0")}, changes=changes)

        assert planned_paths(SyncPlan(schema_name="app"), "t", plan) == ["a"]


class TestEmptyIncrementalTables:
    def test_returns_incremental_tables_with_no_changes(self) -> None:
        """Return incremental tables that have no changes and no full rebuild."""
        plan = SyncPlan(
            schema_name="app",
            partitioned_tables={
                "p.d.empty": table_plan(full_rebuild=False, changes={}),
                "p.d.active": table_plan(
                    full_rebuild=False,
                    current={"1": partition("1")},
                    changes={"1": add_change("1")},
                ),
                "p.d.rebuild": table_plan(full_rebuild=True, changes={}),
            },
        )
        assert empty_incremental_tables(plan) == {"p.d.empty"}


class TestFailedPartitionIds:
    def test_returns_only_add_update_partitions_with_failed_paths(self) -> None:
        """Return only add/update partitions whose path is in failed_paths."""
        plan = table_plan(
            current={"1": partition("1"), "2": partition("2")},
            changes={
                "1": add_change("1", path="s3://b/1.parquet"),
                "2": add_change("2", path="s3://b/2.parquet"),
            },
        )
        result = failed_partition_ids(plan, {"s3://b/1.parquet"})
        assert result == {"1"}

    def test_excludes_remove_changes(self) -> None:
        """Exclude remove changes from failed partition detection."""
        previous = partition("1")
        plan = table_plan(
            changes={
                "1": remove_change("1", previous),
            },
        )
        assert failed_partition_ids(plan, {"s3://b/1.parquet"}) == set()


class TestRestorePartition:
    def test_restores_previous_partition(self) -> None:
        """Roll back to the previous partition state."""
        previous = partition("1", signature="old")
        current = partition("1", signature="new")
        plan = table_plan(
            current={"1": current},
            changes={"1": add_change("1", path="s3://b/1.parquet", previous=previous)},
        )
        restore_partition(plan, "1")
        assert "1" not in plan.changes
        assert plan.current_partitions["1"] == previous

    def test_removes_new_partition_with_no_previous(self) -> None:
        """Remove a newly added partition that has no previous state."""
        current = partition("1")
        plan = table_plan(
            current={"1": current},
            changes={"1": add_change("1", path="s3://b/1.parquet")},
        )
        restore_partition(plan, "1")
        assert "1" not in plan.changes
        assert "1" not in plan.current_partitions


class TestPlanPublication:
    def test_blocks_full_rebuild_table_when_path_fails(self) -> None:
        """Block a full-rebuild table when any of its paths fail."""
        plan = SyncPlan(
            schema_name="app",
            signatures={"p.d.t": "sig"},
            paths={"p.d.t": ["s3://b/1.parquet", "s3://b/2.parquet"]},
        )
        _reduced, blocked, failed = plan_publication(plan, {"s3://b/1.parquet"})
        assert blocked == {"p.d.t"}
        assert failed == {}

    def test_restores_incremental_partitions_on_failure(self) -> None:
        """Restore failed incremental partitions instead of blocking."""
        previous = partition("1", signature="old")
        current = partition("1", signature="new")
        plan = SyncPlan(
            schema_name="app",
            partitioned_tables={
                "p.d.t": table_plan(
                    full_rebuild=False,
                    current={"1": current},
                    changes={
                        "1": add_change(
                            "1", path="s3://b/1.parquet", previous=previous
                        ),
                    },
                )
            },
        )
        reduced, blocked, failed = plan_publication(plan, {"s3://b/1.parquet"})
        assert blocked == set()
        assert failed == {"p.d.t": {"1"}}
        assert reduced.partitioned_tables["p.d.t"].current_partitions["1"] == previous
        assert "1" not in reduced.partitioned_tables["p.d.t"].changes

    def test_blocks_full_rebuild_partitioned_table_on_failure(self) -> None:
        """Block a full-rebuild partitioned table when a partition fails."""
        current = partition("1")
        plan = SyncPlan(
            schema_name="app",
            partitioned_tables={
                "p.d.t": table_plan(
                    full_rebuild=True,
                    current={"1": current},
                    changes={"1": add_change("1", path="s3://b/1.parquet")},
                )
            },
        )
        _reduced, blocked, failed = plan_publication(plan, {"s3://b/1.parquet"})
        assert blocked == {"p.d.t"}
        assert failed == {"p.d.t": {"1"}}

    def test_passes_through_unchanged_when_no_failures(self) -> None:
        plan = SyncPlan(
            schema_name="app",
            signatures={"p.d.full": "sig"},
            paths={"p.d.full": ["s3://b/full.parquet"]},
            partitioned_tables={
                "p.d.part": table_plan(
                    current={"1": partition("1")},
                    changes={"1": add_change("1", path="s3://b/1.parquet")},
                )
            },
        )
        reduced, blocked, failed = plan_publication(plan, set())
        assert blocked == set()
        assert failed == {}
        assert reduced.signatures == plan.signatures
        assert "1" in reduced.partitioned_tables["p.d.part"].changes

    def test_restores_every_partition_of_a_failed_batch_and_no_other(self) -> None:
        """A failed batch file fails all of its partitions together, and no partition of another batch."""
        old = {pid: partition(pid, signature="old") for pid in ("0", "10", "20")}
        plan = SyncPlan(
            schema_name="app",
            partitioned_tables={
                "p.d.t": table_plan(
                    full_rebuild=False,
                    current={pid: partition(pid, signature="new") for pid in old},
                    changes={
                        "0": add_change(
                            "0", path="s3://b/batch0.parquet", previous=old["0"]
                        ),
                        "10": add_change(
                            "10", path="s3://b/batch0.parquet", previous=old["10"]
                        ),
                        "20": add_change(
                            "20", path="s3://b/batch1.parquet", previous=old["20"]
                        ),
                    },
                )
            },
        )
        reduced, blocked, failed = plan_publication(plan, {"s3://b/batch0.parquet"})
        table = reduced.partitioned_tables["p.d.t"]
        assert blocked == set()
        assert failed == {"p.d.t": {"0", "10"}}
        assert set(table.changes) == {"20"}
        assert table.current_partitions["0"] == old["0"]
        assert table.current_partitions["10"] == old["10"]
        assert table.current_partitions["20"].signature == "new"


@pytest.mark.parametrize("schema", ["app", "bigquery_a"])
def test_each_schema_gets_its_own_metadata_schema_in_the_catalog_database(
    schema: str,
) -> None:
    """Point every schema at the catalog database, with the schema name as the metadata schema."""
    paths = DuckLakePaths.for_schema(schema)

    assert paths == DuckLakePaths(
        catalog=f"ducklake:postgres:{settings.DUCKLAKE_CATALOG_URL.get_secret_value()}",
        data=f"s3://{settings.S3_BUCKET}/{settings.duckdb_backend.ducklake.catalog_path}/{schema}",
        metadata_schema=schema,
    )


@pytest.mark.parametrize(
    ("existing", "source", "expected"),
    [
        pytest.param("DOUBLE", "DOUBLE", True, id="same-type"),
        pytest.param("double", "DOUBLE", True, id="case-differs"),
        pytest.param("BIGINT", "DOUBLE", False, id="another-type"),
        pytest.param("DECIMAL(18,3)", "DECIMAL(18,3)", True, id="same-decimal"),
        pytest.param("DECIMAL(18,3)", "DECIMAL(10,2)", False, id="another-decimal"),
        pytest.param(
            "GEOMETRY", "GEOMETRY('OGC:CRS84')", True, id="catalog-keeps-no-crs"
        ),
        pytest.param(
            "GEOMETRY('OGC:CRS84')", "GEOMETRY('OGC:CRS84')", True, id="same-crs"
        ),
        pytest.param("GEOMETRY", "VARCHAR", False, id="geometry-is-not-text"),
        pytest.param(
            "STRUCT(g GEOMETRY)",
            "STRUCT(g GEOMETRY('OGC:CRS84'))",
            True,
            id="geometry-inside-a-struct",
        ),
    ],
)
def test_same_column_type_ignores_the_crs_that_the_catalog_drops(
    existing: str, source: str, expected: bool
) -> None:
    """DuckLake keeps no CRS for a GEOMETRY column, so a table that was just published would look changed."""
    assert same_column_type(existing, source) is expected


def test_the_files_of_a_table_live_under_its_own_folder_of_the_schema_data_path() -> (
    None
):
    """Address the folder that holds the data files of one table, without the bucket."""
    assert (
        table_prefix("app", "people")
        == f"{settings.duckdb_backend.ducklake.catalog_path}/app/main/people"
    )


class TestCustomPartitioningExpression:
    """custom_partitioning_expression writes the partition transforms of the configuration as DuckLake SQL."""

    @pytest.mark.parametrize(
        ("partitions", "expected"),
        [
            pytest.param(
                [DuckLakePartition(column="cpf")], '"cpf"', id="identity-is-the-default"
            ),
            pytest.param(
                [
                    DuckLakePartition(
                        column="cpf",
                        transform=DuckLakePartitionTransform.BUCKET,
                        buckets=8,
                    )
                ],
                'bucket(8, "cpf")',
                id="bucket-with-its-count",
            ),
            pytest.param(
                [
                    DuckLakePartition(
                        column="at", transform=DuckLakePartitionTransform.YEAR
                    ),
                    DuckLakePartition(
                        column="at", transform=DuckLakePartitionTransform.MONTH
                    ),
                    DuckLakePartition(
                        column="at", transform=DuckLakePartitionTransform.DAY
                    ),
                    DuckLakePartition(
                        column="at", transform=DuckLakePartitionTransform.HOUR
                    ),
                ],
                'year("at"), month("at"), day("at"), hour("at")',
                id="time-transforms-in-order",
            ),
            pytest.param(
                [DuckLakePartition(column='we"ird')],
                '"we""ird"',
                id="quote-in-a-column-name",
            ),
        ],
    )
    def test_writes_each_transform_over_its_quoted_column(
        self, partitions: list[DuckLakePartition], expected: str
    ) -> None:
        """Quote the column and join the transforms with a comma."""
        assert custom_partitioning_expression(partitions) == expected


class TestSourcePartitionColumn:
    """source_partition_column names a DuckLake partition column only for a time source."""

    def test_names_the_column_of_a_time_partition(self) -> None:
        """Return the quoted column, so a day of the source is a partition of the table."""
        selection = TimeRangeSelection(
            column="dt", lower="2026-01-01", upper="2026-01-02"
        )
        plan = table_plan(current={"20260101": partition("20260101", selection)})

        assert source_partition_column(plan) == '"dt"'

    @pytest.mark.parametrize(
        "selection",
        [
            pytest.param(
                RangeSelection(partition_id="10", column="dt", lower=10, upper=20),
                id="range",
            ),
            pytest.param(
                RemainderSelection(column="dt", start=0, end=100), id="remainder"
            ),
        ],
    )
    def test_names_no_column_for_an_integer_range_source(
        self, selection: RangeSelection | RemainderSelection
    ) -> None:
        """The value of an integer range column can be unique in each row, and a partition for each value breaks the commit."""
        plan = table_plan(current={"10": partition("10", selection)})

        assert source_partition_column(plan) is None

    def test_names_no_column_when_the_source_has_no_partition(self) -> None:
        """Leave the table unpartitioned."""
        assert source_partition_column(table_plan()) is None


class TestApplyPartitioning:
    """The partitioning of a table follows the configuration and the source, and a stale one is reset."""

    @staticmethod
    def run(
        monkeypatch: pytest.MonkeyPatch,
        *,
        configured: list[DuckLakePartition] | None,
        plan: PartitionedTablePlan | None,
        existing: bool,
        stored: bool,
    ) -> list[str]:
        """Apply the partitioning and return the partitioning of each statement that ran."""
        statements: list[str] = []

        async def has_partitioning(conn: object, table: object) -> bool:
            return stored

        async def execute(
            self: Executor[DuckDBParams, list[DatabaseRow]],
            path: str,
            mapping: dict[str, object] | None = None,
            **_: object,
        ) -> None:
            statements.append(
                str({} if mapping is None else mapping.get("partitioning"))
            )

        monkeypatch.setattr(ducklake_module, "has_partitioning", has_partitioning)
        monkeypatch.setattr(Executor, "execute", execute)
        table = FullTable(
            name="p.d.t",
            resolved_schema="app",
            ducklake=DuckLakeTableConfig(partitioning=configured),
        )

        asyncio.run(
            apply_partitioning(
                AsyncMock(spec=DuckDB), Identifier("t"), table, plan, existing
            )
        )

        return statements

    @pytest.mark.parametrize(
        ("kind", "existing", "stored", "expected"),
        [
            pytest.param(
                "range", False, False, [], id="new-range-table-stays-unpartitioned"
            ),
            pytest.param(
                "range", True, False, [], id="range-table-without-a-key-is-left-alone"
            ),
            pytest.param(
                "range", True, True, [""], id="range-table-with-a-stale-key-is-reset"
            ),
            pytest.param(
                "time",
                False,
                False,
                ['"dt"'],
                id="time-table-is-partitioned-by-the-source-column",
            ),
            pytest.param(
                "full", True, False, [], id="full-table-without-a-key-is-left-alone"
            ),
            pytest.param(
                "full", True, True, [""], id="full-table-with-a-stale-key-is-reset"
            ),
        ],
    )
    def test_follows_the_source_and_resets_a_stale_key(
        self,
        monkeypatch: pytest.MonkeyPatch,
        kind: str,
        existing: bool,
        stored: bool,
        expected: list[str],
    ) -> None:
        selections: dict[str, RangeSelection | TimeRangeSelection | None] = {
            "range": RangeSelection(partition_id="10", column="dt", lower=10, upper=20),
            "time": TimeRangeSelection(
                column="dt", lower="2026-01-01", upper="2026-01-02"
            ),
            "full": None,
        }
        selection = selections[kind]
        plan = (
            None
            if selection is None
            else table_plan(current={"10": partition("10", selection)})
        )

        assert (
            self.run(
                monkeypatch,
                configured=None,
                plan=plan,
                existing=existing,
                stored=stored,
            )
            == expected
        )

    def test_a_configured_partitioning_wins_over_the_source(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        plan = table_plan(
            current={
                "10": partition(
                    "10",
                    RangeSelection(partition_id="10", column="dt", lower=10, upper=20),
                )
            }
        )
        configured = [
            DuckLakePartition(
                column="id", transform=DuckLakePartitionTransform.BUCKET, buckets=8
            )
        ]

        assert self.run(
            monkeypatch, configured=configured, plan=plan, existing=True, stored=True
        ) == ['bucket(8, "id")']


class TestConfiguredSort:
    """The sort columns of a table come from its configuration, and they must exist in the source."""

    def test_has_no_sort_when_the_configuration_names_none(self) -> None:
        """Give an empty list, not None."""
        assert table_sort(FullTable(name="p.d.t", resolved_schema="app")) == []

    def test_lists_the_configured_columns_in_order(self) -> None:
        """Keep the order, because it is the sort order."""
        table = FullTable(
            name="p.d.t",
            resolved_schema="app",
            ducklake=DuckLakeTableConfig(sort=["b", "a"]),
        )

        assert table_sort(table) == ["b", "a"]

    def test_refuses_a_sort_column_that_the_source_lacks_and_names_it(self) -> None:
        """List every unknown column, sorted."""
        table = FullTable(
            name="p.d.t",
            resolved_schema="app",
            ducklake=DuckLakeTableConfig(sort=["z", "a", "y"]),
        )

        with pytest.raises(
            ValueError, match=exactly("Unknown DuckLake sort columns: y, z")
        ):
            validate_sort_columns(table, {"a", "b"})

    def test_accepts_sort_columns_that_the_source_has(self) -> None:
        """Raise nothing when every column exists."""
        table = FullTable(
            name="p.d.t",
            resolved_schema="app",
            ducklake=DuckLakeTableConfig(sort=["a"]),
        )

        validate_sort_columns(table, {"a", "b"})


class TestAffectedPredicates:
    """The delete of an incremental commit has one predicate for each run of contiguous partitions."""

    def test_joins_contiguous_changed_partitions_into_one_predicate(self) -> None:
        plan = plan_of_kinds(
            stored={"20": "remove"},
            current={"0": "add", "10": "update", "30": "add"},
        )

        assert affected_predicates(plan) == [
            '("cpf" >= 0 AND "cpf" < 40)',
        ]

    def test_an_unchanged_partition_splits_the_predicate(self) -> None:
        plan = plan_of_kinds(
            stored={}, current={"0": "add", "10": "same", "20": "update"}
        )

        assert affected_predicates(plan) == [
            '("cpf" >= 0 AND "cpf" < 10)',
            '("cpf" >= 20 AND "cpf" < 30)',
        ]

    def test_has_no_predicate_when_nothing_changed(self) -> None:
        assert (
            affected_predicates(plan_of_kinds(stored={}, current={"0": "same"})) == []
        )
