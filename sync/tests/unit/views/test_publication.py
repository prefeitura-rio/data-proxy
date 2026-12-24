"""Publication replaces generated per-table readers with one owner-only SQL call."""

from unittest.mock import AsyncMock, MagicMock

import pytest

from sync.models import FullTable
from sync.templates import render_template
from sync.views import mappings, stages


def test_publication_uses_source_types_and_read_backends() -> None:
    table = FullTable.model_validate(
        {
            "name": "p.d.orders",
            "resolved_source": "bigquery",
            "backends": [{"backend": "crm", "reference": "orders"}],
        }
    )
    parameters = mappings.publication_mapping(
        "app", table, [("payload", "VARIANT")], "sub"
    )
    statement = render_template("postgres/publish", {})
    assert "data_proxy.publish(" in statement
    assert "%(definition)s::jsonb" in statement
    definition = parameters["definition"]
    assert '"type": "jsonb"' in definition
    assert '"source_type": "VARIANT"' in definition
    assert '"backend": "crm"' in definition
    assert '"reference": "orders"' in definition
    assert "read_function" not in definition
    assert "aggregate_function" not in definition


async def test_reconciliation_executes_only_publication(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    executor = AsyncMock()
    monkeypatch.setattr(stages, "Executor", MagicMock(return_value=executor))
    await stages.create_table_views(
        AsyncMock(),
        "app",
        FullTable(name="p.d.orders", resolved_source="bigquery"),
        [("id", "BIGINT")],
        None,
    )
    assert executor.execute.await_count == 1
    assert executor.execute.await_args.args[0] == "postgres/publish"


def test_backend_changes_update_only_the_serving_signature() -> None:
    first = FullTable(name="p.d.orders", resolved_source="bigquery")
    second = FullTable.model_validate(
        {
            "name": "p.d.orders",
            "resolved_source": "bigquery",
            "backends": [{"backend": "crm", "reference": "orders"}],
        }
    )
    assert first.config_signature_fields() == second.config_signature_fields()
    assert mappings.serving_definition_signature(
        "app", first, [("id", "BIGINT")], None
    ) != mappings.serving_definition_signature("app", second, [("id", "BIGINT")], None)
