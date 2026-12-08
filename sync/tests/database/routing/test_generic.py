import json
import re
import time
from pathlib import Path
from typing import Final

import duckdb
import psycopg.errors
import pytest
from psycopg.types.json import Jsonb

from sync.views.mappings import rls_mappings_json, scope_path
from sync.views.stages import SCHEMA_FUNCTIONS
from tests.constants import FULL, ROUTED_TABLE
from tests.fixtures.types import Postgres
from tests.helpers.core import fetch_all, scalar, set_setting
from tests.helpers.routing import (
    act_as_token,
    aggregate,
    call_aggregate_function,
    grant_everything,
    grant_unit,
    insert_access_policy,
    install_aggregate_function,
    install_schema_rpc,
    install_view_over_stub,
    total,
)
from tests.helpers.state import put_state


async def call(pg: Postgres, sql: str, *params: object) -> object:
    """Call a wrapper as the token of the test and give its JSON as Python."""
    cursor = await pg.connection.execute(sql.encode(), params)
    row = await cursor.fetchone()
    assert row is not None
    return None if row[0] is None else json.loads(str(row[0]))


@pytest.fixture
async def served(aggregate_function: Postgres) -> Postgres:
    """Install the wrappers and the row of meta for the stub table, with the grant that reads every row."""
    await install_aggregate_function(aggregate_function, has_rls=False, fallbacks=[])
    await put_state(aggregate_function, ROUTED_TABLE, FULL)
    await grant_everything(aggregate_function)
    await act_as_token(
        aggregate_function, "dp_admin", aggregate_function.namespace.schema
    )
    return aggregate_function


@pytest.fixture
async def ruled(aggregate_function: Postgres) -> Postgres:
    """Install the wrappers for a table with a row rule on unit_id."""
    await install_aggregate_function(aggregate_function, has_rls=True, fallbacks=[])
    await put_state(aggregate_function, ROUTED_TABLE, FULL)
    await act_as_token(
        aggregate_function, "dp_admin", aggregate_function.namespace.schema
    )
    return aggregate_function


class TestTheTableArgument:
    """Every function refuses a table that the token cannot use, with one error that tells nothing."""

    @pytest.mark.parametrize(
        "table",
        [
            pytest.param("nothing", id="unknown-table"),
            pytest.param("T", id="name-in-another-case"),
            pytest.param("t; DROP TABLE x;--", id="statement-in-the-name"),
            pytest.param('t"', id="quote-in-the-name"),
            pytest.param("", id="empty-name"),
            pytest.param("t' OR '1'='1", id="literal-in-the-name"),
        ],
    )
    @pytest.mark.parametrize(
        "sql",
        [
            pytest.param("agg(%s)", id="agg"),
            pytest.param("hll(%s, 'qty', NULL, 12)", id="hll"),
            pytest.param("changes(%s, 1, 2)", id="changes"),
        ],
    )
    async def test_refuses_a_table_that_table_meta_does_not_list(
        self, served: Postgres, sql: str, table: str
    ) -> None:
        """The answer is the refusal of an unknown table, and no statement of the name runs."""
        schema = served.namespace.schema

        query = (
            "data_proxy." + sql.replace("(", f"('{schema}', ", 1)
            if sql.startswith(("agg(", "hll("))
            else f"{schema}.{sql}"
        )
        with pytest.raises(psycopg.errors.InsufficientPrivilege) as error:
            await served.connection.execute(f"SELECT * FROM {query}".encode(), (table,))

        assert "no access to this table" in str(error.value)

    async def test_refuses_a_table_of_another_schema_with_the_same_refusal(
        self, served: Postgres
    ) -> None:
        """A token whose claim lacks the schema gets the answer of an unknown table, so it cannot tell the two apart."""
        schema = served.namespace.schema
        await act_as_token(served, "dp_api", "other")

        with pytest.raises(psycopg.errors.InsufficientPrivilege) as error:
            await served.connection.execute(
                f"SELECT data_proxy.agg('{schema}', 't')".encode()
            )

        assert "no access to this table" in str(error.value)

    @pytest.mark.parametrize(
        ("sql", "role"),
        [
            pytest.param("agg('t')", "dp_policy", id="agg-needs-read_api"),
            pytest.param(
                "hll('t', 'qty', NULL, 12)", "dp_policy", id="hll-needs-read_api"
            ),
            pytest.param(
                "changes('t', 1, 2)", "dp_api", id="changes-needs-read_ducklake"
            ),
        ],
    )
    async def test_refuses_a_role_without_the_permission(
        self, served: Postgres, sql: str, role: str
    ) -> None:
        """Each function checks its own permission before it reads the table."""
        schema = served.namespace.schema
        await act_as_token(served, role, schema)

        with pytest.raises(psycopg.errors.InsufficientPrivilege) as error:
            query = (
                "data_proxy." + sql.replace("(", f"('{schema}', ", 1)
                if sql.startswith(("agg(", "hll("))
                else f"{schema}.{sql}"
            )
            await served.connection.execute(f"SELECT * FROM {query}".encode())

        assert "permission" in str(error.value)


