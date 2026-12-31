"""Publish scratch Parquet files into per-schema DuckLake catalogs."""

import re
from dataclasses import dataclass
from typing import TYPE_CHECKING, Final, assert_never
from urllib.parse import quote

from psycopg.sql import Composable, Identifier, Literal

from .batching import runs
from .conditions import selection_condition
from .executor import Executor
from .models import (
    DuckLakePartition,
    DuckLakePartitionTransform,
    PartitionedTablePlan,
    PublicationResult,
    SyncConfig,
    SyncPlan,
    TableConfig,
)
from .settings import settings
from .sources.partitions import (
    PhysicalPartition,
    RangeSelection,
    RemainderSelection,
    TimeRangeSelection,
)
from .state import build_table_states, emit_error, write_table_states
from .types import DatabaseRow, DescribeRow, DuckDBParams
from .utils import limit_removals

if TYPE_CHECKING:
    from .duckdb import DuckDB
    from .postgres import Postgres


def data_folder(schema: str) -> str:
    """Return the S3 folder of the data files of a schema, under the catalog path.

    The folder is the short name in the project default, and `<project>_<schema>` in another project. The index
    `schemas_data_prefix` of the console keeps two schemas out of one folder. A name without the project form is its
    own folder.
    """
    project, separator, short = schema.partition("__")
    if len(separator) == 0:
        return schema

    return short if project == "default" else f"{project}_{short}"


def data_path(schema: str) -> str:
    """Return the S3 location of the DuckLake data files of a schema."""
    return f"s3://{settings.S3_BUCKET}/{settings.duckdb_backend.ducklake.catalog_path}/{quote(data_folder(schema), safe='')}"


@dataclass(frozen=True, slots=True)
class DuckLakePaths:
    """Catalog address, metadata schema and S3 data location for one schema."""

    catalog: str
    data: str
    metadata_schema: str

    @classmethod
    def for_schema(cls, schema: str) -> DuckLakePaths:
        """Build locations for one schema: its own metadata schema in the catalog database."""
        return cls(
            catalog=f"ducklake:postgres:{settings.DUCKLAKE_CATALOG_URL.get_secret_value()}",
            data=data_path(schema),
            metadata_schema=schema,
        )


def planned_paths(
    plan: SyncPlan, table: str, partitioned: PartitionedTablePlan | None
) -> list[str]:
    """Return scratch paths for one table."""
    match partitioned:
        case PartitionedTablePlan():
            return list(
                dict.fromkeys(
                    change.path
                    for change in partitioned.changes.values()
                    if change.kind in {"add", "update"}
                )
            )
        case None:
            return plan.paths.get(table, [])
        case _:
            assert_never(partitioned)


def empty_incremental_tables(plan: SyncPlan) -> set[str]:
    """Return incremental tables with no data changes."""
    return {
        name
        for name, table_plan in plan.partitioned_tables.items()
        if not table_plan.full_rebuild and len(table_plan.changes) == 0
    }


def failed_partition_ids(
    table_plan: PartitionedTablePlan, failed_paths: set[str]
) -> set[str]:
    """Return the partitions whose extraction output failed."""
    return {
        partition_id
        for partition_id, change in table_plan.changes.items()
        if change.kind in {"add", "update"} and change.path in failed_paths
    }


def restore_partition(table_plan: PartitionedTablePlan, partition_id: str) -> None:
    """Roll one partition back to its previous state."""
    change = table_plan.changes.pop(partition_id)
    previous = change.previous
    match previous:
        case None:
            table_plan.current_partitions.pop(partition_id, None)
        case PhysicalPartition():
            table_plan.current_partitions[partition_id] = previous


