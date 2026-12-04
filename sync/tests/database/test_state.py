import pytest
from psycopg import AsyncConnection

from sync.models import (
    FullTable,
    PublicationResult,
    SchemaConfig,
    Strategy,
    SyncConfig,
    SyncPlan,
    TableState,
)
from sync.postgres import Postgres
from sync.state import (
    build_table_states,
    emit_error,
    read_table_signature,
    read_table_state,
    write_table_states,
)
from tests.helpers.state import partition

pytestmark = pytest.mark.postgres


async def test_written_full_table_state_returns_its_signature(
    dbos_conn: AsyncConnection,
) -> None:
    pg = Postgres(connection=dbos_conn)
    state = TableState(strategy=Strategy.FULL, signature="abc")

    await write_table_states(pg, {"p.d.t": state})

    assert await read_table_signature(pg, "p.d.t") == "abc"


async def test_replacing_state_overwrites_the_old_signature(
    dbos_conn: AsyncConnection,
) -> None:
    pg = Postgres(connection=dbos_conn)
    await write_table_states(
        pg, {"p.d.t": TableState(strategy=Strategy.FULL, signature="old")}
    )

    await write_table_states(
        pg, {"p.d.t": TableState(strategy=Strategy.FULL, signature="new")}
    )

    assert await read_table_signature(pg, "p.d.t") == "new"


async def test_an_unknown_table_has_no_state(dbos_conn: AsyncConnection) -> None:
    assert await read_table_state(Postgres(connection=dbos_conn), "p.d.unknown") is None


async def test_an_extraction_error_persists_its_reason_and_fields(
    dbos_conn: AsyncConnection,
) -> None:
    await emit_error(
        Postgres(connection=dbos_conn),
        "extraction_failed",
        table="p.d.t",
        error="boom",
    )

    rows = await (
        await dbos_conn.execute(
            "SELECT reason, fields FROM data_proxy.errors WHERE fields ->> 'table' = %s",
            ("p.d.t",),
        )
    ).fetchall()
    assert rows == [("extraction_failed", {"table": "p.d.t", "error": "boom"})]


async def test_partitioned_state_preserves_its_manifest(
    dbos_conn: AsyncConnection,
) -> None:
    pg = Postgres(connection=dbos_conn)
    state = TableState(
        strategy=Strategy.PARTITIONED,
        signature="sig",
        partitions={"1": partition("1")},
    )

    await write_table_states(pg, {"p.d.t": state})

    assert await read_table_state(pg, "p.d.t") == state


async def test_published_state_changes_without_overwriting_unpublished_state(
    dbos_conn: AsyncConnection,
) -> None:
    pg = Postgres(connection=dbos_conn)
    published, unpublished = "p.d.published", "p.d.unpublished"
    await write_table_states(
        pg,
        {
            published: TableState(strategy=Strategy.FULL, signature="old"),
            unpublished: TableState(strategy=Strategy.FULL, signature="untouched"),
        },
    )
    config = SyncConfig(
        schemas={
            "d": SchemaConfig(
                tables=[FullTable(name=published), FullTable(name=unpublished)]
            )
        }
    )
    plan = SyncPlan(
        schema_name="d",
        signatures={published: "new", unpublished: "must-not-write"},
        paths={published: ["published.parquet"], unpublished: ["unpublished.parquet"]},
    )

    await write_table_states(
        pg,
        build_table_states(
            PublicationResult(plan=plan, published_tables={published}), config
        ),
    )

    assert await read_table_signature(pg, published) == "new"
    assert await read_table_signature(pg, unpublished) == "untouched"
