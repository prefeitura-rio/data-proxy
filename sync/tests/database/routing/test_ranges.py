import json

import duckdb
import pytest
from psycopg.types.json import Jsonb

from tests.fixtures.types import Postgres
from tests.helpers.core import scalar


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


pytestmark = pytest.mark.postgres
