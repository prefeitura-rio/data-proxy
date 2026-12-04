from unittest.mock import AsyncMock

import pytest

import sync.sources.bigquery.clients as bigquery_clients
from sync.sources.bigquery.source import BigQuerySource
from sync.templates import to_sql
from tests.helpers.core import exactly


class TestBigQuerySource:
    """BigQuery adapter contract tests."""

    def test_renders_a_safe_scan_expression(self) -> None:
        """Render the existing DuckDB BigQuery scan expression."""
        assert to_sql(BigQuerySource().scan("project.dataset.table")) == (
            "bigquery_scan('project.dataset.table')"
        )

    @pytest.mark.asyncio
    async def test_reuses_and_closes_one_project_client(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Reuse one client for every table in one BigQuery project."""
        client = AsyncMock()
        create = AsyncMock(return_value=client)
        monkeypatch.setattr(bigquery_clients.BigQuery, "create", create)
        source = BigQuerySource()

        assert await source.client_for("project.dataset.one") is client
        assert await source.client_for("project.dataset.two") is client
        create.assert_awaited_once_with("project")

        await source.close()
        client.close.assert_awaited_once()
        assert source.clients == {}

    @pytest.mark.parametrize(
        "reference",
        ["project.dataset", "project.dataset.table.extra", "not a reference"],
    )
    def test_rejects_an_invalid_table_reference(self, reference: str) -> None:
        """Reject references outside the BigQuery project.dataset.table format."""
        with pytest.raises(
            ValueError, match=exactly(f"Invalid BigQuery table reference: {reference}")
        ):
            BigQuerySource().validate(reference)
