"""The read backend list is independent of the schema ingestion source."""

import pytest
from pydantic import ValidationError

from sync.models import (
    FullTable,
    PartitionedTable,
    ProjectConfig,
    SchemaConfig,
    SyncConfig,
)


def test_defaults_to_ducklake() -> None:
    table = FullTable(name="p.d.orders")
    assert [entry.model_dump(exclude_none=True) for entry in table.backends] == [
        {"backend": "duckdb", "source": "ducklake", "coverage": "synced"}
    ]


def test_keeps_ingestion_source_separate_from_read_backends() -> None:
    table = FullTable.model_validate(
        {
            "name": "p.d.orders",
            "backends": [{"backend": "crm", "reference": "orders"}],
        }
    )
    config = SyncConfig(
        projects={
            "default": ProjectConfig(
                schemas={"app": SchemaConfig(connection="test", tables=[table])}
            )
        }
    )
    resolved = config.schemas["default__app"].tables[0]
    assert resolved.resolved_connection == "test"
    assert resolved.backends[0].backend == "crm"
    assert resolved.backends[0].reference == "orders"


@pytest.mark.parametrize(
    "entries",
    [
        pytest.param([], id="empty-list"),
        pytest.param([{"backend": "duckdb"}], id="duckdb-without-source"),
        pytest.param([{"backend": "bad;sql"}], id="invalid-backend-name"),
        pytest.param([{"backend": "duckdb", "source": ""}], id="empty-source-name"),
        pytest.param([{"backend": "crm", "reference": ""}], id="empty-reference"),
        pytest.param([{"backend": "crm", "unknown": True}], id="unknown-entry-field"),
    ],
)
def test_rejects_invalid_backend_lists(entries: list[dict[str, object]]) -> None:
    with pytest.raises(ValidationError):
        FullTable.model_validate({"name": "p.d.orders", "backends": entries})


@pytest.mark.parametrize("model", [FullTable, PartitionedTable])
def test_rejects_the_removed_fallback_flag(
    model: type[FullTable] | type[PartitionedTable],
) -> None:
    with pytest.raises(ValidationError, match="fallback"):
        model.model_validate({"name": "p.d.orders", "fallback": True})


def test_duckdb_source_accepts_a_connection_name() -> None:
    table = FullTable.model_validate(
        {
            "name": "p.d.orders",
            "backends": [{"backend": "duckdb", "source": "My-BQ.Connection"}],
        }
    )
    assert table.backends[0].source == "My-BQ.Connection"


def test_custom_backend_can_declare_a_source() -> None:
    table = FullTable.model_validate(
        {"name": "p.d.orders", "backends": [{"backend": "crm", "source": "orders"}]}
    )
    assert table.backends[0].source == "orders"
