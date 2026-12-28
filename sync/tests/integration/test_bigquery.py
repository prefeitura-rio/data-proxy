from asyncio import to_thread
from datetime import UTC, date, datetime
from pathlib import Path
from tomllib import loads

import pytest
from google.cloud.bigquery import (
    DatasetReference,
    PartitionRange,
    QueryJobConfig,
    RangePartitioning,
    SchemaField,
    Table,
    TimePartitioning,
)

from sync.models import (
    FullTable,
    ProjectConfig,
    SchemaConfig,
    Strategy,
    SyncConfig,
    TableState,
)
from sync.planning import detect_changes
from sync.settings import settings
from sync.sources.bigquery.clients import BigQuery
from sync.sources.bigquery.partitions import (
    PartitionMetadata,
    partition_rows,
    physical_partitions,
    table_modified,
)
from sync.sources.bigquery.source import BigQuerySource
from sync.sources.connections import Connection
from sync.state import read_table_state, write_table_state
from tests.constants import MODIFIED
from tests.fixtures.types import Postgres
from tests.helpers.core import exactly


@pytest.fixture
async def bigquery_table(
    bigquery: BigQuery, bigquery_dataset: DatasetReference
) -> Table:
    return await to_thread(
        bigquery.client.create_table,
        Table(bigquery_dataset.table("items"), schema=[SchemaField("id", "INTEGER")]),
    )


async def test_reads_the_shared_emulator_fixture(bigquery: BigQuery) -> None:
    table = await bigquery.get_table("test.datasets.full_table")

    config = loads((Path(__file__).parents[2] / "config" / "seed.toml").read_text())

    assert table.full_table_id == "test:datasets.full_table"
    assert table.num_rows == config["tables"]["full_table"]["rows"]


@pytest.mark.parametrize(
    ("modified", "expected"),
    [
        pytest.param(
            datetime(2025, 1, 1, tzinfo=UTC), "1735689600000", id="whole-second"
        ),
        pytest.param(
            datetime(2025, 1, 1, 0, 0, 0, 123_000, tzinfo=UTC),
            "1735689600123",
            id="milliseconds",
        ),
    ],
)
async def test_returns_epoch_milliseconds(
    bigquery: BigQuery, bigquery_table: Table, modified: datetime, expected: str
) -> None:
    metadata = bigquery_table.to_api_repr()
    metadata["lastModifiedTime"] = str(int(modified.timestamp() * 1000))
    await to_thread(
        bigquery.client.update_table, Table.from_api_repr(metadata), ["modified"]
    )

    assert await table_modified(bigquery, str(bigquery_table.reference)) == expected


async def test_rejects_a_table_without_a_modification_time(
    bigquery: BigQuery, bigquery_table: Table
) -> None:
    metadata = bigquery_table.to_api_repr()
    metadata["lastModifiedTime"] = None
    await to_thread(
        bigquery.client.update_table, Table.from_api_repr(metadata), ["modified"]
    )
    name = str(bigquery_table.reference)

    with pytest.raises(
        ValueError, match=exactly(f"Missing BigQuery modification time: {name}")
    ):
        await table_modified(bigquery, name)


async def test_limits_time_partitions_to_latest_n(
    bigquery: BigQuery, bigquery_dataset: DatasetReference
) -> None:
    table = Table(
        bigquery_dataset.table("time_day"),
        schema=[SchemaField("data_particao", "DATE")],
    )
    table.time_partitioning = TimePartitioning(field="data_particao")
    await to_thread(bigquery.client.create_table, table)
    errors = await to_thread(
        bigquery.client.insert_rows_json,
        table,
        [{"data_particao": f"2025-01-0{day}"} for day in (1, 2, 3)],
    )
    assert len(errors) == 0, errors

    signature, partitions = await physical_partitions(
        bigquery, str(table.reference), "{}", n=2
    )
    repeated, _ = await physical_partitions(bigquery, str(table.reference), "{}", n=2)

    assert signature == repeated
    assert set(partitions) == {"20250102", "20250103"}
    assert all(partition.signature for partition in partitions.values())


@pytest.fixture
async def range_table(bigquery: BigQuery, bigquery_dataset: DatasetReference) -> Table:
    table = Table(
        bigquery_dataset.table("range_buckets"), schema=[SchemaField("cpf", "INTEGER")]
    )
    table.range_partitioning = RangePartitioning(
        field="cpf", range_=PartitionRange(start=0, end=25, interval=10)
    )
    table = await to_thread(bigquery.client.create_table, table)
    errors = await to_thread(
        bigquery.client.insert_rows_json,
        table,
        [{"cpf": value} for value in (0, 1, 20, 21)],
    )
    assert len(errors) == 0, errors
    metadata = table.to_api_repr()
    metadata["lastModifiedTime"] = str(int(MODIFIED.timestamp() * 1000))
    return await to_thread(
        bigquery.client.update_table, Table.from_api_repr(metadata), ["modified"]
    )


async def test_rejects_n_for_range_partitions(
    bigquery: BigQuery, range_table: Table
) -> None:
    name = str(range_table.reference)
    with pytest.raises(
        ValueError,
        match=exactly(f"n is only supported for time-partitioned tables: {name}"),
    ):
        await physical_partitions(bigquery, name, "{}", n=1)


