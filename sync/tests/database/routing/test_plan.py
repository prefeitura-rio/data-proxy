import json
from typing import Final

import psycopg
import pytest
from psycopg.sql import Identifier

from sync.models import (
    Strategy,
    TableState,
)
from sync.settings import settings
from tests.constants import (
    ROUTED_TABLE,
)
from tests.fixtures.types import Postgres
from tests.helpers.core import fetch_all, scalar
from tests.helpers.state import partitioned, put_state

FULL: Final = TableState(strategy=Strategy.FULL, signature="s")

TWO_DAYS: Final = (
    "(\"date\" >= '2026-09-23' AND \"date\" < '2026-09-24')"
    " OR (\"date\" >= '2026-09-25' AND \"date\" < '2026-09-26')"
)


@pytest.mark.postgres
class TestRoutingPlan:
    """The routing functions that plan the sources of a request and set its response headers."""

    @pytest.mark.parametrize(
        (
            "state",
            "fallbacks",
            "pinned",
            "expected",
        ),
        [
            pytest.param(
                partitioned(23),
                ["bigquery"],
                True,
                [("ducklake", True, None)],
                id="pinned-version",
            ),
            pytest.param(
                None,
                ["bigquery"],
                True,
                [("ducklake", True, None)],
                id="pinned-beats-unpublished",
            ),
            pytest.param(
                None,
                ["bigquery"],
                False,
                [("ducklake", False, None), ("bigquery", True, "TRUE")],
                id="unpublished-with-fallback",
            ),
            pytest.param(
                FULL,
                ["bigquery"],
                False,
                [("ducklake", True, None), ("bigquery", False, "FALSE")],
                id="full-table-local",
            ),
            pytest.param(
                FULL,
                [],
                False,
                [("ducklake", True, None)],
                id="full-table-no-fallback",
            ),
            pytest.param(
                partitioned(23, 25),
                ["bigquery"],
                False,
                [("ducklake", True, None), ("bigquery", True, f"NOT ({TWO_DAYS})")],
                id="partitioned-with-fallback",
            ),
            pytest.param(
                partitioned(23, 25),
                [],
                False,
                [("ducklake", True, None)],
                id="partitioned-no-fallback",
            ),
        ],
    )
    async def test_plan_sources_applies_the_first_matching_rule(
        self,
        routing: Postgres,
        state: TableState | None,
        fallbacks: list[str],
        pinned: bool,
        expected: list[tuple[str, bool, str | None]],
    ) -> None:
        """Applies the first matching rule."""
        await put_state(routing, ROUTED_TABLE, state)

        rows = await fetch_all(
            routing,
            "postgres/select_plan_sources",
            mapping={"app_schema": Identifier(settings.DBOS_APP_SCHEMA)},
            params={
                "table_name": ROUTED_TABLE,
                "fallbacks": fallbacks,
                "pinned": pinned,
            },
        )

        assert rows == expected

    async def test_plan_sources_rejects_an_unpublished_table_that_has_no_fallback(
        self, routing: Postgres
    ) -> None:
        """Rejects an unpublished table that has no fallback."""
        await put_state(routing, ROUTED_TABLE, None)

        with pytest.raises(psycopg.Error) as error:
            await fetch_all(
                routing,
                "postgres/select_plan_sources",
                mapping={"app_schema": Identifier(settings.DBOS_APP_SCHEMA)},
                params={
                    "table_name": ROUTED_TABLE,
                    "fallbacks": [],
                    "pinned": False,
                },
            )

        assert error.value.sqlstate == "PT404"

    @pytest.mark.parametrize(
        ("sources", "expected"),
        [
            pytest.param(["ducklake"], "ducklake", id="ducklake"),
            pytest.param(["bigquery"], "bigquery", id="bigquery"),
            pytest.param(["ducklake", "bigquery"], "ducklake+bigquery", id="both"),
            pytest.param([], None, id="none"),
        ],
    )
    async def test_source_label_names_the_sources_queried(
        self,
        routing: Postgres,
        sources: list[str],
        expected: str | None,
    ) -> None:
        """Names the sources queried."""
        label = await scalar(
            routing,
            "SELECT data_proxy.source_label(%s)",
            sources,
        )

        assert label == expected

    @pytest.mark.parametrize(
        ("where", "condition", "expected"),
        [
            pytest.param("", None, "", id="nothing-to-add"),
            pytest.param("WHERE (a)", "TRUE", "WHERE (a)", id="true-condition"),
            pytest.param("", "NOT (b)", "WHERE (NOT (b))", id="no-where-yet"),
            pytest.param(
                "WHERE (a OR c)",
                "NOT (b)",
                "WHERE (a OR c) AND (NOT (b))",
                id="existing-where",
            ),
        ],
    )
    async def test_and_where_adds_a_condition_to_the_where_clause(
        self, routing: Postgres, where: str, condition: str | None, expected: str
    ) -> None:
        """Adds a condition to the where clause."""
        combined = await scalar(
            routing, "SELECT data_proxy.and_where(%s, %s)", where, condition
        )

        assert combined == expected

    @pytest.mark.parametrize(
        ("label", "snapshot", "expected"),
        [
            pytest.param(
                "ducklake",
                7,
                [{"X-Source": "ducklake"}, {"X-DuckLake-Snapshot": "7"}],
                id="source-and-snapshot",
            ),
            pytest.param(
                "bigquery", None, [{"X-Source": "bigquery"}], id="source-only"
            ),
            pytest.param(None, None, [], id="no-headers"),
        ],
    )
    async def test_set_response_headers_sets_the_postgrest_response_headers(
        self,
        routing: Postgres,
        label: str | None,
        snapshot: int | None,
        expected: list[dict[str, str]],
    ) -> None:
        await routing.connection.execute(
            "SELECT data_proxy.set_response_headers(%s, %s)", (label, snapshot)
        )

        raw = await scalar(routing, "SELECT current_setting('response.headers', true)")
        assert json.loads(str(raw)) == expected


pytestmark = pytest.mark.postgres
