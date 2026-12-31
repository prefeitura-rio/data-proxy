from psycopg import AsyncConnection
from psycopg.sql import SQL, Identifier

from sync.models import (
    FullTable,
    ProjectConfig,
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
    delete_removed_state,
    emit_error,
    read_table_signature,
    read_table_state,
    write_table_states,
)
from tests.constants import FULL
from tests.fixtures.types import Postgres as PostgresFixture
from tests.helpers.state import partition, put_state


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
            "SELECT reason, fields FROM syncs.error_log WHERE fields ->> 'table' = %s",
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
        projects={
            "default": ProjectConfig(
                schemas={
                    "d": SchemaConfig(
                        connection="test",
                        tables=[FullTable(name=published), FullTable(name=unpublished)],
                    )
                }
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


async def test_delete_removed_state_keeps_only_the_listed_tables(
    postgres: PostgresFixture,
) -> None:
    """The state and the errors of an unlisted table go, and those of a listed table stay."""
    for table in ("p.d.kept", "p.d.gone"):
        await put_state(postgres, table, FULL)
        await emit_error(postgres.backend, "table_blocked", table=table)

    await delete_removed_state(postgres.backend, {"p.d.kept"})

    app = Identifier("data_proxy")
    states = await postgres.connection.execute(
        SQL("SELECT table_name FROM {}.state").format(app)
    )
    errors = await postgres.connection.execute(
        SQL("SELECT fields ->> 'table' FROM syncs.error_log")
    )
    assert await states.fetchall() == [("p.d.kept",)]
    assert await errors.fetchall() == [("p.d.kept",)]
