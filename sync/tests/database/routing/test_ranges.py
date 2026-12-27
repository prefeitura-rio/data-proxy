import json

import psycopg
import pytest

from tests.fixtures.types import Postgres
from tests.helpers.core import scalar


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
            postgres, "SELECT access.validate_interval(%s::jsonb)", json.dumps(grant)
        ) == {
            **{key: value for key, value in grant.items() if value is not None},
            "bounds": "[]",
        }
    else:
        with pytest.raises(psycopg.Error) as error:
            async with postgres.connection.transaction():
                await scalar(
                    postgres,
                    "SELECT access.validate_interval(%s::jsonb)",
                    json.dumps(grant),
                )
        assert error.value.sqlstate == "23514"


@pytest.mark.parametrize(
    "endpoint", ["1e0001", " 10 "], ids=["native-exponent", "native-whitespace"]
)
async def test_native_numeric_parser_forms(postgres: Postgres, endpoint: str) -> None:
    """The numeric parser of PostgreSQL reads the form, and the stored endpoint is its shortest spelling."""
    grant = {"type": "number", "lower": endpoint}
    assert await scalar(
        postgres, "SELECT access.validate_interval(%s::jsonb)", json.dumps(grant)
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
                "SELECT access.validate_interval(%s::jsonb)",
                json.dumps({"type": kind, "lower": endpoint}),
            )
    assert error.value.sqlstate == "23514"


async def test_temporal_validation_preserves_grant_identity(
    postgres: Postgres,
) -> None:
    grant = {
        "type": "timestamptz",
        "lower": "2026-01-01T01:00:00+01:00",
        "bounds": "[]",
    }
    assert (
        await scalar(
            postgres, "SELECT access.validate_interval(%s::jsonb)", json.dumps(grant)
        )
        == grant
    )
