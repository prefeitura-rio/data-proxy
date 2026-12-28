from unittest.mock import AsyncMock, MagicMock

import hypothesis
import pytest
from hypothesis import given
from hypothesis import strategies as st

import sync.sources.registry as source_registry
from sync import planning
from sync.duckdb import DuckDB
from sync.models import (
    AttributeMapping,
    DuckLakeTableConfig,
    FullTable,
    PartitionChange,
    PartitionedTable,
    ProjectConfig,
    RlsRule,
    SchemaConfig,
    Strategy,
    SyncConfig,
    TableConfig,
    TableState,
)
from sync.planning import (
    build_partition_tasks,
    configured_source,
    expand_config,
    find_partition_changes,
    group_schema_plans,
    table_signature,
)
from sync.postgres import Postgres
from sync.sources.partitions import (
    RangeSelection,
    RemainderSelection,
    partition_sort_key,
)
from sync.sources.source import Source
from tests.fixtures.types import FullOnlySource
from tests.helpers.core import exactly
from tests.helpers.state import partition, partitioned_table


class TestPartitionChanges:
    @pytest.mark.parametrize(
        ("stored", "expected"),
        [
            pytest.param(None, {"1": "add"}, id="first-sync-adds"),
            pytest.param(
                TableState(
                    strategy=Strategy.PARTITIONED,
                    signature="s",
                    partitions={"1": partition("1", signature="new")},
                ),
                {},
                id="unchanged-partition-skipped",
            ),
            pytest.param(
                TableState(
                    strategy=Strategy.PARTITIONED,
                    signature="old",
                    partitions={"1": partition("1", signature="new")},
                ),
                {"1": "update"},
                id="table-signature-change-rebuilds",
            ),
            pytest.param(
                TableState(
                    strategy=Strategy.PARTITIONED,
                    signature="s",
                    partitions={"1": partition("1", signature="old")},
                ),
                {"1": "update"},
                id="partition-signature-change-updates",
            ),
            pytest.param(
                TableState(
                    strategy=Strategy.PARTITIONED,
                    signature="s",
                    partitions={"2": partition("2")},
                ),
                {"1": "add", "2": "remove"},
                id="new-partition-added-and-missing-removed",
            ),
        ],
    )
    def test_detects_partition_changes(
        self, stored: TableState | None, expected: dict[str, str]
    ) -> None:
        """Detect added, updated, removed, and unchanged partitions."""
        current = {"1": partition("1", signature="new")}

        result = find_partition_changes(current, stored, "s")

        assert {pid: change.kind for pid, change in result.items()} == expected

    def test_ignores_logical_bytes_when_signature_unchanged(self) -> None:
        """Ignore logical-byte changes when the signature is unchanged."""
        stored = TableState(
            strategy=Strategy.FULL,
            signature="s",
            partitions={"1": partition("1", signature="sig")},
        )
        result = find_partition_changes(
            {"1": partition("1", signature="sig", logical_bytes=999)}, stored, "s"
        )
        assert result == {}


