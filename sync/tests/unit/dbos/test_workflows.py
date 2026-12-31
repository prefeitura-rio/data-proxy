import inspect
from datetime import UTC, datetime
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest

from dbos import DBOS
from dbos import error as dbos_error
from sync.constants import PUBLISH_QUEUE
from sync.dbos import workflows
from sync.models import (
    DumpResult,
    DumpStatus,
    LoadedConfig,
    ProjectConfig,
    SchemaConfig,
    SyncConfig,
    SyncPlan,
    SyncScope,
    SyncWork,
)
from sync.settings import settings
from tests.fixtures.types import (
    Calls,
    RecordedOptions,
)
from tests.helpers.core import exactly
from tests.helpers.dbos import (
    enqueue_label,
    publish,
    run_sync,
    stored_schedule,
    stub_sync_run,
    workflow_body,
)
from tests.helpers.state import DOCUMENT, dump_task


class TestRunSyncReloadsPostgrest:
    """run_sync reloads PostgREST once, only when the view set changed."""

    @pytest.mark.parametrize(
        ("postgrest_reload_required", "snapshot_id", "expected"),
        [
            pytest.param(False, None, [], id="nothing-changed"),
            pytest.param(False, 7, [], id="snapshot-published-without-view-change"),
            pytest.param(
                True, None, ["reload_postgrest"], id="view-change-without-snapshot"
            ),
            pytest.param(True, 7, ["reload_postgrest"], id="snapshot-and-view-change"),
        ],
    )
    @pytest.mark.asyncio
    async def test_reloads_postgrest_only_after_a_view_change(
        self,
        monkeypatch: pytest.MonkeyPatch,
        postgrest_reload_required: bool,
        snapshot_id: int | None,
        expected: list[str],
    ) -> None:
        calls, events = stub_sync_run(
            monkeypatch,
            postgrest_reload_required=postgrest_reload_required,
            snapshot_id=snapshot_id,
        )

        await run_sync()

        assert calls == expected
        assert events == ["enqueue:default__app", "wait:default__app"]

    @pytest.mark.asyncio
    async def test_waits_for_every_schema_publisher_before_it_reloads(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Wait for both publishers, then reload once."""
        calls, events = stub_sync_run(
            monkeypatch,
            postgrest_reload_required=True,
            snapshot_ids={"default__one": 3, "default__two": None},
            plans=[
                SyncPlan(schema_name="default__one"),
                SyncPlan(schema_name="default__two"),
            ],
        )

        await run_sync()

        assert calls == ["reload_postgrest"]
        assert events == [
            "enqueue:default__one",
            "enqueue:default__two",
            "wait:default__one",
            "wait:default__two",
        ]

    @pytest.mark.asyncio
    async def test_gives_the_cached_answers_of_the_planned_schemas_a_new_key(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Only the schemas of the plans change, so the cache of another schema survives the run."""
        stub_sync_run(
            monkeypatch,
            postgrest_reload_required=False,
            snapshot_id=None,
            plans=[
                SyncPlan(schema_name="default__two"),
                SyncPlan(schema_name="default__one"),
            ],
        )
        finalize = AsyncMock()
        monkeypatch.setattr(workflows, "finalize_run", finalize)

        await run_sync()

        finalize.assert_awaited_once_with(["default__one", "default__two"])

    @pytest.mark.asyncio
    async def test_enqueues_all_dumps_before_waiting_for_results(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Queue every dump child workflow before durable fan-in starts."""
        first = dump_task(table="p.d.first")
        second = dump_task(table="p.d.second")
        calls, events = stub_sync_run(
            monkeypatch,
            postgrest_reload_required=False,
            snapshot_id=None,
            tasks=[first, second],
        )

        await run_sync()

        assert calls == []
        assert events == [
            "enqueue:p.d.first",
            "enqueue:p.d.second",
            "wait:p.d.first",
            "wait:p.d.second",
            "enqueue:default__app",
            "wait:default__app",
        ]


class TestRunSyncRecordsItsScope:
    """The run tells the database which schemas it covers, so the console can scope it."""

    async def test_records_an_unchanged_scheduled_schema(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        stub_sync_run(monkeypatch, postgrest_reload_required=False, snapshot_id=None)
        monkeypatch.setattr(
            workflows,
            "build_sync_work",
            AsyncMock(return_value=SyncWork(plans=[], tasks=[])),
        )
        record = AsyncMock()
        monkeypatch.setattr(workflows, "record_scope", record)

        await run_sync({"schemas": ["default__app"]})

        record.assert_awaited_once_with("run", ["default__app"], [])

    @pytest.mark.asyncio
    async def test_records_the_schemas_of_the_plans_and_each_dump_task(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """One row for each schema of the run, and one for each dump task with its table."""
        stub_sync_run(
            monkeypatch,
            postgrest_reload_required=False,
            snapshot_id=None,
            plans=[
                SyncPlan(schema_name="default__app"),
                SyncPlan(schema_name="default__other"),
            ],
            tasks=[dump_task(table="p.d.first"), dump_task(table="p.d.second")],
        )
        record = AsyncMock()
        monkeypatch.setattr(workflows, "record_scope", record)

        await run_sync()

        assert record.await_count == 2
        assert record.await_args_list[0].args == (
            "run",
            ["default__app", "default__one", "default__other", "default__two"],
            [],
        )
        record.assert_awaited_with(
            "run",
            ["default__app", "default__other"],
            [
                ("workflow:p.d.first", "default__app", "p.d.first"),
                ("workflow:p.d.second", "default__app", "p.d.second"),
            ],
        )


class TestRunSyncUsesOneConfig:
    """run_sync loads the config once and hands the same document to every step."""

    @pytest.mark.asyncio
    async def test_hands_the_loaded_document_to_planning_seeding_and_publishing(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Pass the document that the first step returned, never a second copy."""
        plan = SyncPlan(schema_name="default__app")
        publishes: list[tuple[str, object]] = []
        stub_sync_run(
            monkeypatch,
            postgrest_reload_required=False,
            snapshot_id=None,
            publishes=publishes,
        )
        load = AsyncMock(return_value=LoadedConfig(revision="9", document=DOCUMENT))
        build = AsyncMock(return_value=SyncWork(plans=[plan], tasks=[]))
        seed = AsyncMock(return_value=False)
        monkeypatch.setattr(workflows, "load_sync_config", load)
        monkeypatch.setattr(workflows, "build_sync_work", build)
        monkeypatch.setattr(workflows, "seed_schemas", seed)

        await run_sync()

        load.assert_awaited_once_with()
        build.assert_awaited_once_with("run", DOCUMENT, SyncScope())
        seed.assert_awaited_once_with([plan], DOCUMENT)

    @pytest.mark.asyncio
    async def test_gives_each_publisher_only_its_own_schema_and_failed_paths(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """A schema with many tables must not make the input of every other publisher big."""
        stub_sync_run(
            monkeypatch,
            postgrest_reload_required=False,
            plans=[
                SyncPlan(schema_name="default__one"),
                SyncPlan(schema_name="default__two"),
            ],
            tasks=[
                dump_task(table="default__one.t").model_copy(
                    update={"target_schema": "default__one"}
                ),
                dump_task(table="default__two.t").model_copy(
                    update={"target_schema": "default__two"}
                ),
            ],
        )
        published: dict[str, tuple[object, object]] = {}

        async def enqueue(
            queue: str, workflow: object, *args: object
        ) -> SimpleNamespace:
            label = enqueue_label(workflow, args)
            outcome: DumpResult | None = None

            if workflow is workflows.publish_schema:
                published[label] = (args[2], args[3])
            elif label == "default__one.t":
                outcome = DumpResult(
                    status=DumpStatus.FAILURE, failed_paths={"s3://b/one"}
                )
            else:
                outcome = DumpResult()

            return SimpleNamespace(
                get_result=AsyncMock(return_value=outcome), workflow_id=label
            )

        monkeypatch.setattr(workflows.DBOS, "enqueue_workflow_async", enqueue)

        await run_sync()

        assert {name: failed for name, (failed, _) in published.items()} == {
            "default__one": {"s3://b/one"},
            "default__two": set(),
        }
        document = published["default__one"][1]
        assert isinstance(document, str)
        assert set(SyncConfig.model_validate_json(document).schemas) == {"default__one"}

    @pytest.mark.asyncio
    async def test_plans_only_the_scope_of_an_on_demand_run(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Hand the scope of the request to planning, and the whole document to seeding."""
        plan = SyncPlan(schema_name="default__app")
        stub_sync_run(monkeypatch, postgrest_reload_required=False, snapshot_id=None)
        build = AsyncMock(return_value=SyncWork(plans=[plan], tasks=[]))
        seed = AsyncMock(return_value=False)
        monkeypatch.setattr(workflows, "build_sync_work", build)
        monkeypatch.setattr(workflows, "seed_schemas", seed)

        await run_sync({"schemas": ["default__app"], "tables": ["default__other.t"]})

        build.assert_awaited_once_with(
            "run",
            DOCUMENT,
            SyncScope(schemas=["default__app"], tables=["default__other.t"]),
        )
        seed.assert_awaited_once_with([plan], DOCUMENT)

    @pytest.mark.asyncio
    async def test_publishes_every_schema_on_one_queue_partitioned_by_its_name(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Use the publish queue, so a schema added later needs no new queue."""
        publishes: list[tuple[str, object]] = []
        stub_sync_run(
            monkeypatch,
            postgrest_reload_required=False,
            snapshot_ids={"default__one": None, "default__two": None},
            plans=[
                SyncPlan(schema_name="default__one"),
                SyncPlan(schema_name="default__two"),
            ],
            publishes=publishes,
        )

        await run_sync()

        assert publishes == [
            (PUBLISH_QUEUE, "default__one"),
            (PUBLISH_QUEUE, "default__two"),
        ]


class TestRunSyncWithoutChanges:
    """A run that plans nothing still reconciles the serving views of its scope."""

    @pytest.mark.asyncio
    @pytest.mark.parametrize("reload_required", [True, False])
    async def test_reconciles_the_views_and_reloads_postgrest_only_when_they_changed(
        self, monkeypatch: pytest.MonkeyPatch, reload_required: bool
    ) -> None:
        """Reconcile with the loaded document and the scope, and skip dump, publish and finalize."""
        calls, events = stub_sync_run(
            monkeypatch, postgrest_reload_required=False, snapshot_id=None
        )
        monkeypatch.setattr(
            workflows,
            "build_sync_work",
            AsyncMock(return_value=SyncWork(plans=[], tasks=[])),
        )
        reconcile = AsyncMock(return_value=reload_required)
        finalize = AsyncMock()
        monkeypatch.setattr(workflows, "reconcile_idle_schemas", reconcile)
        monkeypatch.setattr(workflows, "finalize_run", finalize)

        await run_sync({"schemas": ["default__app"]})

        reconcile.assert_awaited_once_with(
            DOCUMENT, SyncScope(schemas=["default__app"])
        )
        assert calls == (["reload_postgrest"] if reload_required else [])
        assert events == []
        finalize.assert_not_awaited()


WORKFLOWS = [
    name
    for name, workflow in vars(workflows).items()
    if callable(workflow) and workflow.__module__ == workflows.__name__
]


class TestWorkflowAnnotations:
    """DBOS reads the annotations of a workflow when it runs the workflow."""

    @pytest.mark.parametrize("name", WORKFLOWS)
    def test_every_annotation_names_something_that_exists_at_run_time(
        self, name: str
    ) -> None:
        """An import that only a type checker sees makes the run fail with a NameError."""
        body = workflow_body(getattr(workflows, name))

        assert inspect.get_annotations(body, eval_str=True) is not None


class TestDumpTask:
    """A dump that fails records its failure. A dump that DBOS cancelled records nothing and stays cancelled."""

    @pytest.mark.asyncio
    async def test_returns_the_failure_of_a_dump_that_failed(
        self, monkeypatch: pytest.MonkeyPatch, dump_failure_record: AsyncMock
    ) -> None:
        """The run goes on without the paths of the failed dump."""
        task = dump_task()
        monkeypatch.setattr(
            workflows, "extract_task", AsyncMock(side_effect=RuntimeError("boom"))
        )

        result = await workflow_body(workflows.dump_task)(task)

        assert result.status == DumpStatus.FAILURE
        assert result.failed_paths == task.output_paths
        dump_failure_record.assert_awaited_once_with(task, "RuntimeError: boom")

    @pytest.mark.asyncio
    async def test_records_the_error_that_the_retries_hid(
        self, monkeypatch: pytest.MonkeyPatch, dump_failure_record: AsyncMock
    ) -> None:
        """A dump that fails after its last retry records the last error, not the DBOS message."""
        task = dump_task()
        monkeypatch.setattr(
            workflows,
            "extract_task",
            AsyncMock(
                side_effect=dbos_error.DBOSMaxStepRetriesExceeded(
                    "extract_task", 3, [OSError("HTTP 500 for HTTP PUT")]
                )
            ),
        )

        await workflow_body(workflows.dump_task)(task)

        dump_failure_record.assert_awaited_once_with(
            task, "OSError: HTTP 500 for HTTP PUT"
        )

    @pytest.mark.asyncio
    async def test_raises_the_cancellation_and_records_no_failure(
        self, monkeypatch: pytest.MonkeyPatch, dump_failure_record: AsyncMock
    ) -> None:
        """DBOS raises a cancel as a BaseException, so the generic handler of the dump never sees it."""
        monkeypatch.setattr(
            workflows,
            "extract_task",
            AsyncMock(side_effect=dbos_error.DBOSWorkflowCancelledError("w")),
        )

        with pytest.raises(dbos_error.DBOSWorkflowCancelledError):
            await workflow_body(workflows.dump_task)(dump_task())

        dump_failure_record.assert_not_awaited()


def config(*schemas: str) -> LoadedConfig:
    """Build the current configuration without data changes."""
    return LoadedConfig(
        revision="r",
        document=SyncConfig(
            projects={
                project: ProjectConfig(
                    schemas={
                        schema.split("__", 1)[1]: SchemaConfig(
                            connection="test",
                        )
                        for schema in schemas
                        if schema.split("__", 1)[0] == project
                    }
                )
                for project in {schema.split("__", 1)[0] for schema in schemas}
            }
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
    monkeypatch.setattr(workflows, "publish_swagger_schemas", AsyncMock())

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
        workflows,
        "load_sync_config",
        AsyncMock(return_value=config("default__one", "default__two")),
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
        ("publish", workflows.maintain_schema, ("default__one",)),
        ("publish", workflows.maintain_schema, ("default__two",)),
    ]
    assert options == [
        {"queue_partition_key": "default__one"},
        {"queue_partition_key": "default__two"},
    ]


@pytest.mark.parametrize("exists", [True, False], ids=["existing", "uninitialized"])
async def test_maintains_only_existing_catalogs(
    monkeypatch: pytest.MonkeyPatch, exists: bool
) -> None:
    loaded = config("default__one")
    monkeypatch.setattr(workflows, "load_sync_config", AsyncMock(return_value=loaded))
    monkeypatch.setattr(workflows, "catalog_exists", AsyncMock(return_value=exists))
    maintain = AsyncMock()
    monkeypatch.setattr(workflows, "apply_ducklake_maintenance", maintain)

    await workflow_body(workflows.maintain_schema)("default__one")

    if exists:
        maintain.assert_awaited_once_with("default__one", loaded.document)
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
        workflows, "load_sync_config", AsyncMock(return_value=config("default__one"))
    )
    monkeypatch.setattr(workflows, "catalog_exists", AsyncMock(return_value=True))
    monkeypatch.setattr(
        workflows,
        "apply_ducklake_maintenance",
        AsyncMock(side_effect=RuntimeError("storage unavailable")),
    )

    with pytest.raises(RuntimeError, match="storage unavailable"):
        await workflow_body(workflows.maintain_schema)("default__one")


class TestControlWorkflows:
    """The workflows that the console enqueues to cancel or resume a run, and to pause or resume a schedule."""

    @pytest.mark.asyncio
    async def test_resume_run_resumes_the_run(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """resume_run puts the run back in the sync queue, so the sync concurrency still applies."""
        resume = AsyncMock()
        monkeypatch.setattr(DBOS, "resume_workflow_async", resume)

        await workflow_body(workflows.resume_run)("run-1")

        resume.assert_awaited_once_with("run-1", queue_name="sync")


class TestScheduleWorkflows:
    """The workflows that keep one schedule for each schema, and that change the cron of one."""

    @staticmethod
    def stub_dbos(
        monkeypatch: pytest.MonkeyPatch,
        stored: list[dict[str, object]],
        refused_cron: str | None = None,
    ) -> list[tuple[str, str | dict[str, object]]]:
        """Replace the schedule calls of DBOS with a record of what the workflow asks.

        A create with the refused cron raises, as DBOS does for a cron that it cannot read.
        """
        calls: list[tuple[str, str | dict[str, object]]] = []

        async def list_schedules(**_: object) -> list[dict[str, object]]:
            return [{"schedule_name": "ducklake-maintenance"}, *stored]

        async def create_schedule(**fields: object) -> None:
            calls.append(("create", fields))

        async def delete_schedule(name: str) -> None:
            calls.append(("delete", name))

        monkeypatch.setattr(DBOS, "list_schedules_async", list_schedules)
        monkeypatch.setattr(DBOS, "create_schedule_async", create_schedule)
        monkeypatch.setattr(DBOS, "delete_schedule_async", delete_schedule)

        def get_schedule(name: str) -> dict[str, object] | None:
            return next((s for s in stored if s["schedule_name"] == name), None)

        def create_schedule_sync(**fields: object) -> None:
            calls.append(("create", fields))

            if fields["schedule"] == refused_cron:
                raise dbos_error.DBOSException("refused")

        def delete_schedule_sync(name: str) -> None:
            calls.append(("delete", name))

        def pause_schedule(name: str) -> None:
            calls.append(("pause", name))

        monkeypatch.setattr(DBOS, "get_schedule", get_schedule)
        monkeypatch.setattr(DBOS, "create_schedule", create_schedule_sync)
        monkeypatch.setattr(DBOS, "delete_schedule", delete_schedule_sync)
        monkeypatch.setattr(DBOS, "pause_schedule", pause_schedule)
        monkeypatch.setattr(workflows, "publish_swagger_schemas", AsyncMock())
        return calls

    @staticmethod
    def stub_config(monkeypatch: pytest.MonkeyPatch, schemas: list[str]) -> None:
        """Make the workflow read a configuration with these schemas."""
        document = config(*schemas).document
        monkeypatch.setattr(
            workflows,
            "load_sync_config",
            AsyncMock(return_value=LoadedConfig(revision="r", document=document)),
        )

    @pytest.mark.parametrize(
        "schemas",
        [[], ["sales__orders", "hr__people"]],
        ids=["no-schemas", "existing-schedules"],
    )
    async def test_reconcile_publishes_schemas_without_waiting_for_a_sync(
        self, monkeypatch: pytest.MonkeyPatch, schemas: list[str]
    ) -> None:
        """Startup restores the Swagger list even when no schedule needs a change."""
        calls = self.stub_dbos(
            monkeypatch, [stored_schedule(f"sync-{schema}") for schema in schemas]
        )
        loaded = config(*schemas)
        monkeypatch.setattr(
            workflows, "load_sync_config", AsyncMock(return_value=loaded)
        )
        publish = AsyncMock()
        monkeypatch.setattr(workflows, "publish_swagger_schemas", publish)

        await workflow_body(workflows.reconcile_schedules)()

        publish.assert_awaited_once_with(loaded.document)
        assert calls == []

    async def test_reconcile_reports_a_failed_schema_publication(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """A failed ConfigMap update must not look like a successful reconciliation."""
        self.stub_dbos(monkeypatch, [stored_schedule("sync-default__hr")])
        self.stub_config(monkeypatch, ["default__hr"])
        monkeypatch.setattr(
            workflows,
            "publish_swagger_schemas",
            AsyncMock(side_effect=RuntimeError("ConfigMap update failed")),
        )

        with pytest.raises(RuntimeError, match="ConfigMap update failed"):
            await workflow_body(workflows.reconcile_schedules)()

    async def test_reconcile_makes_a_schedule_for_a_schema_that_has_none(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """A new schema runs at the default cron, for its own tables, in the queue of the sync runs."""
        calls = self.stub_dbos(monkeypatch, [stored_schedule("sync-default__hr")])
        self.stub_config(monkeypatch, ["default__hr", "default__sales"])
        monkeypatch.setattr(settings, "SYNC_SCHEDULE", "30 3 * * *")

        await workflow_body(workflows.reconcile_schedules)()

        assert calls == [
            (
                "create",
                {
                    "schedule_name": "sync-default__sales",
                    "workflow_fn": workflows.run_sync,
                    "schedule": "30 3 * * *",
                    "context": {"schemas": ["default__sales"], "tables": []},
                    "queue_name": "sync",
                },
            )
        ]

    async def test_reconcile_removes_only_the_schedule_of_a_removed_schema(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Delete what no schema needs, and keep the schedule that matches."""
        calls = self.stub_dbos(
            monkeypatch,
            [
                stored_schedule("sync"),
                stored_schedule("sync-default__hr"),
                stored_schedule("sync-default__gone"),
            ],
        )
        self.stub_config(monkeypatch, ["default__hr"])

        await workflow_body(workflows.reconcile_schedules)()

        assert calls == [("delete", "sync-default__gone")]

    async def test_reconcile_changes_nothing_when_the_schedules_match(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Keep the cron and the paused state that a user set."""
        calls = self.stub_dbos(
            monkeypatch,
            [
                stored_schedule(
                    "sync-default__hr", schedule="1 1 * * *", status="PAUSED"
                )
            ],
        )
        self.stub_config(monkeypatch, ["default__hr"])

        await workflow_body(workflows.reconcile_schedules)()

        assert calls == []

    async def test_reconcile_fails_when_a_schedule_cannot_be_created(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """A real error is not a warning, so the workflow shows it."""
        self.stub_dbos(monkeypatch, [])
        self.stub_config(monkeypatch, ["default__hr"])

        async def refuse(**_: object) -> None:
            raise RuntimeError("Invalid cron schedule")

        monkeypatch.setattr(DBOS, "create_schedule_async", refuse)

        with pytest.raises(RuntimeError, match="Invalid cron schedule"):
            await workflow_body(workflows.reconcile_schedules)()

    def test_set_schedule_replaces_the_cron_and_keeps_the_rest(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """The new schedule has the same name, context and queue, and the new cron."""
        stored = stored_schedule("sync-default__hr", cron_timezone="America/Sao_Paulo")
        calls = self.stub_dbos(monkeypatch, [stored])

        workflow_body(workflows.set_schedule)("sync-default__hr", "30 3 * * 1")

        assert calls == [
            ("delete", "sync-default__hr"),
            (
                "create",
                {
                    "schedule_name": "sync-default__hr",
                    "workflow_fn": workflows.run_sync,
                    "schedule": "30 3 * * 1",
                    "context": {"schemas": ["default__hr"], "tables": []},
                    "queue_name": "sync",
                    "cron_timezone": "America/Sao_Paulo",
                    "automatic_backfill": False,
                },
            ),
        ]

    def test_set_schedule_keeps_a_paused_schedule_paused(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """A new schedule starts active, so the workflow pauses it again."""
        calls = self.stub_dbos(
            monkeypatch, [stored_schedule("sync-default__hr", status="PAUSED")]
        )

        workflow_body(workflows.set_schedule)("sync-default__hr", "30 3 * * 1")

        assert [kind for kind, _ in calls] == ["delete", "create", "pause"]

    def test_set_schedule_puts_the_old_schedule_back_when_dbos_refuses_the_cron(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """A refused create must not leave the schema without a schedule, or without its pause."""
        calls = self.stub_dbos(
            monkeypatch,
            [stored_schedule("sync-default__hr", status="PAUSED")],
            refused_cron="30 3 * * 1",
        )

        with pytest.raises(dbos_error.DBOSException, match="refused"):
            workflow_body(workflows.set_schedule)("sync-default__hr", "30 3 * * 1")

        assert [kind for kind, _ in calls] == ["delete", "create", "create", "pause"]
        assert [
            fields["schedule"] for _, fields in calls if isinstance(fields, dict)
        ] == ["30 3 * * 1", "0 2 * * *"]

    @pytest.mark.parametrize(
        "cron,accepted",
        [
            ("0 2 * * *", True),
            ("*/30 0 2 * * *", True),
            ("0 2 * * mon", True),
            ("0 2 * *", False),
            ("61 2 * * *", False),
            ("0 2 * * ;", False),
            ("", False),
            ("@daily", True),
        ],
        ids=[
            "five-fields",
            "seconds-first",
            "day-name",
            "four-fields",
            "minute-out-of-range",
            "bad-character",
            "empty",
            "native-alias",
        ],
    )
    def test_set_schedule_delegates_parser_decisions(
        self, monkeypatch: pytest.MonkeyPatch, cron: str, accepted: bool
    ) -> None:
        calls = self.stub_dbos(
            monkeypatch,
            [stored_schedule("sync-default__hr", status="PAUSED")],
            refused_cron=None if accepted else cron,
        )
        if accepted:
            workflow_body(workflows.set_schedule)("sync-default__hr", cron)
            assert [kind for kind, _ in calls] == ["delete", "create", "pause"]
        else:
            with pytest.raises(dbos_error.DBOSException, match="refused"):
                workflow_body(workflows.set_schedule)("sync-default__hr", cron)
            assert [
                fields["schedule"] for _, fields in calls if isinstance(fields, dict)
            ] == [cron, "0 2 * * *"]
            assert [kind for kind, _ in calls] == [
                "delete",
                "create",
                "create",
                "pause",
            ]

    def test_set_schedule_refuses_a_missing_schedule_before_deletion(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        calls = self.stub_dbos(monkeypatch, [stored_schedule("sync-default__hr")])
        with pytest.raises(
            ValueError, match=exactly("No such schedule: sync-default__gone")
        ):
            workflow_body(workflows.set_schedule)("sync-default__gone", "30 3 * * 1")
        assert calls == []


class TestRunProvision:
    """The provision Job, made from the CronJob template of the chart."""

    async def test_the_workflow_publishes_the_schemas_after_it_provisions(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """provision_schemas gives the Swagger UI page the schemas that the console lists, after the Job made them."""
        events: list[str] = []
        monkeypatch.setattr(
            workflows,
            "run_provision",
            AsyncMock(side_effect=lambda: events.append("provision")),
        )
        monkeypatch.setattr(
            workflows,
            "load_sync_config",
            AsyncMock(return_value=LoadedConfig(revision="r", document=DOCUMENT)),
        )
        monkeypatch.setattr(workflows, "cleanup_s3_credentials", AsyncMock())

        async def publish(document: str) -> None:
            events.append(document)

        monkeypatch.setattr(workflows, "publish_swagger_schemas", publish)

        await workflow_body(workflows.provision_schemas)()

        assert events == ["provision", DOCUMENT]

    async def test_the_workflow_provisions_and_then_removes_stale_credentials(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """provision_schemas provisions, and then drops the S3 credentials of the schemas that left the console."""
        events: list[str] = []
        monkeypatch.setattr(
            workflows,
            "run_provision",
            AsyncMock(side_effect=lambda: events.append("provision")),
        )
        monkeypatch.setattr(
            workflows,
            "load_sync_config",
            AsyncMock(return_value=LoadedConfig(revision="r", document=DOCUMENT)),
        )

        async def cleanup(document: str) -> list[str]:
            events.append(document)
            return []

        monkeypatch.setattr(workflows, "cleanup_s3_credentials", cleanup)
        monkeypatch.setattr(workflows, "publish_swagger_schemas", AsyncMock())

        await workflow_body(workflows.provision_schemas)()

        assert events == ["provision", DOCUMENT]

    async def test_the_sync_workflow_provisions_first(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """A sync run starts with the same call, so that a lost event or a drift heals before the run plans."""
        _, events = stub_sync_run(monkeypatch, postgrest_reload_required=False)
        monkeypatch.setattr(
            workflows,
            "run_provision",
            AsyncMock(side_effect=lambda: events.append("provision")),
        )

        await run_sync()

        assert events[0] == "provision"


class TestPublishSchemaOrder:
    async def test_maintains_the_schema_after_the_snapshot_and_returns_it(
        self, calls: Calls
    ) -> None:
        """Maintain the schema after the snapshot, and return the snapshot that the maintenance gives."""
        snapshot_id = await publish(SyncPlan(schema_name="default__app"))

        assert calls.names == [
            "commit_ducklake_snapshot",
            "apply_ducklake_maintenance",
        ]
        assert snapshot_id == 45

    async def test_returns_no_snapshot_when_nothing_was_published(
        self, calls: Calls
    ) -> None:
        calls.snapshot_id = None

        assert await publish(SyncPlan(schema_name="default__app")) is None
        assert "apply_ducklake_maintenance" not in calls.names

    async def test_returns_the_published_snapshot_when_maintenance_fails(
        self, calls: Calls
    ) -> None:
        calls.maintenance_error = RuntimeError("boom")

        snapshot_id = await publish(SyncPlan(schema_name="default__app"))

        assert calls.names[-1] == "apply_ducklake_maintenance"
        assert snapshot_id == 42
