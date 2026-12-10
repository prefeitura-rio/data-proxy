from typing import Final
from unittest.mock import AsyncMock, MagicMock

import pytest

from sync.models import PartitionedTable
from sync.templates import render_template
from sync.types import TemplateValue
from sync.views import stages
from tests.helpers.core import dollar_quote, render_quoted_template

BODY_END: Final = " LANGUAGE plpgsql STABLE SECURITY DEFINER"
HOSTILE_NAMES: Final = [
    pytest.param("a$$", id="two-dollar-signs"),
    pytest.param("a$q0123456789abcdef$", id="a-name-shaped-as-a-tag"),
    pytest.param("a$ducklake_query$", id="the-old-tag-of-a-query"),
]


class TestDollarQuotes:
    """A name of the config never ends a dollar quote of a template, because the tag comes from the values."""

    @pytest.mark.parametrize(
        ("template", "opener", "name", "after"),
        [
            pytest.param(
                "postgres/views/create_function",
                "AS ",
                "",
                BODY_END,
                id="table-function",
            ),
            pytest.param(
                "postgres/views/create_function",
                "EXECUTE ",
                "ducklake_",
                ";",
                id="ducklake-query-of-the-table-function",
            ),
            pytest.param(
                "postgres/views/create_function",
                "EXECUTE ",
                "fallback_",
                ";",
                id="fallback-query-of-the-table-function",
            ),
            pytest.param(
                "postgres/views/ducklake", "AS ", "", BODY_END, id="ducklake-helper"
            ),
            pytest.param(
                "postgres/views/fallbacks/bigquery",
                "AS ",
                "",
                BODY_END,
                id="bigquery-fallback-helper",
            ),
            pytest.param(
                "postgres/describe_source",
                "duckdb.query(\n    ",
                "",
                "",
                id="source-description",
            ),
        ],
    )
    @pytest.mark.parametrize("table_name", HOSTILE_NAMES)
    def test_keeps_a_table_name_with_dollar_signs_inside_the_quote(
        self, template: str, opener: str, name: str, after: str, table_name: str
    ) -> None:
        """The quote ends only where the template ends it, and the name stays inside."""
        table = PartitionedTable(
            name=f"p.d.{table_name}", resolved_source="bigquery", fallback=True
        )

        _, parts = dollar_quote(render_quoted_template(template, table), opener, name)

        assert len(parts) == 3
        assert table.table_name in parts[1]
        assert parts[2].splitlines()[0] == after

    def test_keeps_a_name_that_holds_the_tag_of_another_name_inside_the_quote(
        self,
    ) -> None:
        """A name that copies the tag of the function of another table gets a function with another tag."""
        template = "postgres/views/create_function"
        plain = PartitionedTable(name="p.d.a", resolved_source="bigquery")
        tag, _ = dollar_quote(render_quoted_template(template, plain), "AS ")
        hostile = PartitionedTable(name=f"p.d.a{tag}", resolved_source="bigquery")

        other, parts = dollar_quote(render_quoted_template(template, hostile), "AS ")

        assert other != tag
        assert len(parts) == 3
        assert parts[2].splitlines()[0] == BODY_END

    @pytest.mark.asyncio
    @pytest.mark.parametrize("schema", HOSTILE_NAMES)
    async def test_keeps_a_schema_name_with_dollar_signs_inside_the_wrappers(
        self, monkeypatch: pytest.MonkeyPatch, schema: str
    ) -> None:
        """Each of the wrappers agg, hll and changes ends its body after the name of the schema, at its own end."""
        executor = AsyncMock()
        executor_class = MagicMock()
        executor_class.__getitem__.return_value.return_value = executor
        monkeypatch.setattr(stages, "Executor", executor_class)

        await stages.create_schema_rpc(AsyncMock(), schema)

        [call] = executor.execute.await_args_list
        template: str = call.args[0]
        mapping: dict[str, TemplateValue] = call.kwargs["mapping"]
        sql = render_template(template, mapping)
        _, parts = dollar_quote(sql, "pg_temp AS ")
        bodies = parts[1::2]
        assert len(parts) == 7
        assert all(f"'{schema}'" in body for body in bodies)
        assert all(part.startswith(";\n") for part in parts[2::2])