class TestRemovalOnlyPartitionPlanning:
    """Partition planning behavior when source partitions disappear."""

    @pytest.mark.asyncio
    async def test_plans_removed_partitions_without_extracting_empty_batch(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Return a deletion plan and no extraction tasks when all rows disappear."""
        table = PartitionedTable(
            name="p.d.t", resolved_schema="app", resolved_connection="test"
        )
        previous = partition("1", signature="old")
        stored = TableState(
            strategy=Strategy.FULL,
            signature="signature",
            partitions={"1": previous},
        )
        source = MagicMock()
        source.partitions = AsyncMock(return_value=("signature", {}))
        read_manifest = AsyncMock(return_value=stored)
        discover_columns = AsyncMock(return_value=[])
        monkeypatch.setattr(planning, "read_table_state", read_manifest)
        monkeypatch.setattr(planning, "discover_json_columns", discover_columns)

        plan, tasks = await planning.plan_partitioned_table(
            source,
            AsyncMock(spec=Postgres),
            AsyncMock(spec=DuckDB),
            table,
            "run",
            "bucket",
        )

        assert plan is not None
        assert plan.changes == {
            "1": PartitionChange(
                kind="remove",
                partition_id="1",
                previous=previous,
            )
        }
        assert tasks == []
        discover_columns.assert_not_awaited()


class TestChangedPartitionPlanning:
    """Partition planning behavior when source partitions are added or updated."""

    @pytest.mark.asyncio
    @pytest.mark.parametrize(
        ("stored", "full_rebuild"),
        [
            pytest.param(None, True, id="first-sync"),
            pytest.param(
                TableState(
                    strategy=Strategy.PARTITIONED,
                    signature="signature",
                    partitions={"1": partition("1", signature="old")},
                ),
                False,
                id="partition-updated",
            ),
            pytest.param(
                TableState(
                    strategy=Strategy.PARTITIONED,
                    signature="old-signature",
                    partitions={"1": partition("1", signature="new")},
                ),
                True,
                id="table-signature-changed",
            ),
        ],
    )
    async def test_plans_an_extraction_task_for_changed_partitions(
        self,
        monkeypatch: pytest.MonkeyPatch,
        stored: TableState | None,
        full_rebuild: bool,
    ) -> None:
        """Extract changed partitions with the discovered JSON columns."""
        table = PartitionedTable(
            name="p.d.t", resolved_schema="app", resolved_connection="test"
        )
        current = {"1": partition("1", signature="new")}
        source = MagicMock()
        source.partitions = AsyncMock(return_value=("signature", current))
        monkeypatch.setattr(
            planning, "read_table_state", AsyncMock(return_value=stored)
        )
        monkeypatch.setattr(
            planning, "discover_json_columns", AsyncMock(return_value=["payload"])
        )

        plan, tasks = await planning.plan_partitioned_table(
            source,
            AsyncMock(spec=Postgres),
            AsyncMock(spec=DuckDB),
            table,
            "run",
            "bucket",
        )

        assert plan is not None
        assert plan.full_rebuild is full_rebuild
        assert plan.current_partitions == current
        assert [task.selections for task in tasks] == [[current["1"].selection]]
        assert tasks[0].json_columns == ["payload"]
        assert plan.changes["1"].path == tasks[0].output_paths[0]


class TestDetectChanges:
    """Full-table change detection against stored signatures."""

    @pytest.mark.asyncio
    async def test_returns_only_full_tables_with_a_new_signature(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Skip unchanged and partitioned tables."""
        unchanged = FullTable(
            name="p.d.unchanged", resolved_schema="app", resolved_connection="test"
        )
        changed = FullTable(
            name="p.d.changed", resolved_schema="app", resolved_connection="test"
        )
        config = SyncConfig(
            projects={
                "default": ProjectConfig(
                    schemas={
                        "app": SchemaConfig(
                            connection="test",
                            tables=[
                                unchanged,
                                changed,
                                PartitionedTable(name="p.d.part"),
                            ],
                        )
                    }
                )
            }
        )
        source = MagicMock()
        source.modified = AsyncMock(return_value="modified")
        source.close = AsyncMock()
        configure_source = MagicMock(return_value=source)
        monkeypatch.setattr(source_registry.sources, "configure", configure_source)
        monkeypatch.setattr(
            planning,
            "read_table_signature",
            AsyncMock(
                side_effect=[
                    table_signature(unchanged, None, "modified"),
                    "old-signature",
                ]
            ),
        )

        result = await planning.detect_changes(AsyncMock(spec=Postgres), config)

        assert result == {changed.name: table_signature(changed, None, "modified")}
        assert [call.args[0] for call in source.modified.await_args_list] == [
            unchanged.name,
            changed.name,
        ]


class TestConfiguredSources:
    """Configured source lifetime and scope behavior."""

    @pytest.mark.asyncio
    async def test_closes_sources_after_full_table_expansion(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Close a configured source after its schema discovery completes."""
        source = MagicMock()
        source.close = AsyncMock()
        monkeypatch.setattr(
            source_registry.sources, "configure", MagicMock(return_value=source)
        )
        monkeypatch.setattr(
            planning, "discover_json_columns", AsyncMock(return_value=[])
        )

        await expand_config(
            AsyncMock(spec=DuckDB),
            [
                FullTable(
                    name="p.d.one", resolved_schema="app", resolved_connection="test"
                )
            ],
            "bucket",
            "run",
        )

        source.close.assert_awaited_once()

    def test_scopes_cached_sources_to_the_connection(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Do not reuse one adapter across different connections."""
        first = MagicMock()
        second = MagicMock()
        configure = MagicMock(side_effect=[first, second])
        monkeypatch.setattr(source_registry.sources, "configure", configure)
        active: dict[str, Source] = {}
        one = FullTable(
            name="p.d.one",
            resolved_schema="one",
            resolved_connection="first",
        )
        two = FullTable(
            name="p.d.two",
            resolved_schema="two",
            resolved_connection="second",
        )

        assert configured_source(one, active) is first
        assert configured_source(two, active) is second
        assert (
            configured_source(
                one.model_copy(update={"resolved_schema": "third"}), active
            )
            is first
        )
        assert configure.call_count == 2


class TestSourceCapabilities:
    """Source strategy compatibility tests."""

    @pytest.mark.asyncio
    async def test_rejects_partitioned_tables_for_a_full_only_source(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Fail before querying an source that lacks partition support."""
        config = SyncConfig(
            projects={
                "default": ProjectConfig(
                    schemas={
                        "app": SchemaConfig(
                            connection="test",
                            tables=[PartitionedTable(name="p.d.events")],
                        )
                    }
                )
            }
        )
        monkeypatch.setattr(
            source_registry.sources,
            "configure",
            MagicMock(return_value=FullOnlySource()),
        )

        with pytest.raises(
            TypeError,
            match=exactly("Source 'full-only' does not support partitioned tables"),
        ):
            await planning.plan_partitioned_tables(
                AsyncMock(spec=Postgres),
                AsyncMock(spec=DuckDB),
                config,
                "run",
                "bucket",
            )


class TestPartitionBatching:
    def test_makes_one_task_with_one_merged_selection_for_a_contiguous_run(
        self,
    ) -> None:
        current = {
            partition_id: partition(partition_id, logical_bytes=300)
            for partition_id in ("0", "10", "20", "30")
        }
        changes = find_partition_changes(current, None, "s")

        changes, tasks = build_partition_tasks(
            partitioned_table(), current, changes, "run", "bucket", [], 10_000
        )

        assert {pid: change.path for pid, change in changes.items()} == dict.fromkeys(
            ("0", "10", "20", "30"),
            "s3://bucket/tmp/default__app/t/batches/0/data.parquet",
        )
        assert [task.selections for task in tasks] == [
            [RangeSelection(partition_id="0", column="cpf", lower=0, upper=40)]
        ]

    @pytest.mark.parametrize(
        ("count", "size", "target", "expected_sizes"),
        [
            pytest.param(1, 600, 1000, [1], id="one-partition"),
            pytest.param(
                3847, 630_000, 256_000_000, [406] * 9 + [193], id="large-table"
            ),
            pytest.param(5, 100, 250, [2, 2, 1], id="small-target"),
            pytest.param(3, 500, 250, [1, 1, 1], id="every-partition-over-the-target"),
        ],
    )
    def test_splits_a_large_table_into_batches_by_size(
        self, count: int, size: int, target: int, expected_sizes: list[int]
    ) -> None:
        ids = [str(number * 10) for number in range(count)]
        current = {pid: partition(pid, logical_bytes=size) for pid in ids}
        changes = find_partition_changes(current, None, "s")

        changes, tasks = build_partition_tasks(
            partitioned_table(), current, changes, "run", "bucket", [], target
        )

        assert [
            sum(1 for change in changes.values() if change.path == task.output_paths[0])
            for task in tasks
        ] == expected_sizes
        assert [task.bucket_path for task in tasks] == [
            f"s3://bucket/tmp/default__app/t/batches/{index}/data.parquet"
            for index in range(len(expected_sizes))
        ]
        assert all(len(task.selections) == 1 for task in tasks)
        assert all(len(change.path) > 0 for change in changes.values())

    def test_does_not_extract_a_partition_that_did_not_change(self) -> None:
        current = {pid: partition(pid, logical_bytes=1) for pid in ("0", "10", "20")}
        stored = TableState(
            strategy=Strategy.PARTITIONED,
            signature="s",
            partitions={"10": current["10"]},
        )
        changes = find_partition_changes(current, stored, "s")

        changes, tasks = build_partition_tasks(
            partitioned_table(), current, changes, "run", "bucket", [], 10_000
        )

        assert [task.selections for task in tasks] == [
            [current["0"].selection],
            [current["20"].selection],
        ]
        assert sorted(changes) == ["0", "20"]

    def test_plans_no_task_when_no_partition_needs_extraction(self) -> None:
        changes, tasks = build_partition_tasks(
            partitioned_table(), {}, {}, "run", "bucket", [], 10_000
        )

        assert (changes, tasks) == ({}, [])


class TestTableSignature:
    @pytest.mark.parametrize(
        ("before", "claim_before", "after", "claim_after"),
        [
            pytest.param(
                FullTable(
                    name="p.d.t",
                    rls=[
                        RlsRule(
                            conditions=[AttributeMapping(column="id", attribute="unit")]
                        )
                    ],
                ),
                None,
                FullTable(
                    name="p.d.t",
                    rls=[
                        RlsRule(
                            conditions=[
                                AttributeMapping(column="id", attribute="region")
                            ]
                        )
                    ],
                ),
                None,
                id="rls",
            ),
            pytest.param(
                FullTable(name="p.d.t", ducklake=DuckLakeTableConfig(sort=["col"])),
                None,
                FullTable(name="p.d.t", ducklake=DuckLakeTableConfig(sort=["other"])),
                None,
                id="sort",
            ),
            pytest.param(
                FullTable(name="p.d.t"),
                "old_claim",
                FullTable(name="p.d.t"),
                "new_claim",
                id="claim",
            ),
            pytest.param(
                PartitionedTable(name="p.d.t", n=4),
                None,
                PartitionedTable(name="p.d.t", n=5),
                None,
                id="partition-window",
            ),
            pytest.param(
                FullTable(name="p.d.t"),
                None,
                PartitionedTable(name="p.d.t"),
                None,
                id="strategy",
            ),
        ],
    )
    def test_changes_signature_for_relevant_fields(
        self,
        before: TableConfig,
        claim_before: str | None,
        after: TableConfig,
        claim_after: str | None,
    ) -> None:
        """Change the signature when a field that affects the output changes."""
        assert table_signature(before, claim_before, "m") != table_signature(
            after, claim_after, "m"
        )

    @hypothesis.given(
        schema_x=st.text(
            min_size=1, alphabet=st.characters(whitelist_categories=("Ll",))
        ),
        schema_y=st.text(
            min_size=1, alphabet=st.characters(whitelist_categories=("Ll",))
        ),
    )
    @hypothesis.example(schema_x="app", schema_y="other")
    def test_ignores_resolved_schema_in_signature(
        self, schema_x: str, schema_y: str
    ) -> None:
        table_x = FullTable(
            name="p.d.t", resolved_schema=schema_x, resolved_connection="test"
        )
        table_y = FullTable(
            name="p.d.t", resolved_schema=schema_y, resolved_connection="test"
        )
        assert table_signature(table_x, None, "m") == table_signature(
            table_y, None, "m"
        )


class TestPartitionOrdering:
    @pytest.mark.parametrize(
        ("ids", "expected"),
        [
            pytest.param(
                ["10", "__NULL__", "-10", "0"],
                ["-10", "0", "10", "__NULL__"],
                id="negative-ids-sort-by-value-and-the-remainder-is-last",
            ),
            pytest.param(
                ["20260902", "20260901"],
                ["20260901", "20260902"],
                id="time-ids-sort-ascending",
            ),
        ],
    )
    def test_sorts_partitions_by_bounds(
        self, ids: list[str], expected: list[str]
    ) -> None:
        partitions = [
            partition(
                partition_id,
                RemainderSelection(column="id", start=0, end=10)
                if partition_id == "__NULL__"
                else RangeSelection(
                    partition_id=partition_id,
                    column="id",
                    lower=int(partition_id),
                    upper=int(partition_id) + 1,
                ),
            )
            for partition_id in ids
        ]
        assert [
            item.partition_id for item in sorted(partitions, key=partition_sort_key)
        ] == expected


class TestSchemaPlanGrouping:
    @given(first=st.booleans(), second=st.booleans())
    def test_groups_full_table_plans_by_resolved_schema(
        self, first: bool, second: bool
    ) -> None:
        """Group full-table plans under their resolved schemas."""
        tables = [
            FullTable(
                name="p.one.first", resolved_schema="one", resolved_connection="test"
            ),
            FullTable(
                name="p.two.second", resolved_schema="two", resolved_connection="test"
            ),
        ]
        selected = [
            table
            for table, enabled in zip(tables, [first, second], strict=True)
            if enabled
        ]
        config = SyncConfig(
            projects={
                "default": ProjectConfig(
                    schemas={
                        "one": SchemaConfig(connection="test", tables=[tables[0]]),
                        "two": SchemaConfig(connection="test", tables=[tables[1]]),
                    }
                )
            }
        )
        signatures = {table.name: "signature" for table in selected}
        paths = {table.name: [f"s3://bucket/{table.table_name}"] for table in selected}
        plans = group_schema_plans(config, signatures, paths, {})
        grouped = {plan.schema_name: set(plan.signatures) for plan in plans}
        expected = {table.resolved_schema: {table.name} for table in selected}
        assert grouped == expected