def plan_publication(
    plan: SyncPlan, failed_paths: set[str]
) -> tuple[SyncPlan, set[str], dict[str, set[str]]]:
    """Remove failed extraction outputs from a publication plan."""
    reduced = plan.model_copy(deep=True)
    blocked = {
        table
        for table, paths in plan.paths.items()
        if any(path in failed_paths for path in paths)
    }

    failed_partitions: dict[str, set[str]] = {}

    for table, table_plan in reduced.partitioned_tables.items():
        failed_ids = failed_partition_ids(table_plan, failed_paths)

        if len(failed_ids) == 0:
            continue

        failed_partitions[table] = failed_ids

        if table_plan.full_rebuild:
            blocked.add(table)
        else:
            for partition_id in failed_ids:
                restore_partition(table_plan, partition_id)

    return reduced, blocked, failed_partitions


def custom_partitioning_expression(partitions: list[DuckLakePartition]) -> str:
    """Render configured DuckLake partition transforms."""
    expressions: list[str] = []
    for partition in partitions:
        column = Identifier(partition.column).as_string(None)
        match partition.transform:
            case DuckLakePartitionTransform.IDENTITY:
                expressions.append(column)
            case DuckLakePartitionTransform.BUCKET:
                expressions.append(f"bucket({partition.buckets}, {column})")
            case DuckLakePartitionTransform.YEAR:
                expressions.append(f"year({column})")
            case DuckLakePartitionTransform.MONTH:
                expressions.append(f"month({column})")
            case DuckLakePartitionTransform.DAY:
                expressions.append(f"day({column})")
            case DuckLakePartitionTransform.HOUR:
                expressions.append(f"hour({column})")
            case _:
                assert_never(partition.transform)
    return ", ".join(expressions)


def source_partition_column(partitioned: PartitionedTablePlan) -> str | None:
    """Return the DuckLake partition column that a source gives, or None for no partitioning.

    A time source partitions the table by its time column. An integer range source gives none: the column can
    hold a different value in each row, and DuckLake makes one partition for each value, so a commit of a large
    table runs out of memory and leaves one file for each row.
    """
    if len(partitioned.current_partitions) == 0:
        return None
    selection = next(iter(partitioned.current_partitions.values())).selection
    match selection:
        case TimeRangeSelection(column=column):
            return Identifier(column).as_string(None)
        case RangeSelection() | RemainderSelection():
            return None
        case _:
            assert_never(selection)


PARQUET_ROW_GROUP_SIZE: Final = 122_880
"""Rows in one row group. This is the DuckDB default, and DuckDB reads row groups of 100000 rows or more fastest. PARQUET_ROW_GROUP_BYTES bounds the memory of wide rows."""

PARQUET_ROW_GROUP_BYTES: Final = "32MB"
"""Size of one row group before DuckDB starts the next one. Wide rows reach this size long before they reach the rows limit."""

GEOMETRY_CRS: Final = re.compile(r"GEOMETRY\s*\(\s*'(?:[^']|'')*'\s*\)", re.IGNORECASE)


def same_column_type(existing: str, source: str) -> bool:
    """Tell whether two DuckDB column types are the same type.

    DuckLake keeps no CRS for a GEOMETRY column, so the catalog says GEOMETRY while a Parquet file says GEOMETRY('OGC:CRS84').
    """

    def canonical(type_name: str) -> str:
        return GEOMETRY_CRS.sub("GEOMETRY", type_name).upper()

    return canonical(existing) == canonical(source)


