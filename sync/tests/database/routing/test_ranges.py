import json

import duckdb
import psycopg
import pytest
from psycopg.sql import Identifier
from psycopg.types.json import Jsonb

from sync.settings import settings
from sync.templates import render_template
from tests.fixtures.routing import ROUTING_TEMPLATES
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
            "INSERT INTO access.policies (subject, scope, unit_type, \"range\") VALUES ('u', '', 'account', %s)",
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
            "INSERT INTO access.policies (subject, scope, unit_type, range) VALUES ('u', '', 'account', %s)",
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


async def test_routing_preserves_the_database_validator(postgres: Postgres) -> None:
    await postgres.connection.execute(
        b"CREATE OR REPLACE FUNCTION access.validate_range(value jsonb) RETURNS jsonb LANGUAGE plpgsql IMMUTABLE STRICT AS $$ BEGIN RAISE EXCEPTION 'migration validator restriction' USING ERRCODE = '23514'; END $$"
    )
    for template in ROUTING_TEMPLATES:
        await postgres.connection.execute(
            render_template(
                f"postgres/views/routing/{template}",
                {"schema": Identifier(settings.DBOS_APP_SCHEMA)},
            )
        )
    with pytest.raises(psycopg.Error, match="migration validator restriction") as error:
        async with postgres.connection.transaction():
            await postgres.connection.execute(
                "INSERT INTO access.policies(subject,scope,unit_type,range) VALUES ('u','default','account',%s)",
                (Jsonb({"type": "number", "lower": "1"}),),
            )
    assert error.value.sqlstate == "23514"


@pytest.mark.parametrize(
    ("grant", "valid"),
    [
        pytest.param({"type": "number", "lower": "9" * 38}, True, id="38-digit-lower"),
        pytest.param({"type": "number", "upper": "9" * 38}, True, id="38-digit-upper"),
        pytest.param(
            {"type": "number", "lower": "0." + "0" * 37 + "1"},
            True,
            id="38-place-fraction",
        ),
        pytest.param({"type": "number", "lower": "9" * 39}, False, id="39-digit-lower"),
        pytest.param(
            {"type": "number", "lower": "1", "upper": "9" * 39},
            False,
            id="39-digit-upper",
        ),
        pytest.param(
            {"type": "number", "lower": "NaN", "upper": "1"},
            False,
            id="nonfinite-lower",
        ),
        pytest.param(
            {"type": "number", "lower": "1", "upper": "Infinity"},
            False,
            id="nonfinite-upper",
        ),
        pytest.param(
            {"type": "number", "lower": None, "upper": "2"}, True, id="null-open-lower"
        ),
        pytest.param(
            {"type": "date", "lower": "2026-02-30"}, False, id="invalid-calendar-date"
        ),
        pytest.param(
            {"type": "timestamp", "lower": "2026-01-01T00:00:00Z"},
            False,
            id="naive-timestamp-offset",
        ),
        pytest.param(
            {"type": "timestamptz", "lower": "2026-01-01T00:00:00+03:00"},
            True,
            id="zoned-timestamp-offset",
        ),
    ],
)
async def test_migration_validator_endpoint_limits(
    postgres: Postgres, grant: dict[str, str | None], valid: bool
) -> None:
    if valid:
        assert await scalar(
            postgres, "SELECT access.validate_range(%s::jsonb)", json.dumps(grant)
        ) == {
            **{key: value for key, value in grant.items() if value is not None},
            "bounds": "[]",
        }
    else:
        with pytest.raises(psycopg.Error) as error:
            async with postgres.connection.transaction():
                await scalar(
                    postgres,
                    "SELECT access.validate_range(%s::jsonb)",
                    json.dumps(grant),
                )
        assert error.value.sqlstate == "23514"


@pytest.mark.parametrize(
    ("grant", "column_type"),
    [
        pytest.param(None, "BIGINT", id="null-grant"),
        pytest.param(
            {"type": "number", "lower": "not-a-number"},
            "VARCHAR",
            id="unsupported-type-without-casting",
        ),
        pytest.param(
            {"type": "date", "lower": "2026-01-01"},
            "TIMESTAMP",
            id="mismatched-temporal-type",
        ),
    ],
)
async def test_range_predicate_fails_closed(
    routing: Postgres, grant: dict[str, str] | None, column_type: str
) -> None:
    assert (
        await scalar(
            routing,
            "SELECT data_proxy.range_predicate(%s::jsonb,%s,'value')",
            json.dumps(grant) if grant is not None else None,
            column_type,
        )
        is None
    )


