"""The grant API uses attributes, exact values and typed intervals without aliases."""

import pytest
from psycopg.sql import SQL, Identifier
from psycopg.types.json import Jsonb

from tests.fixtures.console import as_token, refusal, two_schemas
from tests.fixtures.types import Postgres


@pytest.mark.parametrize(
    ("value", "interval"),
    [
        pytest.param("north", None, id="exact-value"),
        pytest.param(
            None,
            {"type": "number", "lower": "1", "upper": "10", "bounds": "[]"},
            id="typed-interval",
        ),
    ],
)
async def test_grant_and_audit_use_the_same_fields(
    console_api: Postgres, value: str | None, interval: dict[str, str] | None
) -> None:
    await as_token(console_api, "dp_admin", ["*"], database_role=True)
    subject = "vocabulary-reader"
    await console_api.connection.execute(
        "INSERT INTO access.policies (subject, scope, attribute, value, interval) "
        "VALUES (%s, 'default', 'region', %s, %s)",
        (subject, value, None if interval is None else Jsonb(interval)),
    )
    for table in ("policies", "audit"):
        rows = await (
            await console_api.connection.execute(
                SQL(
                    "SELECT attribute, value, interval FROM access.{} WHERE subject = %s"
                ).format(Identifier(table)),
                (subject,),
            )
        ).fetchall()
        assert rows == [("region", value, interval)]


@pytest.mark.parametrize("column", ["unit_type", "unit_id", "range"])
async def test_old_grant_columns_do_not_exist(
    console_api: Postgres, column: str
) -> None:
    await as_token(console_api, "dp_admin", ["*"], database_role=True)
    assert (
        await refusal(
            console_api,
            SQL("SELECT {} FROM access.policies")
            .format(Identifier(column))
            .as_string(console_api.connection),
        )
        == "42703"
    )


async def test_old_condition_key_is_not_an_alias(console_api: Postgres) -> None:
    await two_schemas(console_api)
    await as_token(console_api, "dp_admin", ["*"], database_role=True)
    assert (
        await refusal(
            console_api,
            "SELECT config.rules('p.d.orders', %s::jsonb)",
            Jsonb([{"column": "cpf", "unit_type": "tax"}]),
        )
        == "22023"
    )