async def evolve_table_schema(
    duckdb_conn: DuckDB, table_name: str, parquet_path: str
) -> None:
    """Apply the source schema to an existing table.

    The source schema is authoritative: removed columns are dropped and any
    type change goes directly to DuckDB, which fails when the cast is invalid.
    """
    existing_rows = await Executor[DuckDBParams, list[DatabaseRow]](
        conn=duckdb_conn
    ).query(
        "duckdb/describe_table",
        mapping={"table": Identifier(table_name)},
        expect=DescribeRow,
    )

    source_rows = await Executor[DuckDBParams, list[DatabaseRow]](
        conn=duckdb_conn
    ).query(
        "duckdb/describe_parquet",
        params=[parquet_path],
        expect=DescribeRow,
    )

    existing = {row[0]: row[1] for row in existing_rows}
    source = {row[0]: row[1] for row in source_rows}

    alterations: list[dict[str, str]] = [
        {
            "operation": "drop",
            "column": Identifier(column).as_string(None),
            "type": "",
        }
        for column in sorted(existing.keys() - source.keys())
    ]

    for column, source_type in source.items():
        existing_type = existing.get(column)

        if existing_type is None:
            alterations.append(
                {
                    "operation": "add",
                    "column": Identifier(column).as_string(None),
                    "type": source_type,
                }
            )
            continue

        if same_column_type(existing_type, source_type):
            continue
        if existing_type.upper() == "INTERVAL" and source_type.upper() == "VARCHAR":
            raise ValueError(
                f"Column {column!r} of table {table_name!r} has type INTERVAL in DuckLake, "
                "but the dump writes VARCHAR. Recreate the table to change its type."
            )

        alterations.append(
            {
                "operation": "promote",
                "column": Identifier(column).as_string(None),
                "type": source_type,
            }
        )

    for alteration in alterations:
        await Executor[DuckDBParams, list[DatabaseRow]](conn=duckdb_conn).execute(
            "duckdb/alter_column",
            mapping={
                "table": Identifier(table_name),
                "alterations": [alteration],
            },
        )


async def current_sort(duckdb_conn: DuckDB, table: TableConfig) -> list[str]:
    """Return the active DuckLake sort columns for a table."""
    rows = await Executor[DuckDBParams, list[DatabaseRow]](conn=duckdb_conn).query(
        "duckdb/get_sort",
        {
            "metadata_catalog": f"__ducklake_metadata_dl.{Identifier(table.resolved_schema).as_string(None)}"
        },
        params=[table.table_name],
        expect=tuple[str],
    )

    return [row[0].strip('"') for row in rows]


async def has_partitioning(duckdb_conn: DuckDB, table: TableConfig) -> bool:
    """Return whether a DuckLake table has a partition key."""
    rows = await Executor[DuckDBParams, list[DatabaseRow]](conn=duckdb_conn).query(
        "duckdb/get_partitioning",
        {
            "metadata_catalog": f"__ducklake_metadata_dl.{Identifier(table.resolved_schema).as_string(None)}"
        },
        params=[table.table_name],
        expect=tuple[int],
    )

    return len(rows) > 0 and rows[0][0] > 0


async def table_exists(duckdb_conn: DuckDB, table_name: str) -> bool:
    """Return whether a DuckLake table already exists."""
    rows = await Executor[DuckDBParams, list[DatabaseRow]](conn=duckdb_conn).query(
        "duckdb/table_exists",
        params=[table_name],
        expect=tuple[int],
    )

    return len(rows) > 0 and rows[0][0] > 0


def table_prefix(schema: str, table: str) -> str:
    """Return the key prefix of the folder that holds the data files of one table."""
    return f"{settings.duckdb_backend.ducklake.catalog_path}/{quote(data_folder(schema), safe='')}/main/{table}"


async def drop_tables_except(duckdb_conn: DuckDB, keep: set[str]) -> list[str]:
    """Drop every table of the attached catalog that is not in keep, and return their names."""
    executor = Executor[DuckDBParams, list[DatabaseRow]](conn=duckdb_conn)
    rows = await executor.query("duckdb/list_tables", expect=tuple[str])
    dropped = sorted(name for (name,) in rows if name not in keep)
    limit_removals(dropped, "tables")

    for name in dropped:
        await executor.execute("duckdb/drop_table", mapping={"table": Identifier(name)})

    return dropped


def table_sort(table: TableConfig) -> list[str]:
    """Return the sort columns that the configuration names, or an empty list."""
    return [] if table.ducklake.sort is None else table.ducklake.sort