class TestTheHllFunction:
    """The estimate of the distinct values of a column."""

    @pytest.mark.parametrize(
        "column",
        [
            pytest.param("tags", id="json-column"),
            pytest.param("ratio", id="double-column"),
            pytest.param("amount", id="decimal-column"),
            pytest.param("nothing", id="unknown-column"),
            pytest.param('qty"; DROP TABLE x;--', id="statement-in-the-column"),
        ],
    )
    async def test_refuses_a_column_that_cannot_group(
        self, served: Postgres, column: str
    ) -> None:
        """Only a text, whole-number, date or true-or-false column has an estimate."""
        schema = served.namespace.schema

        with pytest.raises(psycopg.errors.InvalidParameterValue):
            await served.connection.execute(
                f"SELECT data_proxy.hll('{schema}', 't', %s, NULL, 12)".encode(),
                (column,),
            )

    async def test_refuses_a_group_column_that_cannot_group(
        self, served: Postgres
    ) -> None:
        """The group_by column follows the same rule as the column."""
        schema = served.namespace.schema

        with pytest.raises(psycopg.errors.InvalidParameterValue):
            await served.connection.execute(
                f"SELECT data_proxy.hll('{schema}', 't', 'qty', 'tags', 12)".encode()
            )

    @pytest.mark.parametrize("lg_k", [0, 3, 22, 100, -1])
    async def test_refuses_a_precision_out_of_range(
        self, served: Postgres, lg_k: int
    ) -> None:
        """A sketch of lg_k outside 4 to 21 is not a sketch that the extension builds."""
        schema = served.namespace.schema

        with pytest.raises(psycopg.errors.InvalidParameterValue) as error:
            await served.connection.execute(
                f"SELECT data_proxy.hll('{schema}', 't', 'qty', NULL, %s)".encode(),
                (lg_k,),
            )

        assert "lg_k" in str(error.value)

    async def test_gives_no_row_to_a_subject_without_a_grant(
        self, ruled: Postgres
    ) -> None:
        """A table with a row rule and a subject with no unit gets an empty list, as the aggregate function gives."""
        await set_setting(ruled, "app.claim_sub", "nobody")
        schema = ruled.namespace.schema

        answer = await call(
            ruled, f"SELECT data_proxy.hll('{schema}', 't', 'unit_id', NULL, 12)::text"
        )

        assert answer == []

    async def test_estimates_the_distinct_values_of_a_column(
        self, served: Postgres
    ) -> None:
        """The six rows hold three distinct units. A sketch of a small set is exact."""
        schema = served.namespace.schema

        answer = await call(
            served, f"SELECT data_proxy.hll('{schema}', 't', 'unit_id', NULL, 12)::text"
        )

        assert answer == [{"estimate": 3}]

    async def test_groups_the_estimate_by_a_column(self, served: Postgres) -> None:
        """One object for each group, in the order of the group column."""
        schema = served.namespace.schema

        answer = await call(
            served,
            f"SELECT data_proxy.hll('{schema}', 't', 'unit_id', 'grp', 12)::text",
        )

        assert answer == [{"grp": "a", "estimate": 2}, {"grp": "b", "estimate": 3}]


