import asyncio
from contextlib import closing
from pathlib import Path

import duckdb
import pytest
from psycopg.sql import SQL, Composable

from sync.duckdb import DuckDB
from sync.extraction import run_extraction
from sync.sources.partitions import (
    RangeSelection,
)
from sync.sources.registry import sources
from tests.helpers.state import dump_task


class TestExtractionReports:
    """What an extraction tells about its work."""

    @pytest.mark.asyncio
    async def test_reports_the_rows_and_the_size_of_each_partition(
        self, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Each partition gets a line with its rows and the size of its file, in the order of the selections."""

        class Twenty:
            def prepare(self, table: str) -> Composable:
                return SQL("SELECT 1;")

            def scan(self, table: str) -> Composable:
                return SQL("(SELECT i AS cpf FROM range(20) AS t(i))")

        def configure(name: str) -> Twenty:
            return Twenty()

        monkeypatch.setattr(sources, "configure", configure)
        reports: list[tuple[str, dict[str, str | int | float | bool]]] = []

        async def report(message: str, /, **fields: str | float | bool) -> None:
            reports.append((message, fields))

        task = dump_task(
            bucket_path=str(tmp_path / "t.parquet"),
            selections=[
                RangeSelection(partition_id="0", column="cpf", lower=0, upper=5),
                RangeSelection(partition_id="1", column="cpf", lower=5, upper=20),
            ],
        )
        with closing(duckdb.connect()) as connection:
            await run_extraction(DuckDB(connection=connection), task, report)
        assert [(message, fields.get("rows")) for message, fields in reports] == [
            ("Source described", None),
            ("Partition written", 5),
            ("Partition written", 15),
        ]
        assert reports[0][1] == {"columns": 1}
        assert [fields["partition_number"] for _, fields in reports[1:]] == [1, 2]
        assert all(fields["partition_count"] == 2 for _, fields in reports[1:])
        for _, fields in reports[1:]:
            written = await asyncio.to_thread(Path(str(fields["path"])).stat)

            assert fields["bytes"] == written.st_size
