import pytest

from sync.sources.bigquery.source import BigQuerySource
from sync.sources.registry import sources
from sync.sources.source import Sources
from tests.helpers.core import exactly


class TestSources:
    def test_rejects_unsupported_bigquery_settings(self) -> None:
        """Reject settings that BigQuery does not define."""
        with pytest.raises(ValueError, match="Extra inputs are not permitted"):
            sources.configure("bigquery", {"location": "southamerica-east1"})

    def test_preserves_registered_metadata_and_isolates_clients(self) -> None:
        """Configure a fresh source without replacing registered metadata."""
        registered = BigQuerySource(name="bq-alt", load="LOAD alternate")
        registry = Sources().register([registered])

        first = registry.configure("bq-alt", None)
        second = registry.configure("bq-alt", None)

        assert isinstance(first, BigQuerySource)
        assert isinstance(second, BigQuerySource)
        assert first.name == "bq-alt"
        assert first.load == "LOAD alternate"
        assert first is not registered
        assert second is not first
        assert second.clients is not first.clients

    def test_rejects_duplicate_source_names(self) -> None:
        """Require each configured source type to have one definition."""
        registry = Sources()
        registry.register([BigQuerySource()])

        with pytest.raises(
            ValueError, match=exactly("source already registered: bigquery")
        ):
            registry.register([BigQuerySource()])

    def test_rejects_an_unknown_source(self) -> None:
        """Report every known source for an invalid lookup."""
        registry = Sources().register([BigQuerySource()])

        with pytest.raises(
            ValueError,
            match=exactly("unknown source: missing (known sources: bigquery)"),
        ):
            registry.configure("missing", {})