RESERVED_ARGUMENTS: Final = frozenset(
    {"select", "order", "limit", "offset", "columns", "on_conflict"}
)


GENERATED: Final = ("changes",)


@pytest.fixture
async def wrappers(routing: Postgres) -> Postgres:
    """Create the wrappers of the generic functions in the test schema."""
    await install_schema_rpc(routing)
    return routing


async def catalog(pg: Postgres) -> list[tuple[object, ...]]:
    """List the wrappers of the test schema with their arguments, security and grants."""
    rows = await fetch_all(
        pg,
        "postgres/select_rpc_catalog",
        mapping={},
        params={"schema_name": pg.namespace.schema},
    )
    return [tuple(row) for row in rows]


async def test_every_wrapper_is_in_the_list_of_managed_functions(
    wrappers: Postgres,
) -> None:
    """A wrapper that the sync does not list is never dropped with its schema or found by the reconcile."""
    names = {str(row[0]) for row in await catalog(wrappers)}

    assert set(GENERATED) <= names
    assert set(GENERATED) <= set(SCHEMA_FUNCTIONS)


async def test_no_wrapper_takes_an_argument_that_postgrest_reads_as_a_filter(
    wrappers: Postgres,
) -> None:
    """A query string key that PostgREST reserves never reaches the function as an argument."""
    rows = await catalog(wrappers)

    named = {str(row[0]): {str(name) for name in row[1]} for row in rows}  # type: ignore[attr-defined]
    for function in GENERATED:
        assert named[function].isdisjoint(RESERVED_ARGUMENTS), function


async def test_every_wrapper_runs_as_its_owner_with_a_fixed_search_path(
    wrappers: Postgres,
) -> None:
    """A SECURITY DEFINER function must fix its search path, or a caller could shadow the functions that it calls."""
    rows = await catalog(wrappers)

    assert {str(row[0]): (row[2], row[3]) for row in rows if row[0] in GENERATED} == {
        function: (True, True) for function in GENERATED
    }


async def test_only_the_request_role_can_call_a_wrapper(wrappers: Postgres) -> None:
    """The functions are revoked from public and granted to the role that every token switches to."""
    rows = await catalog(wrappers)

    assert {str(row[0]): tuple(row[4]) for row in rows if row[0] in GENERATED} == {  # type: ignore[arg-type]
        function: (False, True) for function in GENERATED
    }


