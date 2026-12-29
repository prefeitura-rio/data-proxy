"""Source-to-Parquet extraction statement builders and runner."""

import threading
from time import monotonic
from typing import TYPE_CHECKING, assert_never

from asyncer import asyncify
from psycopg.sql import Identifier, Literal

from .executor import Executor
from .sources.partitions import (
    AllSelection,
    RangeSelection,
    RemainderSelection,
    TaskSelection,
    TimeRangeSelection,
)
from .sources.registry import sources
from .types import DescribeRow

if TYPE_CHECKING:
    from collections.abc import Awaitable, Callable

    from .duckdb import DuckDB
    from .models import DumpTask
    from .types import DatabaseRow, DuckDBParams, TemplateValue


type Report = Callable[..., Awaitable[None]]
"""Say what an extraction did: the dump workflow passes its log function, which takes a message and fields."""


def build_extraction_query(
    task: DumpTask, selection: TaskSelection, path: str
) -> tuple[str, dict[str, TemplateValue]]:
    """Return one extraction template and its values."""
    mapping: dict[str, TemplateValue] = {
        "source_expression": sources.configure(task.connection).scan(task.table),
        "parquet_path": Literal(path),
        "json_columns": [
            Identifier(column).as_string(None) for column in task.json_columns
        ],
    }

    match selection:
        case AllSelection():
            return "duckdb/write_all", mapping
        case (
            RangeSelection(column=column, lower=lower, upper=upper)
            | TimeRangeSelection(column=column, lower=lower, upper=upper)
        ):
            mapping |= {
                "partition_column": Identifier(column),
                "lower_bound": Literal(lower),
                "upper_bound": Literal(upper),
            }
            return "duckdb/write_partition", mapping
        case RemainderSelection(column=column, start=start, end=end):
            mapping |= {
                "partition_column": Identifier(column),
                "lower_bound": Literal(start),
                "upper_bound": Literal(end),
            }
            return "duckdb/write_remainder", mapping
        case _:  # pragma: no cover
            assert_never(selection)


# The BigQuery extension fails with CURL error 77 (a problem with the CA certificates) when several connections of one
# process send their first request at the same time. A connection that has made one request works.
FIRST_REQUEST = threading.Lock()


# DESCRIBE returns the name, the type, null, key, default and extra of each column. A COPY with RETURN_STATS returns
# the file name, the rows, the file size, the footer size, the column statistics, the partition keys and file metadata.
async def run_extraction(duckdb_conn: DuckDB, task: DumpTask, report: Report) -> None:
    """Extract each selection to its own scratch Parquet file, and report each step."""
    executor: Executor[DuckDBParams, list[DatabaseRow]] = Executor(conn=duckdb_conn)
    source = sources.configure(task.connection)
    scan = source.scan(task.table)
    await asyncify(FIRST_REQUEST.acquire)()
    try:
        await duckdb_conn.execute(source.prepare(task.table).as_string(None))
        columns = await executor.query(
            "duckdb/describe_source",
            {"source_expression": scan},
            expect=DescribeRow,
        )
    finally:
        FIRST_REQUEST.release()

    await report("Source described", columns=len(columns))
    interval_columns = [
        Identifier(column[0]).as_string(None)
        for column in columns
        if column[1].upper() == "INTERVAL"
    ]

    total = len(task.selections)
    for index, (selection, path) in enumerate(
        zip(task.selections, task.output_paths, strict=True), start=1
    ):
        template, mapping = build_extraction_query(task, selection, path)
        mapping["interval_columns"] = interval_columns
        started = monotonic()
        written = await executor.query(
            template,
            mapping,
            expect=tuple[str, int, int, int, object, object, object],
        )
        await report(
            "Partition written",
            path=path,
            partition_number=index,
            partition_count=total,
            rows=sum(row[1] for row in written),
            bytes=sum(row[2] for row in written),
            seconds=round(monotonic() - started, 1),
        )