def validate_sort_columns(table: TableConfig, source_columns: set[str]) -> None:
    """Fail when configured sort columns are not in the source schema."""
    unknown = set(table_sort(table)) - source_columns
    if len(unknown) > 0:
        raise ValueError(f"Unknown DuckLake sort columns: {', '.join(sorted(unknown))}")


async def apply_sort(
    duckdb_conn: DuckDB,
    name: Composable,
    table: TableConfig,
    path: str,
    existing: bool,
) -> None:
    """Set or reset the DuckLake sort order to match the configuration."""
    configured_sort = table_sort(table)
    if len(configured_sort) > 0:
        source_rows = await Executor[DuckDBParams, list[DatabaseRow]](
            conn=duckdb_conn
        ).query(
            "duckdb/describe_parquet",
            params=[path],
            expect=DescribeRow,
        )
        validate_sort_columns(table, {row[0] for row in source_rows})

    active_sort: list[str] = await current_sort(duckdb_conn, table) if existing else []

    if active_sort != configured_sort and (len(configured_sort) > 0 or existing):
        sort_columns = ", ".join(
            Identifier(column).as_string(None) for column in configured_sort
        )

        await Executor[DuckDBParams, list[DatabaseRow]](conn=duckdb_conn).execute(
            "duckdb/set_sorted_by",
            mapping={"table": name, "sort_columns": sort_columns},
        )


def partition_expression(
    table: TableConfig, partitioned: PartitionedTablePlan | None
) -> str | None:
    """Return the DuckLake partition expression of a table, or None for a table with no partitioning."""
    if table.ducklake.partitioning is not None and len(table.ducklake.partitioning) > 0:
        return custom_partitioning_expression(table.ducklake.partitioning)

    if partitioned is not None:
        return source_partition_column(partitioned)

    return None


async def apply_partitioning(
    duckdb_conn: DuckDB,
    name: Composable,
    table: TableConfig,
    partitioned: PartitionedTablePlan | None,
    existing: bool,
) -> None:
    """Set or reset DuckLake partitioning to match the configuration."""
    partitioning = partition_expression(table, partitioned)

    if partitioning is not None or (
        existing and await has_partitioning(duckdb_conn, table)
    ):
        await Executor[DuckDBParams, list[DatabaseRow]](conn=duckdb_conn).execute(
            "duckdb/set_partitioned_by",
            mapping={
                "table": name,
                "partitioning": "" if partitioning is None else partitioning,
            },
        )


async def ensure_table(
    duckdb_conn: DuckDB,
    table: TableConfig,
    path: str,
    partitioned: PartitionedTablePlan | None,
) -> None:
    """Create or evolve a DuckLake table and apply sort and partitioning."""
    name = Identifier(table.table_name)
    existing = await table_exists(duckdb_conn, table.table_name)

    if existing:
        await evolve_table_schema(duckdb_conn, table.table_name, path)
    else:
        await Executor[DuckDBParams, list[DatabaseRow]](conn=duckdb_conn).execute(
            "duckdb/create_table",
            mapping={"table": name},
            params=[path],
        )

    await apply_sort(duckdb_conn, name, table, path, existing)
    await apply_partitioning(duckdb_conn, name, table, partitioned, existing)


def affected_predicates(partitioned: PartitionedTablePlan) -> list[str]:
    """Return one delete predicate for each run of contiguous changed or removed partitions.

    An unchanged partition ends a run, so a predicate never reaches rows that this commit keeps.
    """
    physical = dict(partitioned.current_partitions)

    for partition_id, change in partitioned.changes.items():
        replaced = change.current if change.current is not None else change.previous

        if replaced is not None:
            physical[partition_id] = replaced

    return [
        selection_condition(run.selection).as_string(None)
        for run in runs(physical, partitioned.changes.keys(), None)
    ]