@pytest.mark.postgres
class TestRangeGrants:
    """Typed grants compare values, not their text representations."""

    async def test_normal_reads_aggregates_and_hll_share_range_enforcement(
        self, aggregate_function: Postgres
    ) -> None:
        pg = aggregate_function
        mappings = [{"col": "qty", "ut": "quantity", "ty": "BIGINT", "grp": None}]
        await install_aggregate_function(pg, has_rls=False, fallbacks=[])
        await install_view_over_stub(pg, mappings=mappings)
        await put_state(pg, ROUTED_TABLE, FULL)
        await pg.connection.execute(
            "UPDATE data_proxy.meta SET rls_mappings = %s WHERE schema_name = %s",
            (Jsonb(mappings), pg.namespace.schema),
        )
        await pg.connection.execute(
            "INSERT INTO access.policy (subject, scope, unit_type, range) VALUES ('u', '', 'quantity', %s)",
            (Jsonb({"type": "number", "lower": "2", "upper": "8", "bounds": "[)"}),),
        )
        await set_setting(pg, "app.claim_sub", "u")
        result, _ = await call_aggregate_function(
            pg, aggregate({"fn": "sum", "column": "qty", "alias": "total"})
        )
        assert result == [{"total": 6}]
        estimate = await scalar(
            pg,
            f"SELECT data_proxy.hll('{pg.namespace.schema}', 't', 'qty', NULL, 12)::text",
        )
        assert isinstance(estimate, str)
        assert json.loads(estimate) == [{"estimate": 2}]
        await set_setting(pg, "request.headers", "{}")
        rows = await (
            await pg.connection.execute(
                f"SELECT qty FROM {pg.namespace.schema}.t_view ORDER BY qty".encode()
            )
        ).fetchall()
        assert rows == [(2,), (4,)]

    async def test_deleted_preimages_obey_the_range(
        self, routing: Postgres, tmp_path: Path
    ) -> None:
        await routing.connection.execute(
            "INSERT INTO access.policy (subject, scope, unit_type, range) VALUES ('u', '', 'account', %s)",
            (Jsonb({"type": "number", "lower": "1", "upper": "5"}),),
        )
        where = await scalar(
            routing,
            "SELECT data_proxy.rls_where('sales__orders', 'sales.orders', 'u', %s::jsonb, true)",
            json.dumps(
                [{"col": "account", "ut": "account", "ty": "BIGINT", "grp": None}]
            ),
        )
        assert isinstance(where, str)
        connection = duckdb.connect()
        try:
            connection.execute("LOAD ducklake")
            connection.execute(
                f"ATTACH 'ducklake::memory:' AS dl (DATA_PATH '{tmp_path}')"
            )
            connection.execute("CREATE TABLE dl.items(account BIGINT)")
            connection.execute("INSERT INTO dl.items VALUES (1), (3), (9), (NULL)")
            start = connection.execute(
                "SELECT id FROM dl.current_snapshot()"
            ).fetchone()
            assert start is not None
            connection.execute("DELETE FROM dl.items")
            end = connection.execute("SELECT id FROM dl.current_snapshot()").fetchone()
            assert end is not None
            rows = connection.execute(
                f"SELECT account FROM dl.table_changes('items', {start[0]}, {end[0]}) {where} AND change_type = 'delete' ORDER BY account"
            ).fetchall()
        finally:
            connection.close()
        assert rows == [(1,), (3,)]

    @pytest.mark.parametrize("list_form", [True, False], ids=["ducklake", "fallback"])
    async def test_range_and_exact_grants_keep_and_groups(
        self, routing: Postgres, list_form: bool
    ) -> None:
        await routing.connection.execute(
            "INSERT INTO access.policy (subject, scope, unit_type, range) VALUES ('u', '', 'account', %s)",
            (Jsonb({"type": "number", "lower": "1", "upper": "5"}),),
        )
        await routing.connection.execute(
            "INSERT INTO access.policy (subject, scope, unit_type, unit_id) VALUES ('u', '', 'account', '9'), ('u', '', 'region', 'A')"
        )
        mappings = [
            {"col": "account", "ut": "account", "ty": "BIGINT", "grp": 1},
            {"col": "region", "ut": "region", "ty": "VARCHAR", "grp": 1},
        ]
        where = await scalar(
            routing,
            "SELECT data_proxy.rls_where('sales__orders', 'sales.orders', 'u', %s::jsonb, %s)",
            json.dumps(mappings),
            list_form,
        )
        assert isinstance(where, str)
        connection = duckdb.connect()
        try:
            rows = connection.execute(
                f"SELECT account FROM (VALUES (1, 'A'), (3, 'B'), (9, 'A'), (10, 'A'), (NULL, 'A')) t(account, region) {where} ORDER BY account"
            ).fetchall()
        finally:
            connection.close()
        assert rows == [(1,), (9,)]


UNIT: Final = {"column": "unit_id", "unit_type": "unit", "duckdb_type": "VARCHAR"}


TEAM: Final = {"column": "grp", "unit_type": "team", "duckdb_type": "VARCHAR"}


MAPPINGS: Final[dict[str, list[dict[str, str]]]] = {
    "none": [],
    "one": [{**UNIT, "group": ""}],
    "group": [{**UNIT, "group": "1"}, {**TEAM, "group": "1"}],
    "two_rules": [{**UNIT, "group": ""}, {**TEAM, "group": ""}],
    "list": [
        {
            "column": "tags",
            "unit_type": "unit",
            "duckdb_type": "VARCHAR[]",
            "group": "",
        }
    ],
    "int": [
        {"column": "qty", "unit_type": "unit", "duckdb_type": "BIGINT", "group": ""}
    ],
}


