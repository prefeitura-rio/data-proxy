from os import environ
from pathlib import Path

import pytest
from google.auth.exceptions import DefaultCredentialsError

from sync.sources.bigquery.source import BigQuerySource
from sync.sources.connections import Connection
from sync.templates import to_sql
from tests.helpers.core import exactly


class TestBigQuerySource:
    """BigQuery adapter contract tests."""

    def test_prepares_a_named_secret_and_explicit_read_only_catalog(self) -> None:
        """Bind the key path to this connection, not a global credential setting."""
        source = BigQuerySource().configure(
            "primary",
            Connection(type="bigquery", credentials_directory=Path("/sources/primary")),
        )
        catalog = source.catalog("project.dataset.table")
        sql = source.prepare("project.dataset.table").as_string(None)
        assert "SERVICE_ACCOUNT_PATH '/sources/primary/key.json'" in sql
        assert f'AS "{catalog}" (TYPE bigquery, READ_ONLY, SECRET "{catalog}")' in sql
        assert (
            to_sql(source.scan("project.dataset.table"))
            == f'"{catalog}"."dataset"."table"'
        )

    def test_connections_do_not_share_a_catalog_for_the_same_project(self) -> None:
        """Keep two credentials for one project isolated."""
        first = BigQuerySource().configure("first", Connection(type="bigquery"))
        second = BigQuerySource().configure("second", Connection(type="bigquery"))
        assert first.scan("p.d.t") != second.scan("p.d.t")
        assert "SECRET" not in first.prepare("p.d.t").as_string(None)
        assert "SERVICE_ACCOUNT_PATH" not in first.prepare("p.d.t").as_string(None)

    async def test_sdk_uses_the_connection_key_without_global_fallback(
        self, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Reject the selected malformed key instead of another connection's credentials."""
        directory = tmp_path / "selected"
        directory.mkdir()
        (directory / "key.json").write_text("{}")
        unrelated = str(tmp_path / "unrelated.json")
        monkeypatch.setenv("GOOGLE_APPLICATION_CREDENTIALS", unrelated)
        source = BigQuerySource().configure(
            "selected",
            Connection.model_validate(
                {"type": "bigquery", "credentials_directory": str(directory)}
            ),
        )

        with pytest.raises(DefaultCredentialsError, match="missing fields"):
            await source.client_for("project.dataset.table")

        assert environ["GOOGLE_APPLICATION_CREDENTIALS"] == unrelated
        assert source.clients == {}

    async def test_sdk_requires_the_selected_key_file(self, tmp_path: Path) -> None:
        """Do not replace a missing configured key with workload identity."""
        source = BigQuerySource().configure(
            "missing",
            Connection.model_validate(
                {"type": "bigquery", "credentials_directory": str(tmp_path)}
            ),
        )
        with pytest.raises(FileNotFoundError):
            await source.client_for("project.dataset.table")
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