async def test_range_predicate_refuses_lossy_precision(routing: Postgres) -> None:
    with pytest.raises(psycopg.Error) as error:
        async with routing.connection.transaction():
            await scalar(
                routing,
                "SELECT data_proxy.range_predicate(%s::jsonb,'DECIMAL(38,38)','value')",
                json.dumps({"type": "number", "lower": "1", "bounds": "[]"}),
            )
    assert error.value.sqlstate == "22023"


@pytest.mark.parametrize(
    "endpoint", ["1e0001", " 10 "], ids=["native-exponent", "native-whitespace"]
)
async def test_native_numeric_parser_forms(postgres: Postgres, endpoint: str) -> None:
    """The numeric parser of PostgreSQL reads the form, and the stored endpoint is its shortest spelling."""
    grant = {"type": "number", "lower": endpoint}
    assert await scalar(
        postgres, "SELECT access.validate_range(%s::jsonb)", json.dumps(grant)
    ) == {"type": "number", "lower": "10", "bounds": "[]"}


@pytest.mark.parametrize(
    "kind,endpoint",
    [
        ("date", "2026-1-2"),
        ("date", "01/02/2026"),
        ("date", "today"),
        ("timestamp", "2026-01-01T1:02:03"),
        ("timestamp", "2026-01-01T01:02:03 "),
        ("timestamp", "2026-01-01T00:00:00.1234560"),
        ("timestamp", "2026-01-01T00:00:00Z"),
        ("timestamptz", "2026-01-01T00:00:00"),
        ("timestamptz", "2026-01-01T00:00:00+03"),
    ],
    ids=[
        "unpadded-date",
        "ambiguous-date",
        "relative-date",
        "unpadded-hour",
        "trailing-space",
        "rounded-fraction",
        "offset-on-naive",
        "missing-offset",
        "short-offset",
    ],
)
async def test_temporal_parsing_preserves_strict_iso(
    postgres: Postgres, kind: str, endpoint: str
) -> None:
    with pytest.raises(psycopg.Error) as error:
        async with postgres.connection.transaction():
            await scalar(
                postgres,
                "SELECT access.validate_range(%s::jsonb)",
                json.dumps({"type": kind, "lower": endpoint}),
            )
    assert error.value.sqlstate == "23514"


async def test_temporal_sql_is_canonical_without_changing_grant_identity(
    routing: Postgres,
) -> None:
    grant = {
        "type": "timestamptz",
        "lower": "2026-01-01T01:00:00+01:00",
        "bounds": "[]",
    }
    assert (
        await scalar(
            routing, "SELECT access.validate_range(%s::jsonb)", json.dumps(grant)
        )
        == grant
    )
    predicate = await scalar(
        routing,
        "SELECT data_proxy.range_predicate(%s::jsonb,'TIMESTAMPTZ','value')",
        json.dumps(grant),
    )
    assert isinstance(predicate, str)
    assert "2026-01-01T00:00:00.000000Z" in predicate
    connection = duckdb.connect()
    try:
        assert connection.execute(
            f"SELECT count(*) FROM (VALUES (TIMESTAMPTZ '2026-01-01T00:00:00Z'),(TIMESTAMPTZ '2025-12-31T23:59:59Z')) t(value) WHERE {predicate}"
        ).fetchone() == (1,)
    finally:
        connection.close()


@pytest.mark.parametrize("label", ["geo-zone", "área responsável", "tax'id"])
async def test_unit_type_labels_match_literal_grants(
    routing: Postgres, label: str
) -> None:
    await routing.connection.execute(
        "INSERT INTO access.policies(subject,scope,unit_type,unit_id) VALUES ('u','default.test',%s,'2')",
        (label,),
    )
    await routing.connection.execute("SELECT set_config('rbac.schemas','',true)")
    where = await scalar(
        routing,
        "SELECT data_proxy.rls_where('default__test','default.test','u',%s::jsonb,true)",
        json.dumps([{"col": "id", "ut": label, "ty": "BIGINT", "grp": None}]),
    )
    assert isinstance(where, str)
    connection = duckdb.connect()
    try:
        assert connection.execute(
            f"SELECT id FROM (VALUES (1),(2)) t(id) {where}"
        ).fetchall() == [(2,)]
    finally:
        connection.close()