MACRO_OUTPUT: Final[list[tuple[str, bool, str, str | None]]] = [
    ("group", True, "both", ""),
    ("group", True, "nogrant", None),
    ("group", True, "star", ""),
    (
        "group",
        True,
        "unit",
        "WHERE ((CAST(grp AS VARCHAR) IN (SELECT unnest(['a'])) AND CAST(unit_id AS VARCHAR) IN (SELECT unnest(['u1','u2']))))",
    ),
    ("group", False, "both", ""),
    ("group", False, "nogrant", None),
    ("group", False, "star", ""),
    ("group", False, "unit", "WHERE ((grp IN ('a') AND unit_id IN ('u1','u2')))"),
    ("int", True, "both", ""),
    ("int", True, "nogrant", None),
    ("int", True, "star", ""),
    (
        "int",
        True,
        "unit",
        "WHERE (CAST(qty AS VARCHAR) IN (SELECT unnest(['u1','u2'])))",
    ),
    ("int", False, "both", ""),
    ("int", False, "nogrant", None),
    ("int", False, "star", ""),
    ("int", False, "unit", "WHERE (qty IN ('u1','u2'))"),
    ("list", True, "both", ""),
    ("list", True, "nogrant", None),
    ("list", True, "star", ""),
    ("list", True, "unit", "WHERE (list_has_any(tags, ['u1','u2']))"),
    ("list", False, "both", ""),
    ("list", False, "nogrant", None),
    ("list", False, "star", ""),
    ("list", False, "unit", "WHERE (list_has_any(tags, ['u1','u2']))"),
    ("none", True, "both", ""),
    ("none", True, "nogrant", None),
    ("none", True, "star", ""),
    ("none", True, "unit", None),
    ("none", False, "both", ""),
    ("none", False, "nogrant", None),
    ("none", False, "star", ""),
    ("none", False, "unit", None),
    ("one", True, "both", ""),
    ("one", True, "nogrant", None),
    ("one", True, "star", ""),
    (
        "one",
        True,
        "unit",
        "WHERE (CAST(unit_id AS VARCHAR) IN (SELECT unnest(['u1','u2'])))",
    ),
    ("one", False, "both", ""),
    ("one", False, "nogrant", None),
    ("one", False, "star", ""),
    ("one", False, "unit", "WHERE (unit_id IN ('u1','u2'))"),
    ("two_rules", True, "both", ""),
    ("two_rules", True, "nogrant", None),
    ("two_rules", True, "star", ""),
    (
        "two_rules",
        True,
        "unit",
        "WHERE (CAST(unit_id AS VARCHAR) IN (SELECT unnest(['u1','u2'])) OR CAST(grp AS VARCHAR) IN (SELECT unnest(['a'])))",
    ),
    ("two_rules", False, "both", ""),
    ("two_rules", False, "nogrant", None),
    ("two_rules", False, "star", ""),
    ("two_rules", False, "unit", "WHERE (unit_id IN ('u1','u2') OR grp IN ('a'))"),
]


LIST: Final = re.compile(
    r"(?P<open>\(|\[)(?P<items>'[^']*'(?:,'[^']*')*)(?P<close>\)|\])"
)


def normalize(text: str | None) -> str | None:
    """Sort the units of every list in a policy text, so two orders of one list read as one."""
    if text is None:
        return None
    return LIST.sub(
        lambda match: (
            match["open"]
            + ",".join(sorted(re.findall(r"'[^']*'", match["items"])))
            + match["close"]
        ),
        text,
    )


async def grant(pg: Postgres, grants: str) -> str:
    """Give the subject the grants of one case and give the name of the subject."""
    if grants in ("unit", "both"):
        await insert_access_policy(pg, "u", "unit", "u1")
        await insert_access_policy(pg, "u", "unit", "u2")
        await insert_access_policy(pg, "u", "team", "a")
    if grants in ("star", "both"):
        await insert_access_policy(pg, "u", "*", "*")
    return "u" if grants != "nogrant" else "nobody"


