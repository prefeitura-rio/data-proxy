import re
from typing import Final

import duckdb
import psycopg
import pytest
from psycopg.sql import SQL, Identifier

from sync.models import (
    Strategy,
    TableState,
)
from sync.settings import settings
from tests.constants import (
    ROUTED_TABLE,
)
from tests.fixtures.types import Postgres
from tests.helpers.core import scalar, set_request_headers, set_setting
from tests.helpers.routing import (
    act_as_token,
    call_table_function,
    grant_everything,
    grant_unit,
    insert_access_policy,
    install_table_function,
)
from tests.helpers.state import partitioned, put_state

FULL: Final = TableState(strategy=Strategy.FULL, signature="s")


@pytest.mark.postgres
class TestTableFunction:
    """The function of a table, with the checks of the token and the access policy."""

    async def test_view_function_stops_a_denied_user_before_any_source_and_sets_no_headers(
        self, table_function: Postgres
    ) -> None:
        """Stops a denied user before any source and sets no headers."""
        await install_table_function(
            table_function, has_rls=True, fallbacks=["bigquery"]
        )
        await put_state(table_function, ROUTED_TABLE, partitioned(23, 25))
        await set_setting(table_function, "app.claim_sub", "nobody")

        rows, headers = await call_table_function(table_function)

        assert rows == []
        assert headers == {}

    @pytest.mark.parametrize(
        ("role", "schemas", "outcome"),
        [
            pytest.param("dp_api", None, "rows", id="api-role"),
            pytest.param("dp_console", None, "rows", id="console-role-inherits-api"),
            pytest.param("dp_admin", None, "rows", id="admin-role-inherits-api"),
            pytest.param("dp_policy", None, "refused", id="policy-role-lacks-read-api"),
            pytest.param("dp_ghost", None, "refused", id="role-the-file-does-not-know"),
            pytest.param("", None, "refused", id="no-role"),
            pytest.param("dp_api", "elsewhere", "empty", id="schema-outside-the-claim"),
            pytest.param("dp_api", "", "empty", id="empty-schemas-claim"),
        ],
    )
    async def test_view_function_needs_read_api_and_the_schema_in_the_claim(
        self, table_function: Postgres, role: str, schemas: str | None, outcome: str
    ) -> None:
        """A role without read_api is refused, a schema outside the claim returns nothing, and the others read."""
        await install_table_function(table_function, has_rls=False, fallbacks=[])
        await put_state(table_function, ROUTED_TABLE, FULL)
        await grant_everything(table_function)

        if outcome == "refused":
            with pytest.raises(psycopg.Error) as error:
                await call_table_function(table_function, role, schemas)
            assert error.value.sqlstate == "42501"
            return

        rows, _ = await call_table_function(table_function, role, schemas)

        assert rows == ([("ducklake", "", "7")] if outcome == "rows" else [])

    @pytest.mark.parametrize(
        ("claim", "workflow", "partition", "expected"),
        [
            pytest.param("s1", "w1", None, True, id="scope-row-in-the-claim"),
            pytest.param("s2", "w1", None, False, id="scope-row-outside-the-claim"),
            pytest.param("s2", "w9", "s2", True, id="partition-key-in-the-claim"),
            pytest.param("s1", "w9", None, False, id="no-row-and-no-partition"),
            pytest.param("s1", "w9", "s2", False, id="partition-key-outside-the-claim"),
            pytest.param("", "w1", None, False, id="empty-claim"),
        ],
    )
    async def test_sees_a_workflow_by_its_partition_or_by_the_schemas_of_its_scope(
        self,
        postgres: Postgres,
        claim: str,
        workflow: str,
        partition: str | None,
        expected: bool,
    ) -> None:
        """A token sees a workflow when its queue partition or one of its recorded schemas is in the claim."""
        await postgres.connection.execute(
            SQL(
                "INSERT INTO {}.scope (workflow_id, run_id, schema_name) VALUES ('w1', 'r1', 'default__s1')"
            ).format(Identifier(settings.DBOS_APP_SCHEMA))
        )
        await act_as_token(postgres, "dp_console", claim)

        assert (
            await scalar(
                postgres,
                SQL("SELECT {}.sees(%s, %s)")
                .format(Identifier(settings.DBOS_APP_SCHEMA))
                .as_string(),
                workflow,
                None if partition is None else f"default__{partition}",
            )
            is expected
        )

    @pytest.mark.parametrize(
        ("state", "fallbacks", "pinned", "sources", "label", "snapshot"),
        [
            pytest.param(
                FULL, ["bigquery"], None, ["ducklake"], "ducklake", "7", id="full-table"
            ),
            pytest.param(
                None,
                ["bigquery"],
                None,
                ["bigquery"],
                "bigquery",
                None,
                id="unpublished",
            ),
            pytest.param(
                partitioned(23, 25),
                ["bigquery"],
                None,
                ["bigquery", "ducklake"],
                "ducklake+bigquery",
                "7",
                id="partitioned-with-fallback",
            ),
            pytest.param(
                partitioned(23, 25),
                [],
                None,
                ["ducklake"],
                "ducklake",
                "7",
                id="fallback-disabled",
            ),
            pytest.param(
                partitioned(23, 25),
                ["bigquery"],
                "5",
                ["ducklake"],
                "ducklake",
                "5",
                id="pinned-version",
            ),
        ],
    )
    async def test_view_function_calls_only_the_planned_helpers(
        self,
        table_function: Postgres,
        state: TableState | None,
        fallbacks: list[str],
        pinned: str | None,
        sources: list[str],
        label: str,
        snapshot: str | None,
    ) -> None:
        """Calls only the planned helpers."""
        await install_table_function(table_function, has_rls=True, fallbacks=fallbacks)
        await put_state(table_function, ROUTED_TABLE, state)
        await grant_unit(table_function, "u")
        if pinned is not None:
            await set_request_headers(table_function, {"x-ducklake-snapshot": pinned})

        rows, headers = await call_table_function(table_function)

        assert [row[0] for row in rows] == sources
        assert headers.get("X-Source") == label
        assert headers.get("X-DuckLake-Snapshot") == snapshot

    async def test_view_function_passes_the_rls_predicate_and_the_bigquery_coverage(
        self, table_function: Postgres
    ) -> None:
        """Passes the rls predicate and the bigquery coverage."""
        await install_table_function(
            table_function, has_rls=True, fallbacks=["bigquery"]
        )
        await put_state(table_function, ROUTED_TABLE, partitioned(23, 25))
        await grant_unit(table_function, "u")

        rows, _ = await call_table_function(table_function)

        assert rows == [
            ("bigquery", RLS_WHERE, f"NOT ({TWO_DAYS})"),
            ("ducklake", RLS_WHERE, "7"),
        ]

    async def test_view_function_passes_the_grants_as_a_list_without_a_fallback(
        self, table_function: Postgres
    ) -> None:
        """DuckDB alone reads the predicate of a table without a fallback, so it gets the list form."""
        await install_table_function(table_function, has_rls=True, fallbacks=[])
        await put_state(table_function, ROUTED_TABLE, FULL)
        await grant_unit(table_function, "u")
        await insert_access_policy(table_function, "u", "unit", "u2")

        rows, _ = await call_table_function(table_function)

        assert len(rows) == 1
        source, where_value, snapshot = rows[0]
        where = str(where_value)
        assert (source, snapshot) == ("ducklake", "7")
        assert (
            re.fullmatch(
                r"WHERE \(CAST\(unit_id AS VARCHAR\) IN \(SELECT unnest\(\['u[12]','u[12]'\]\)\)\)",
                where,
            )
            is not None
        )
        assert {"'u1'", "'u2'"} <= set(
            where.split("[")[1].split("]", maxsplit=1)[0].split(",")
        )

    @pytest.mark.parametrize(
        ("fallbacks", "pattern"),
        [
            pytest.param(
                [],
                r"WHERE \(list_has_any\(unit_id, \['u[12]','u[12]'\]\)\)",
                id="without-fallback",
            ),
            pytest.param(
                ["bigquery"],
                r"WHERE \(list_has_any\(unit_id, \['u[12]','u[12]'\]\)\)",
                id="with-fallback",
            ),
        ],
    )
    async def test_view_function_matches_a_list_column_with_list_has_any(
        self, table_function: Postgres, fallbacks: list[str], pattern: str
    ) -> None:
        """A list column cannot take IN, so a row shows when one of its values has a grant."""
        await install_table_function(
            table_function, has_rls=True, fallbacks=fallbacks, rls_type="VARCHAR[]"
        )
        await put_state(table_function, ROUTED_TABLE, FULL)
        await grant_unit(table_function, "u")
        await insert_access_policy(table_function, "u", "unit", "u2")

        rows, _ = await call_table_function(table_function)

        assert re.fullmatch(pattern, str(rows[-1][1])) is not None

    @pytest.mark.parametrize(
        ("grants", "expected"),
        [
            pytest.param([("unit", "SMAS")], [1], id="one-value-of-the-list"),
            pytest.param([("unit", "SMAS"), ("unit", "SME")], [1, 2], id="two-grants"),
            pytest.param([("unit", "SMT")], [], id="no-value-matches"),
            pytest.param([("*", "*")], [1, 2, 3, 4], id="wildcard-grant"),
        ],
    )
    @pytest.mark.parametrize("fallbacks", [[], ["bigquery"]], ids=["dl", "fallback"])
    async def test_view_function_predicate_of_a_list_column_filters_rows_in_duckdb(
        self,
        table_function: Postgres,
        fallbacks: list[str],
        grants: list[tuple[str, str]],
        expected: list[int],
    ) -> None:
        """DuckDB runs the predicate on both paths. A row with an empty or NULL list stays hidden."""
        await install_table_function(
            table_function, has_rls=True, fallbacks=fallbacks, rls_type="VARCHAR[]"
        )
        await put_state(table_function, ROUTED_TABLE, FULL)
        await set_setting(table_function, "app.claim_sub", "u")
        for unit_type, unit_id in grants:
            await insert_access_policy(table_function, "u", unit_type, unit_id)

        rows, _ = await call_table_function(table_function)
        where = str(rows[-1][1]).replace("unit_id", "area")

        duck = duckdb.connect()
        duck.execute("CREATE TABLE t(id INT, area VARCHAR[])")
        duck.execute(
            "INSERT INTO t VALUES (1, ['SMAS','SMS']), (2, ['SME']), (3, []), (4, NULL)"
        )
        found = [
            row[0]
            for row in duck.execute(f"SELECT id FROM t {where} ORDER BY id").fetchall()
        ]

        assert found == expected

    @pytest.mark.parametrize(
        ("rules", "grants", "expected"),
        [
            pytest.param(
                [("a", "ta", None), ("b", "tb", None)],
                [("ta", "x")],
                [1, 2],
                id="alone-rules-join-with-or",
            ),
            pytest.param(
                [("a", "ta", 1), ("b", "tb", 1)],
                [("ta", "x"), ("tb", "y")],
                [1],
                id="group-needs-both-columns",
            ),
            pytest.param(
                [("a", "ta", 1), ("b", "tb", 1)],
                [("ta", "x")],
                [],
                id="group-without-one-grant-drops-out",
            ),
            pytest.param(
                [("a", "ta", 1), ("b", "tb", 1), ("c", "tc", 2)],
                [("ta", "x"), ("tc", "z")],
                [3],
                id="a-dropped-group-leaves-the-other-group",
            ),
            pytest.param(
                [("a", "ta", 1), ("b", "tb", 1), ("c", "tc", 2)],
                [("ta", "x"), ("tb", "y"), ("tc", "z")],
                [1, 3],
                id="two-groups-join-with-or",
            ),
            pytest.param(
                [("a", "ta", 1), ("b", "tb", 1), ("c", "tc", None)],
                [("tc", "z")],
                [3],
                id="a-plain-rule-beside-a-dropped-group",
            ),
            pytest.param(
                [("a", "ta", 1), ("b", "tb", 1)],
                [("*", "*")],
                [1, 2, 3],
                id="wildcard-grant-reads-everything",
            ),
            pytest.param(
                [("a", "ta", 1), ("b", "tb", 1)],
                [],
                [],
                id="no-grant-reads-nothing",
            ),
            pytest.param(
                [("a", "ta", 1), ("b", "ta", 1)],
                [("ta", "x")],
                [],
                id="same-unit-type-in-a-group-needs-both-columns-to-hold-a-grant",
            ),
            pytest.param(
                [("a", "ta", 1), ("c", "ta", 1)],
                [("ta", "q"), ("ta", "x")],
                [1, 2],
                id="same-unit-type-in-a-group-matches-any-granted-value-in-each-column",
            ),
        ],
    )
    async def test_view_function_combines_grouped_rules_with_and_inside_a_group(
        self,
        table_function: Postgres,
        rules: list[tuple[str, str, int | None]],
        grants: list[tuple[str, str]],
        expected: list[int],
    ) -> None:
        """A group needs a grant for every rule in it, and groups are alternatives. A group with a missing grant never widens the filter."""
        mappings: list[dict[str, str]] = [
            {
                "column": column,
                "unit_type": unit_type,
                "duckdb_type": "VARCHAR",
                "group": "" if group is None else str(group),
            }
            for column, unit_type, group in rules
        ]
        await install_table_function(
            table_function, has_rls=True, fallbacks=[], rules=mappings
        )
        await put_state(table_function, ROUTED_TABLE, FULL)
        await set_setting(table_function, "app.claim_sub", "u")
        for unit_type, unit_id in grants:
            await insert_access_policy(table_function, "u", unit_type, unit_id)

        rows, _ = await call_table_function(table_function)

        found: list[int] = []

        if len(rows) > 0:
            duck = duckdb.connect()
            duck.execute("CREATE TABLE t(id INT, a VARCHAR, b VARCHAR, c VARCHAR)")
            duck.execute(
                "INSERT INTO t VALUES (1, 'x', 'y', 'q'), (2, 'x', 'n', 'q'), (3, 'n', 'n', 'z')"
            )
            found = [
                row[0]
                for row in duck.execute(
                    f"SELECT id FROM t {rows[-1][1]} ORDER BY id"
                ).fetchall()
            ]

        assert found == expected

    async def test_view_function_passes_an_empty_predicate_to_the_wildcard_schema_claim(
        self, table_function: Postgres
    ) -> None:
        """A token for every schema reads every row, with no grant in the access policy."""
        await install_table_function(table_function, has_rls=True, fallbacks=[])
        await put_state(table_function, ROUTED_TABLE, FULL)

        rows, _ = await call_table_function(table_function, schemas="*")

        assert rows == [("ducklake", "", "7")]

    async def test_view_function_passes_an_empty_predicate_to_the_schema_wildcard_claim(
        self, table_function: Postgres
    ) -> None:
        """A token with schema:* reads every row of that schema, with no grant in the access policy."""
        await install_table_function(table_function, has_rls=True, fallbacks=[])
        await put_state(table_function, ROUTED_TABLE, FULL)

        rows, _ = await call_table_function(
            table_function, schemas=f"{table_function.namespace.schema}:*"
        )

        assert rows == [("ducklake", "", "7")]

    async def test_view_function_returns_no_row_for_the_schema_wildcard_of_another_schema(
        self, table_function: Postgres
    ) -> None:
        """A token with other:* reaches neither the rows nor the schema of this table."""
        await install_table_function(table_function, has_rls=True, fallbacks=[])
        await put_state(table_function, ROUTED_TABLE, FULL)
        await grant_unit(table_function, "u")

        rows, _ = await call_table_function(table_function, schemas="other:*")

        assert rows == []

    async def test_view_function_passes_an_empty_predicate_to_a_subject_with_the_wildcard_grant(
        self, table_function: Postgres
    ) -> None:
        """A subject with the grant (*, *) reads every row of the schema, with no unit grant."""
        await install_table_function(table_function, has_rls=True, fallbacks=[])
        await put_state(table_function, ROUTED_TABLE, FULL)
        await set_setting(table_function, "app.claim_sub", "u")
        await insert_access_policy(table_function, "u", "*", "*")

        rows, _ = await call_table_function(table_function)

        assert rows == [("ducklake", "", "7")]

    @pytest.mark.parametrize(
        ("subject", "unit_type", "unit_id"),
        [
            pytest.param("other", "*", "*", id="grant-of-another-subject"),
            pytest.param("u", "*", "u1", id="wildcard-type-only"),
        ],
    )
    async def test_view_function_returns_no_row_for_a_partial_wildcard_grant(
        self, table_function: Postgres, subject: str, unit_type: str, unit_id: str
    ) -> None:
        """Only the grant (*, *) of the subject itself lifts the row filter."""
        await install_table_function(table_function, has_rls=True, fallbacks=[])
        await put_state(table_function, ROUTED_TABLE, FULL)
        await set_setting(table_function, "app.claim_sub", "u")
        await insert_access_policy(table_function, subject, unit_type, unit_id)

        rows, _ = await call_table_function(table_function)

        assert rows == []

    async def test_view_function_returns_no_row_without_a_grant_or_the_wildcard(
        self, table_function: Postgres
    ) -> None:
        """A token for one schema still needs a grant for the rows of a table with row rules."""
        await install_table_function(table_function, has_rls=True, fallbacks=[])
        await put_state(table_function, ROUTED_TABLE, FULL)

        rows, _ = await call_table_function(table_function)

        assert rows == []

    @pytest.mark.parametrize(
        ("subject", "grants", "schemas", "reads"),
        [
            pytest.param("u", [], None, False, id="schema-claim-and-no-grant"),
            pytest.param("u", [("unit", "u1")], None, False, id="unit-grant-only"),
            pytest.param("u", [("*", "u1")], None, False, id="wildcard-type-only"),
            pytest.param("u", [("*", "*")], None, True, id="wildcard-grant"),
            pytest.param("u", [], "*", True, id="every-schema-claim"),
            pytest.param("u", [], "SCHEMA:*", True, id="schema-wildcard-claim"),
            pytest.param("u", [], "other:*", False, id="wildcard-of-another-schema"),
            pytest.param("u", [], "", False, id="empty-schemas-claim"),
        ],
    )
    async def test_view_function_denies_a_table_without_row_rules_by_default(
        self,
        table_function: Postgres,
        subject: str,
        grants: list[tuple[str, str]],
        schemas: str | None,
        reads: bool,
    ) -> None:
        """A table with no row rules returns a row only to a wildcard claim or to the grant (*, *)."""
        await install_table_function(table_function, has_rls=False, fallbacks=[])
        await put_state(table_function, ROUTED_TABLE, FULL)
        await set_setting(table_function, "app.claim_sub", subject)
        for unit_type, unit_id in grants:
            await insert_access_policy(table_function, subject, unit_type, unit_id)
        claim = (
            None
            if schemas is None
            else schemas.replace("SCHEMA", table_function.namespace.schema)
        )

        rows, _ = await call_table_function(table_function, schemas=claim)

        assert rows == ([("ducklake", "", "7")] if reads else [])

    async def test_view_function_denies_a_table_without_row_rules_to_the_wildcard_grant_of_another_subject(
        self, table_function: Postgres
    ) -> None:
        """Only the grant (*, *) of the subject itself lifts the denial."""
        await install_table_function(table_function, has_rls=False, fallbacks=[])
        await put_state(table_function, ROUTED_TABLE, FULL)
        await set_setting(table_function, "app.claim_sub", "u")
        await insert_access_policy(table_function, "other", "*", "*")

        rows, _ = await call_table_function(table_function)

        assert rows == []

    async def test_view_function_an_empty_ducklake_result_never_calls_bigquery(
        self, table_function: Postgres
    ) -> None:
        """An empty ducklake result never calls bigquery."""
        await install_table_function(
            table_function, has_rls=True, fallbacks=["bigquery"]
        )
        await put_state(table_function, ROUTED_TABLE, FULL)
        await grant_unit(table_function, "u")
        await set_setting(table_function, "test.dl_empty", "on")

        rows, headers = await call_table_function(table_function)

        assert rows == []
        assert headers["X-Source"] == "ducklake"


TWO_DAYS: Final = (
    "(\"date\" >= '2026-09-23' AND \"date\" < '2026-09-24')"
    " OR (\"date\" >= '2026-09-25' AND \"date\" < '2026-09-26')"
)


RLS_WHERE: Final = "WHERE (unit_id IN ('u1'))"

pytestmark = pytest.mark.postgres
