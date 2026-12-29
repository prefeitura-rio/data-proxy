from contextlib import closing
from pathlib import Path

import duckdb
import pytest
from psycopg.sql import Literal

from sync.templates import render_template


@pytest.mark.parametrize(
    ("template", "lower", "upper", "ids"),
    [
        pytest.param("write_all", 1, 3, [0, 1, 2, 3, 4, 5], id="full"),
        pytest.param("write_partition", 1, 3, [1, 2], id="partition"),
        pytest.param("write_remainder", 1, 3, [0, 3, 4, 5], id="remainder"),
    ],
)
def test_dump_preserves_signed_intervals_as_text(
    tmp_path: Path, template: str, lower: int, upper: int, ids: list[int]
) -> None:
    """Text preserves signed interval components and microseconds through Parquet."""
    target = tmp_path / "intervals.parquet"
    source = """(VALUES
        (0, INTERVAL '-2 months'),
        (1, INTERVAL '-1 day'),
        (2, INTERVAL '-0.000001 seconds'),
        (3, INTERVAL '-1 month 2 days -3 microseconds'),
        (4, INTERVAL '1 month 2 days 3 microseconds'),
        (5, NULL::INTERVAL)
    ) t(id, "odd interval")"""
    query = render_template(
        f"duckdb/{template}",
        {
            "json_columns": [],
            "interval_columns": ['"odd interval"'],
            "source_expression": source,
            "parquet_path": Literal(str(target)),
            "partition_column": "id",
            "lower_bound": Literal(lower),
            "upper_bound": Literal(upper),
        },
    )
    with closing(duckdb.connect()) as connection:
        expected = connection.execute(
            f'SELECT id, "odd interval"::VARCHAR FROM {source} WHERE id IN ({",".join(map(str, ids))}) ORDER BY id'
        ).fetchall()
        connection.execute(query)
        actual = connection.execute(
            "SELECT * FROM read_parquet(?) ORDER BY id", [str(target)]
        ).fetchall()
        assert actual == expected
        assert (
            connection.execute(
                "DESCRIBE SELECT * FROM read_parquet(?)", [str(target)]
            ).fetchall()[1][1]
            == "VARCHAR"
        )


@pytest.mark.parametrize(
    "expression",
    [
        pytest.param("[INTERVAL '-1 day', NULL]", id="list"),
        pytest.param("{'period': INTERVAL '-2 months'}", id="struct"),
        pytest.param("MAP(['a','b'], [INTERVAL '-3 microseconds', NULL])", id="map"),
        pytest.param(
            "[{'period': INTERVAL '-1 month 2 days -3 microseconds'}, NULL]",
            id="struct-list",
        ),
    ],
)
def test_nested_intervals_survive_json_parquet(tmp_path: Path, expression: str) -> None:
    """The JSON path preserves negative components and nested NULL values."""
    target = tmp_path / "nested.parquet"
    source = f"(SELECT {expression} AS payload UNION ALL SELECT NULL)"
    query = render_template(
        "duckdb/write_all",
        {
            "json_columns": ["payload"],
            "source_expression": source,
            "parquet_path": Literal(str(target)),
        },
    )
    with closing(duckdb.connect()) as connection:
        expected = connection.execute(
            f"SELECT to_json(payload)::VARCHAR FROM {source}"
        ).fetchall()
        connection.execute(query)
        assert (
            connection.execute(
                "SELECT payload::VARCHAR FROM read_parquet(?)", [str(target)]
            ).fetchall()
            == expected
        )
