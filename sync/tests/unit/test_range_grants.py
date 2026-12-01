import json
from pathlib import Path

import duckdb
import pytest
from psycopg.types.json import Jsonb

from tests.constants import FULL, ROUTED_TABLE
from tests.fixtures.console import add_schema, as_token, refusal
from tests.fixtures.types import Postgres
from tests.helpers.core import scalar, set_setting
from tests.helpers.routing import (
    aggregate,
    call_aggregate_function,
    install_aggregate_function,
    install_view_over_stub,
)
from tests.helpers.state import put_state


@pytest.mark.postgres
class TestRangeGrants:
    """Typed grants compare values, not their text representations."""

    @pytest.mark.parametrize(
        ("bounds", "expected"),
        [("[]", [1, 2, 10]), ("[)", [1, 2]), ("(]", [2, 10]), ("()", [2])],
        ids=["inclusive", "exclusive-upper", "exclusive-lower", "exclusive"],
    )
    async def test_numeric_ranges_use_both_boundary_flags(
        self, routing: Postgres, bounds: str, expected: list[int]
    ) -> None:
        grant = {"type": "number", "lower": "1", "upper": "10", "bounds": bounds}
        await routing.connection.execute(
            "INSERT INTO access.policy (subject, scope, unit_type, \"range\") VALUES ('u', '', 'account', %s)",
            (Jsonb(grant),),
        )
        await routing.connection.execute("SELECT set_config('rbac.schemas', '', true)")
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
            result = connection.execute(
                f"SELECT account FROM (VALUES (0), (1), (2), (10), (11), (NULL)) AS t(account) {where} ORDER BY account"
            ).fetchall()
        finally:
            connection.close()
        assert result == [(value,) for value in expected]

    @pytest.mark.parametrize(
        "grant",
        [
            {"type": "number"},
            {"type": "number", "lower": "10", "upper": "1"},
            {"type": "number", "lower": "1", "upper": "1", "bounds": "()"},
            {"type": "number", "lower": "NaN"},
            {"type": "number", "lower": "Infinity"},
            {"type": "date", "lower": "01/02/2026"},
            {"type": "timestamptz", "lower": "2026-01-01T00:00:00"},
            {"type": "text", "lower": "a"},
            {"type": "number", "lower": "1", "sql": "true"},
        ],
        ids=[
            "unbounded",
            "reversed",
            "empty",
            "nan",
            "infinity",
            "ambiguous-date",
            "missing-offset",
            "text",
            "unknown-field",
        ],
    )
    async def test_invalid_range_grants_fail_closed(
        self, console_api: Postgres, grant: object
    ) -> None:
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        assert (
            await refusal(
                console_api,
                "INSERT INTO access.policy (subject, scope, unit_type, \"range\") VALUES ('u', '', 'account', %s)",
                Jsonb(grant),
            )
            == "23514"
        )

    async def test_a_range_is_in_the_append_only_access_log(
        self, console_api: Postgres
    ) -> None:
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        grant = {"type": "number", "lower": "1", "upper": "1000", "bounds": "[)"}
        await console_api.connection.execute(
            "INSERT INTO access.policy (subject, scope, unit_type, \"range\") VALUES ('u', '', 'account', %s)",
            (Jsonb(grant),),
        )
        assert (
            await scalar(
                console_api, "SELECT \"range\" FROM access.log WHERE subject = 'u'"
            )
            == grant
        )

    @pytest.mark.parametrize("list_form", [True, False], ids=["ducklake", "fallback"])
    @pytest.mark.parametrize(
        ("kind", "column_type", "low", "high", "bounds", "values", "expected"),
        [
            (
                "number",
                "DECIMAL(10,2)",
                "1.005",
                "1.015",
                "[]",
                ["1.00", "1.01", "1.02"],
                [1],
            ),
            (
                "number",
                "BIGINT",
                "9007199254740993",
                "9007199254740994",
                "[]",
                ["9007199254740992", "9007199254740993", "9007199254740994"],
                [1, 2],
            ),
            (
                "date",
                "DATE",
                "2026-01-01",
                "2026-02-01",
                "[)",
                ["2025-12-31", "2026-01-01", "2026-02-01"],
                [1],
            ),
            (
                "timestamp",
                "TIMESTAMP",
                None,
                "2026-01-01T00:00:00",
                "(]",
                ["2025-12-31T23:59:59", "2026-01-01T00:00:00", "2026-01-01T00:00:01"],
                [0, 1],
            ),
            (
                "timestamptz",
                "TIMESTAMPTZ",
                "2026-01-01T00:00:00Z",
                None,
                "()",
                ["2025-12-31T21:00:00-03:00", "2026-01-01T01:00:00Z"],
                [1],
            ),
        ],
        ids=[
            "decimal-no-rounding",
            "large-integers",
            "date",
            "open-timestamp",
            "timezone-offset",
        ],
    )
    async def test_native_typed_comparisons(
        self,
        routing: Postgres,
        list_form: bool,
        kind: str,
        column_type: str,
        low: str | None,
        high: str | None,
        bounds: str,
        values: list[str],
        expected: list[int],
    ) -> None:
        grant = {"type": kind, "lower": low, "upper": high, "bounds": bounds}
        await routing.connection.execute(
            "INSERT INTO access.policy (subject, scope, unit_type, range) VALUES ('u', '', 'account', %s)",
            (Jsonb(grant),),
        )
        where = await scalar(
            routing,
            "SELECT data_proxy.rls_where('sales__orders', 'sales.orders', 'u', %s::jsonb, %s)",
            json.dumps(
                [{"col": "value", "ut": "account", "ty": column_type, "grp": None}]
            ),
            list_form,
        )
        assert isinstance(where, str)
        data = ",".join(
            f"({i}, CAST('{value}' AS {column_type}))" for i, value in enumerate(values)
        )
        connection = duckdb.connect()
        try:
            actual = connection.execute(
                f"SELECT id FROM (VALUES {data}) t(id, value) {where} ORDER BY id"
            ).fetchall()
        finally:
            connection.close()
        assert actual == [(i,) for i in expected]

    async def test_range_bounds_change_the_cache_identity(
        self, console_api: Postgres
    ) -> None:
        await add_schema(console_api, "default__range", claim="preferred_username")
        for subject, upper in [("alice", "5"), ("bob", "10")]:
            await console_api.connection.execute(
                "INSERT INTO access.policy (subject, scope, unit_type, range) VALUES (%s, '', 'account', %s)",
                (subject, Jsonb({"type": "number", "lower": "1", "upper": upper})),
            )
        scopes = await scalar(console_api, "SELECT data_proxy.scopes()")
        assert isinstance(scopes, dict)
        assert scopes["alice"] != scopes["bob"]
        await console_api.connection.execute(
            "UPDATE access.policy SET range = %s WHERE subject = 'alice'",
            (Jsonb({"type": "number", "lower": "1", "upper": "5", "bounds": "[)"}),),
        )
        changed = await scalar(console_api, "SELECT data_proxy.scopes()")
        assert isinstance(changed, dict)
        assert scopes["alice"] != changed["alice"]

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
            pg, f"SELECT {pg.namespace.schema}.hll('t', 'qty')::text"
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
