import pytest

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
