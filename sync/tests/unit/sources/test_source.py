import pytest

from sync.settings import settings
from sync.sources.bigquery.source import BigQuerySource
from sync.sources.connections import Connection
from sync.sources.source import Sources
from tests.helpers.core import exactly


class TestSources:
    def test_rejects_unsupported_bigquery_settings(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Validate settings with the selected adapter."""
        monkeypatch.setitem(
            settings.connections,
            "invalid",
            Connection(type="bigquery", settings={"location": "southamerica-east1"}),
        )
        registry = Sources().register([BigQuerySource()])
        with pytest.raises(ValueError, match="Extra inputs are not permitted"):
            registry.configure("invalid")

    def test_isolates_connections_of_the_same_type(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Resolve adapters by type and keep connection clients independent."""
        for name in ("first", "second"):
            monkeypatch.setitem(
                settings.connections,
                name,
                Connection.model_validate(
                    {"type": "bigquery", "credentials_directory": f"/sources/{name}"}
                ),
            )
        registry = Sources().register([BigQuerySource()])
        first = registry.configure("first")
        second = registry.configure("second")
        assert isinstance(first, BigQuerySource)
        assert isinstance(second, BigQuerySource)
        assert first.connection == "first"
        assert second.connection == "second"
        assert first.key_path != second.key_path
        assert first.clients is not second.clients

    def test_rejects_duplicate_source_names(self) -> None:
        """Require each adapter type to have one definition."""
        registry = Sources().register([BigQuerySource()])
        with pytest.raises(
            ValueError, match=exactly("source already registered: bigquery")
        ):
            registry.register([BigQuerySource()])

    def test_rejects_an_unknown_connection(self) -> None:
        """Do not interpret an adapter type as a connection name."""
        registry = Sources().register([BigQuerySource()])
        with pytest.raises(ValueError, match=exactly("unknown connection: bigquery")):
            registry.configure("bigquery")

    def test_rejects_an_unknown_type(self, monkeypatch: pytest.MonkeyPatch) -> None:
        """Do not default unsupported connection types to BigQuery."""
        monkeypatch.setitem(
            settings.connections, "unsupported", Connection(type="postgres")
        )
        registry = Sources().register([BigQuerySource()])
        with pytest.raises(ValueError, match="unknown source type: postgres"):
            registry.configure("unsupported")