async def delete_existing_rows(
    duckdb_conn: DuckDB,
    name: Composable,
    partitioned: PartitionedTablePlan | None,
) -> None:
    """Delete rows that the new files replace."""
    if partitioned is None or partitioned.full_rebuild:
        predicate = ""
    else:
        predicates = affected_predicates(partitioned)

        if len(predicates) == 0:
            return

        predicate = " OR ".join(predicates)

    await Executor[DuckDBParams, list[DatabaseRow]](conn=duckdb_conn).execute(
        "duckdb/delete_partition",
        mapping={"table": name, "partition_predicate": predicate},
    )


def insert_batches(
    table: TableConfig, partitioned: PartitionedTablePlan | None, paths: list[str]
) -> list[list[str]]:
    """Return the files of each insert: one insert for each file of a sorted or partitioned table, and one for the others."""
    if len(paths) == 0:
        return []

    if (
        len(table_sort(table)) > 0
        or partition_expression(table, partitioned) is not None
    ):
        return [[path] for path in paths]

    return [paths]


async def commit_table(
    duckdb_conn: DuckDB,
    table: TableConfig,
    paths: list[str],
    partitioned: PartitionedTablePlan | None,
) -> None:
    """Replace or append scratch files in one DuckLake transaction.

    A sorted or partitioned table gets one insert for each file. DuckLake keeps the rows of an insert in memory, to sort
    them or to split them into partition files, so an insert holds one batch and not the whole table. A sort also keeps
    tight row groups in each file. A table with neither gets one insert, which streams.
    """
    if len(paths) == 0 and (
        partitioned is None
        or (not partitioned.full_rebuild and len(partitioned.changes) == 0)
    ):
        return

    name = Identifier(table.table_name)
    if len(paths) > 0:
        await ensure_table(duckdb_conn, table, paths[0], partitioned)

    async with duckdb_conn.atomic():
        await delete_existing_rows(duckdb_conn, name, partitioned)

        for batch in insert_batches(table, partitioned, paths):
            await Executor[DuckDBParams, list[DatabaseRow]](conn=duckdb_conn).execute(
                "duckdb/insert_parquet",
                mapping={"table": name},
                params=[batch],
            )


async def attach_catalog(
    duckdb_conn: DuckDB, paths: DuckLakePaths, encrypted: bool
) -> None:
    """Attach one per-schema DuckLake catalog for writing."""
    await Executor[DuckDBParams, list[DatabaseRow]](conn=duckdb_conn).execute(
        "duckdb/attach",
        mapping={
            "catalog_uri": Literal(paths.catalog),
            "data_path": Literal(paths.data),
            "metadata_schema": Literal(paths.metadata_schema),
            "encrypted": encrypted,
        },
    )


async def configure_catalog(
    duckdb_conn: DuckDB, paths: DuckLakePaths, encrypted: bool
) -> None:
    """Attach one per-schema DuckLake catalog and set its file-size and row-group options."""
    await attach_catalog(duckdb_conn, paths, encrypted)
    await Executor[DuckDBParams, list[DatabaseRow]](conn=duckdb_conn).execute(
        "duckdb/set_option",
        mapping={
            "option_name": "target_file_size",
            "option_value": Literal(settings.duckdb_backend.ducklake.target_file_size),
        },
    )
    await Executor[DuckDBParams, list[DatabaseRow]](conn=duckdb_conn).execute(
        "duckdb/set_option",
        mapping={
            "option_name": "parquet_row_group_size",
            "option_value": Literal(PARQUET_ROW_GROUP_SIZE),
        },
    )
    await Executor[DuckDBParams, list[DatabaseRow]](conn=duckdb_conn).execute(
        "duckdb/set_option",
        mapping={
            "option_name": "parquet_row_group_size_bytes",
            "option_value": Literal(PARQUET_ROW_GROUP_BYTES),
        },
    )