async def test_partitions_returns_validated_partition_rows(
    bigquery: BigQuery, bigquery_dataset: DatasetReference, range_table: Table
) -> None:
    rows = await partition_rows(
        bigquery, "test", bigquery_dataset.dataset_id, range_table.table_id
    )

    assert {row.partition_id: row for row in rows} == {
        partition_id: PartitionMetadata(
            partition_id=partition_id, last_modified_time=MODIFIED, logical_bytes=size
        )
        for partition_id, size in (("0", 2), ("20", 4))
    }


async def test_reuses_and_closes_one_project_client(
    bigquery: BigQuery, bigquery_table: Table, monkeypatch: pytest.MonkeyPatch
) -> None:
    source = BigQuerySource()
    closes = 0
    name = str(bigquery_table.reference)
    try:
        first = await source.client_for(name)
        close = first.client.close

        def counted_close() -> None:
            nonlocal closes
            closes += 1
            close()

        monkeypatch.setattr(first.client, "close", counted_close)
        second = await source.client_for(f"test.{bigquery_table.dataset_id}.other")

        assert first is second
        assert (await first.get_table(name)).table_id == bigquery_table.table_id
    finally:
        await source.close()

    await source.close()
    assert closes == 1
    assert source.clients == {}


@pytest.mark.parametrize(
    ("start", "end", "values", "expected"),
    [
        pytest.param(
            0,
            25,
            [None, -1, 0, 1, 20, 21, 25],
            {"__NULL__": 0, "__UNPARTITIONED__": 4, "0": 2, "20": 4},
            id="null-and-out-of-range",
        ),
        pytest.param(5, 25, [5, 14, 15, 24], {"5": 3, "15": 4}, id="nonzero-start"),
    ],
)
async def test_range_partition_boundaries(
    bigquery: BigQuery,
    bigquery_dataset: DatasetReference,
    start: int,
    end: int,
    values: list[int | None],
    expected: dict[str, int],
) -> None:
    table = Table(
        bigquery_dataset.table("boundaries"), schema=[SchemaField("id", "INTEGER")]
    )
    table.range_partitioning = RangePartitioning(
        field="id", range_=PartitionRange(start=start, end=end, interval=10)
    )
    await to_thread(bigquery.client.create_table, table)
    errors = await to_thread(
        bigquery.client.insert_rows_json, table, [{"id": value} for value in values]
    )
    assert len(errors) == 0, errors

    rows = await partition_rows(
        bigquery, "test", bigquery_dataset.dataset_id, table.table_id
    )

    assert {row.partition_id: row.logical_bytes for row in rows} == expected


async def test_missing_source_metadata_preserves_state_and_plans_its_neighbor(
    bigquery: BigQuery, bigquery_table: Table, postgres: Postgres
) -> None:
    missing = f"test.{bigquery_table.dataset_id}.missing"
    healthy = str(bigquery_table.reference)
    previous = TableState(strategy=Strategy.FULL, signature="previous")
    await write_table_state(postgres.backend, missing, previous)
    config = SyncConfig(
        projects={
            postgres.namespace.schema.split("__", 1)[0]: ProjectConfig(
                schemas={
                    postgres.namespace.schema.split("__", 1)[1]: SchemaConfig(
                        connection="test",
                        tables=[FullTable(name=missing), FullTable(name=healthy)],
                    )
                }
            )
        }
    )

    failed: set[str] = set()
    changed = await detect_changes(postgres.backend, config, failed)

    assert failed == {missing}
    assert set(changed) == {healthy}
    assert await read_table_state(postgres.backend, missing) == previous
    result = await postgres.connection.execute(
        "SELECT reason, fields->>'table' FROM syncs.error_log WHERE fields->>'table'=%s",
        (missing,),
    )
    assert await result.fetchall() == [("source_metadata_failed", missing)]


async def test_unavailable_connection_preserves_state_and_plans_another_schema(
    bigquery: BigQuery,
    bigquery_table: Table,
    postgres: Postgres,
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    unavailable = f"test.{bigquery_table.dataset_id}.unavailable"
    healthy = str(bigquery_table.reference)
    previous = TableState(strategy=Strategy.FULL, signature="previous")
    await write_table_state(postgres.backend, unavailable, previous)
    monkeypatch.setitem(
        settings.connections,
        "unavailable",
        Connection.model_validate(
            {"type": "bigquery", "credentials_directory": str(tmp_path / "missing")}
        ),
    )
    project, schema = postgres.namespace.schema.split("__", 1)
    config = SyncConfig(
        projects={
            project: ProjectConfig(
                schemas={
                    schema: SchemaConfig(
                        connection="test", tables=[FullTable(name=healthy)]
                    ),
                    "unavailable": SchemaConfig(
                        connection="unavailable", tables=[FullTable(name=unavailable)]
                    ),
                }
            )
        }
    )
    failed: set[str] = set()

    changed = await detect_changes(postgres.backend, config, failed)

    assert failed == {unavailable}
    assert set(changed) == {healthy}
    assert await read_table_state(postgres.backend, unavailable) == previous
    result = await postgres.connection.execute(
        "SELECT reason FROM syncs.error_log WHERE fields->>'table'=%s",
        (unavailable,),
    )
    assert await result.fetchall() == [("source_metadata_failed",)]


async def test_date_literals_do_not_follow_the_host_timezone(
    bigquery: BigQuery,
) -> None:
    rows = await bigquery.query(
        "SELECT DATE '2026-12-20' AS day", params=QueryJobConfig()
    )

    assert [dict(row.items()) for row in rows] == [{"day": date(2026, 12, 20)}]
