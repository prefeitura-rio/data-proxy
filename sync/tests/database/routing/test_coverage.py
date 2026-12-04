from typing import Final

import psycopg
import pytest
from psycopg.sql import SQL, Identifier

from sync.conditions import selection_condition
from sync.models import (
    FullTable,
    PublicationResult,
    SchemaConfig,
    Strategy,
    SyncConfig,
    SyncPlan,
    TableState,
)
from sync.settings import settings
from sync.sources.partitions import (
    RangeSelection,
    RemainderSelection,
    TimeRangeSelection,
)
from sync.state import (
    build_table_states,
    delete_removed_state,
    emit_error,
    write_table_states,
)
from tests.constants import (
    ROUTED_TABLE,
)
from tests.fixtures.types import Postgres
from tests.helpers.core import scalar, set_request_headers
from tests.helpers.state import partitioned, put_state

FULL: Final = TableState(strategy=Strategy.FULL, signature="s")


TWO_DAYS: Final = (
    "(\"date\" >= '2026-09-23' AND \"date\" < '2026-09-24')"
    " OR (\"date\" >= '2026-09-25' AND \"date\" < '2026-09-26')"
)


RLS_WHERE: Final = "WHERE (unit_id IN ('u1'))"


@pytest.mark.postgres
class TestRoutingCoverage:
    """The routing functions that read the snapshot and the coverage of a table."""

    @pytest.mark.parametrize(
        ("headers", "expected"),
        [
            pytest.param(None, None, id="no-header-setting"),
            pytest.param({}, None, id="no-headers"),
            pytest.param({"x-ducklake-snapshot": "42"}, 42, id="numeric"),
            pytest.param({"X-DuckLake-Snapshot": "42"}, 42, id="mixed-case-name"),
        ],
    )
    async def test_requested_snapshot_reads_the_pinned_version(
        self, routing: Postgres, headers: dict[str, str] | None, expected: int | None
    ) -> None:
        """Reads the pinned version."""
        if headers is not None:
            await set_request_headers(routing, headers)

        assert (
            await scalar(routing, "SELECT data_proxy.requested_snapshot()") == expected
        )

    @pytest.mark.parametrize("value", ["abc", "-1", "1.5", "", "1" * 19])
    async def test_requested_snapshot_rejects_a_version_that_is_not_a_whole_number(
        self, routing: Postgres, value: str
    ) -> None:
        """Rejects a version that is not a whole number."""
        await set_request_headers(routing, {"x-ducklake-snapshot": value})

        with pytest.raises(psycopg.Error) as error:
            await routing.connection.execute("SELECT data_proxy.requested_snapshot()")

        assert error.value.sqlstate == "PT400"

    @pytest.mark.parametrize(
        "selection",
        [
            pytest.param(
                TimeRangeSelection(
                    column="date", lower="2026-09-01", upper="2026-09-02"
                ),
                id="time-range",
            ),
            pytest.param(
                RangeSelection(partition_id="10", column="id", lower=10, upper=20),
                id="integer-range",
            ),
            pytest.param(
                RemainderSelection(column="id", start=0, end=100),
                id="remainder",
            ),
        ],
    )
    async def test_selection_condition_renders_the_same_predicate_as_python(
        self,
        routing: Postgres,
        selection: TimeRangeSelection | RangeSelection | RemainderSelection,
    ) -> None:
        """Renders the same predicate as python."""
        rendered = await scalar(
            routing,
            "SELECT data_proxy.selection_condition(%s::jsonb)",
            selection.model_dump_json(),
        )

        assert rendered == selection_condition(selection).as_string(None)

    @pytest.mark.parametrize(
        ("state", "ducklake", "fallback"),
        [
            pytest.param(None, None, "TRUE", id="table-not-in-state"),
            pytest.param(FULL, "TRUE", None, id="full-table"),
            pytest.param(
                partitioned(23, 25),
                TWO_DAYS,
                f"NOT ({TWO_DAYS})",
                id="partitions-with-gap",
            ),
            pytest.param(partitioned(), "FALSE", "NOT (FALSE)", id="no-partitions"),
        ],
    )
    async def test_covered_by_splits_the_table_between_the_sources(
        self,
        routing: Postgres,
        state: TableState | None,
        ducklake: str | None,
        fallback: str | None,
    ) -> None:
        """Splits the table between the sources."""
        await put_state(routing, ROUTED_TABLE, state)

        covered_by_dl = await scalar(
            routing, "SELECT data_proxy.covered_by_dl(%s)", ROUTED_TABLE
        )
        covered_by_fallback = await scalar(
            routing, "SELECT data_proxy.covered_by_fallback(%s)", ROUTED_TABLE
        )

        assert covered_by_dl == ducklake
        assert covered_by_fallback == fallback

    async def test_delete_removed_state_keeps_only_the_listed_tables(
        self, routing: Postgres
    ) -> None:
        """The state and the errors of an unlisted table go, and those of a listed table stay."""
        for table in ("p.d.kept", "p.d.gone"):
            await put_state(routing, table, FULL)
            await emit_error(routing.backend, "table_blocked", table=table)

        await delete_removed_state(routing.backend, {"p.d.kept"})

        app = Identifier(settings.DBOS_APP_SCHEMA)
        states = await routing.connection.execute(
            SQL("SELECT table_name FROM {}.state").format(app)
        )
        errors = await routing.connection.execute(
            SQL("SELECT fields ->> 'table' FROM {}.errors").format(app)
        )
        assert await states.fetchall() == [("p.d.kept",)]
        assert await errors.fetchall() == [("p.d.kept",)]

    async def test_covered_by_reads_state_built_for_a_published_table(
        self, routing: Postgres
    ) -> None:
        """Route a published table from the same key used by the sync writer."""
        config = SyncConfig(
            schemas={"app": SchemaConfig(tables=[FullTable(name=ROUTED_TABLE)])}
        )
        result = PublicationResult(
            plan=SyncPlan(
                schema_name="app",
                signatures={ROUTED_TABLE: "signature"},
                paths={ROUTED_TABLE: ["s3://bucket/routed.parquet"]},
            ),
            published_tables={ROUTED_TABLE},
        )
        await write_table_states(routing.backend, build_table_states(result, config))

        assert (
            await scalar(
                routing,
                "SELECT data_proxy.covered_by_dl(%s)",
                ROUTED_TABLE,
            )
            == "TRUE"
        )


pytestmark = pytest.mark.postgres