async def apply_maintenance(
    duckdb_conn: DuckDB, paths: DuckLakePaths, encrypted: bool
) -> int:
    """Apply DuckLake maintenance to one catalog and return its current snapshot."""
    await attach_catalog(duckdb_conn, paths, encrypted)
    executor = Executor[DuckDBParams, list[DatabaseRow]](conn=duckdb_conn)
    await executor.execute(
        "duckdb/maintenance",
        mapping={
            "max_compacted_files": Literal(
                settings.duckdb_backend.ducklake.max_compacted_files
            ),
            "rewrite_delete_threshold": Literal(
                settings.duckdb_backend.ducklake.rewrite_delete_threshold
            ),
        },
    )
    interval = Literal(
        f"{settings.duckdb_backend.ducklake.snapshot_expiration.removesuffix('d')} days"
    )
    expired = await executor.query(
        "duckdb/expired_snapshots",
        mapping={
            "retention_interval": interval,
            "max_snapshots": Literal(settings.duckdb_backend.ducklake.max_snapshots),
        },
        expect=tuple[int],
    )
    if len(expired) > 0:
        await executor.execute(
            "duckdb/expire_snapshots", params=[[row[0] for row in expired]]
        )
    await executor.execute("duckdb/cleanup_files", mapping={"grace_interval": interval})

    return await current_snapshot_id(duckdb_conn)


async def emit_blocked_errors(
    pg_conn: Postgres, blocked: set[str], empty: set[str]
) -> None:
    """Record one blocked-table error for each table that will not publish."""
    for name in blocked | empty:
        await emit_error(pg_conn, "table_blocked", table=name)


async def publish_tables(
    duckdb_conn: DuckDB,
    pg_conn: Postgres,
    config: SyncConfig,
    plan: SyncPlan,
    eligible: set[str],
) -> set[str]:
    """Commit eligible tables into one attached DuckLake catalog.

    Each table gets its state right after its commit, so a failure later in the schema keeps the tables that committed.
    """
    tables = {table.name: table for table in config.tables}
    published: set[str] = set()

    for name in sorted(eligible):
        table = tables[name]
        partitioned = plan.partitioned_tables.get(name)
        await commit_table(
            duckdb_conn,
            table,
            planned_paths(plan, name, partitioned),
            partitioned,
        )
        committed = PublicationResult(plan=plan, published_tables={name})
        await write_table_states(pg_conn, build_table_states(committed, config))
        published.add(name)
    return published


async def current_snapshot_id(duckdb_conn: DuckDB) -> int:
    """Return the current snapshot ID of the attached DuckLake catalog."""
    rows = await Executor[DuckDBParams, list[DatabaseRow]](conn=duckdb_conn).query(
        "duckdb/current_snapshot",
        expect=tuple[int],
    )
    return rows[0][0]


async def publish_schema(
    duckdb_conn: DuckDB,
    pg_conn: Postgres,
    config: SyncConfig,
    plan: SyncPlan,
    failed_paths: set[str],
) -> PublicationResult:
    """Publish one schema sequentially into its metadata schema of the catalog database."""
    reduced_plan, blocked_tables, _failed = plan_publication(plan, failed_paths)
    changed = plan.signatures.keys() | plan.partitioned_tables.keys()
    empty = empty_incremental_tables(reduced_plan)
    eligible = changed - blocked_tables - empty

    await emit_blocked_errors(pg_conn, blocked_tables, empty)

    await configure_catalog(
        duckdb_conn,
        DuckLakePaths.for_schema(plan.schema_name),
        config.schemas[plan.schema_name].ducklake.encrypted,
    )
    published = await publish_tables(
        duckdb_conn, pg_conn, config, reduced_plan, eligible
    )

    return PublicationResult(
        plan=reduced_plan,
        published_tables=published,
        snapshot_id=await current_snapshot_id(duckdb_conn)
        if len(published) > 0
        else None,
    )
