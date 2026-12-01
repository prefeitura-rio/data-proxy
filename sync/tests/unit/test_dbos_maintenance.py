"""Periodic maintenance uses the same catalog writer partitions as publication."""

from datetime import UTC, datetime
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest
from dbos import error as dbos_error

from sync.dbos import workflows
from sync.models import LoadedConfig, SchemaConfig, SyncConfig
from tests.fixtures.types import RecordedOptions
from tests.helpers.dbos import workflow_body


def config(*schemas: str) -> LoadedConfig:
    """Build the current configuration without data changes."""
    return LoadedConfig(
        revision="r",
        document=SyncConfig(
            schemas={schema: SchemaConfig() for schema in schemas}
        ).model_dump_json(),
    )


async def test_keeps_one_half_hour_schedule_without_a_sync_schema(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(workflows, "load_sync_config", AsyncMock(return_value=config()))
    monkeypatch.setattr(
        workflows.DBOS,
        "list_schedules_async",
        AsyncMock(side_effect=[[], [{"schedule_name": "ducklake-maintenance"}]]),
    )
    create = AsyncMock()
    monkeypatch.setattr(workflows.DBOS, "create_schedule_async", create)

    await workflow_body(workflows.reconcile_schedules)()
    await workflow_body(workflows.reconcile_schedules)()

    create.assert_awaited_once_with(
        schedule_name="ducklake-maintenance",
        workflow_fn=workflows.run_maintenance,
        schedule="*/30 * * * *",
        context=None,
        queue_name="schedules",
    )


async def test_dispatches_idle_schemas_on_their_publish_partitions(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(
        workflows, "load_sync_config", AsyncMock(return_value=config("one", "two"))
    )
    options: list[dict[str, object]] = []
    enqueued: list[tuple[str, object, tuple[object, ...]]] = []

    async def enqueue(queue: str, workflow: object, *args: object) -> SimpleNamespace:
        options.append(dict(RecordedOptions.active))
        enqueued.append((queue, workflow, args))
        return SimpleNamespace()

    monkeypatch.setattr(workflows, "SetEnqueueOptions", RecordedOptions)
    monkeypatch.setattr(workflows.DBOS, "enqueue_workflow_async", enqueue)

    await workflow_body(workflows.run_maintenance)(datetime.now(UTC), None)

    assert enqueued == [
        ("publish", workflows.maintain_schema, ("one",)),
        ("publish", workflows.maintain_schema, ("two",)),
    ]
    assert options == [
        {"queue_partition_key": "one", "deduplication_id": "maintenance:one"},
        {"queue_partition_key": "two", "deduplication_id": "maintenance:two"},
    ]


async def test_a_pending_schema_does_not_prevent_dispatch_of_other_schemas(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(
        workflows, "load_sync_config", AsyncMock(return_value=config("one", "two"))
    )
    enqueue = AsyncMock(
        side_effect=[
            dbos_error.DBOSQueueDeduplicatedError(
                "pending", "publish", "maintenance:one"
            ),
            None,
        ]
    )
    monkeypatch.setattr(workflows.DBOS, "enqueue_workflow_async", enqueue)
    monkeypatch.setattr(workflows, "SetEnqueueOptions", RecordedOptions)

    await workflow_body(workflows.run_maintenance)(datetime.now(UTC), None)

    assert enqueue.await_count == 2
    assert enqueue.await_args is not None
    assert enqueue.await_args.args == ("publish", workflows.maintain_schema, "two")


@pytest.mark.parametrize("exists", [True, False], ids=["existing", "uninitialized"])
async def test_maintains_only_existing_catalogs(
    monkeypatch: pytest.MonkeyPatch, exists: bool
) -> None:
    loaded = config("one")
    monkeypatch.setattr(workflows, "load_sync_config", AsyncMock(return_value=loaded))
    monkeypatch.setattr(workflows, "catalog_exists", AsyncMock(return_value=exists))
    maintain = AsyncMock()
    monkeypatch.setattr(workflows, "apply_ducklake_maintenance", maintain)

    await workflow_body(workflows.maintain_schema)("one")

    if exists:
        maintain.assert_awaited_once_with("one", loaded.document)
    else:
        maintain.assert_not_awaited()


async def test_skips_a_schema_removed_while_maintenance_waited(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(workflows, "load_sync_config", AsyncMock(return_value=config()))
    maintain = AsyncMock()
    monkeypatch.setattr(workflows, "apply_ducklake_maintenance", maintain)

    await workflow_body(workflows.maintain_schema)("gone")

    maintain.assert_not_awaited()


async def test_a_catalog_failure_remains_a_failed_workflow(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(
        workflows, "load_sync_config", AsyncMock(return_value=config("one"))
    )
    monkeypatch.setattr(workflows, "catalog_exists", AsyncMock(return_value=True))
    monkeypatch.setattr(
        workflows,
        "apply_ducklake_maintenance",
        AsyncMock(side_effect=RuntimeError("storage unavailable")),
    )

    with pytest.raises(RuntimeError, match="storage unavailable"):
        await workflow_body(workflows.maintain_schema)("one")