@pytest.mark.parametrize(
    ("name", "list_form", "grants", "expected"),
    [pytest.param(*case, id=f"{case[0]}-{case[1]}-{case[2]}") for case in MACRO_OUTPUT],
)
async def test_gives_the_where_text_that_the_macro_gave(
    aggregate_function: Postgres,
    name: str,
    list_form: bool,
    grants: str,
    expected: str | None,
) -> None:
    """Every rule shape, with each grant of a subject, gives the same text as before."""
    pg = aggregate_function
    schema = pg.namespace.schema
    await pg.connection.execute(
        b"SELECT set_config('rbac.schemas', ',x,', false), set_config('rbac.permissions', '', false)"
    )
    subject = await grant(pg, grants)
    mappings = json.dumps(
        rls_mappings_json(
            MAPPINGS[name],
        )
    )

    actual = await scalar(
        pg,
        "SELECT data_proxy.rls_where(%s, %s, %s, %s::jsonb, %s)",
        schema,
        scope_path(schema, "t"),
        subject,
        mappings,
        list_form,
    )

    assert isinstance(actual, str | None)
    assert normalize(actual) == normalize(expected)


@pytest.mark.parametrize(
    ("first", "second", "same"),
    [
        pytest.param("IN ('b','a')", "IN ('a','b')", True, id="two-orders-of-one-list"),
        pytest.param(
            "unnest(['u2','u1','u3'])", "unnest(['u3','u1','u2'])", True, id="list-form"
        ),
        pytest.param(
            "list_has_any(tags, ['b','a'])",
            "list_has_any(tags, ['a','b'])",
            True,
            id="list-column",
        ),
        pytest.param(
            "(grp IN ('b','a') AND unit_id IN ('y','x'))",
            "(grp IN ('a','b') AND unit_id IN ('x','y'))",
            True,
            id="two-lists-in-a-group",
        ),
        pytest.param("IN ('a')", "IN ('a','b')", False, id="a-unit-is-missing"),
        pytest.param("IN ('a','b')", "IN ('a','c')", False, id="another-unit"),
        pytest.param("IN ('a','b')", "NOT IN ('a','b')", False, id="another-predicate"),
        pytest.param(
            "(grp IN ('a') AND unit_id IN ('x'))",
            "(grp IN ('x') AND unit_id IN ('a'))",
            False,
            id="the-lists-swap-columns",
        ),
        pytest.param("", "", True, id="every-row"),
        pytest.param(None, None, True, id="no-row"),
        pytest.param(None, "", False, id="no-row-is-not-every-row"),
    ],
)
def test_the_comparison_ignores_the_order_of_a_list_and_nothing_else(
    first: str | None, second: str | None, same: bool
) -> None:
    """A sorted list hides only the order, so a missing unit, an extra unit or another predicate still fails."""
    assert (normalize(first) == normalize(second)) is same


async def test_the_table_function_and_the_aggregate_read_the_same_rows(
    aggregate_function: Postgres,
) -> None:
    """One subject with the unit u1 sums the same rows through the aggregate as the view shows, because one function builds both policies."""
    pg = aggregate_function
    await install_aggregate_function(pg, has_rls=True, fallbacks=[])
    await put_state(pg, ROUTED_TABLE, FULL)
    await grant_unit(pg, "u")

    answer, _ = await call_aggregate_function(pg, aggregate(total()))

    assert answer == [{"n": 7}]


async def test_a_long_list_of_grants_stays_in_the_same_order_of_time(
    aggregate_function: Postgres,
) -> None:
    """With 2,000 grants for one subject the call finishes in a fraction of a second. The old inline form took about the same time.

    The test records the time in the failure message and asserts only a loose bound, so a slow machine does not make it flaky.
    """
    pg = aggregate_function
    schema = pg.namespace.schema
    await pg.connection.execute(
        b"SELECT set_config('rbac.schemas', ',x,', false), set_config('rbac.permissions', '', false)"
    )
    for index in range(2000):
        await insert_access_policy(pg, "u", "unit", f"unit_{index}")
    mappings = json.dumps(rls_mappings_json(MAPPINGS["one"]))

    started = time.perf_counter()
    text = await scalar(
        pg,
        "SELECT data_proxy.rls_where(%s, %s, %s, %s::jsonb, true)",
        schema,
        scope_path(schema, "t"),
        "u",
        mappings,
    )
    seconds = time.perf_counter() - started

    assert isinstance(text, str)
    assert text.count("'unit_") == 2000
    assert seconds < 2, f"rls_where took {seconds:.3f} seconds for 2,000 grants"


pytestmark = pytest.mark.postgres
