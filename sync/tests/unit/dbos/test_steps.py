from collections.abc import AsyncGenerator, Awaitable, Callable
from contextlib import asynccontextmanager
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest
from psycopg import OperationalError
from pydantic import ValidationError

from dbos import error as dbos_error
from sync.dbos import steps, utils, workflows
from sync.duckdb import DuckDB
from sync.ducklake import DuckLakePaths, table_prefix
from sync.models import (
    FullTable,
    LoadedConfig,
    ProjectConfig,
    PublicationResult,
    SchemaConfig,
    SyncConfig,
    SyncPlan,
    SyncScope,
)
from sync.postgres import Postgres
from sync.settings import settings
from sync.state import ScopeRow
from sync.utils import sha256_hex
from tests.fixtures.dbos import CONNECTION
from tests.fixtures.types import (
    Counted,
)
from tests.helpers.core import exactly
from tests.helpers.dbos import (
    workflow_body,
)
from tests.helpers.state import DOCUMENT, dump_task, sync_config


class TestRecordScopeStep:
    """The step stores the scope rows through the application connection."""

    @pytest.mark.asyncio
    async def test_inserts_the_rows_of_the_run_and_its_tasks(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """The run rows have an empty table, and the task rows name theirs."""
        connection = object()
        stored = AsyncMock()

        @asynccontextmanager
        async def connect(dsn: str) -> AsyncGenerator[object]:
            yield connection

        monkeypatch.setattr(Postgres, "connect", connect)
        monkeypatch.setattr(steps, "write_scope", stored)

        await workflow_body(steps.record_scope)(
            "run", ["default__app"], [("task-1", "default__app", "p.d.first")]
        )

        stored.assert_awaited_once_with(
            connection,
            [
                ScopeRow("run", "run", "default__app", ""),
                ScopeRow("task-1", "run", "default__app", "p.d.first"),
            ],
        )


class TestLoadSyncConfig:
    async def test_takes_the_configuration_from_the_database(
        self, stored_sync_config: AsyncMock
    ) -> None:
        """Use the document of the tables, and name its revision by the digest of the text."""
        stored_sync_config.return_value = DOCUMENT

        loaded = await workflow_body(steps.load_sync_config)()

        assert loaded == LoadedConfig(
            revision=sha256_hex(DOCUMENT)[:12], document=DOCUMENT
        )

    async def test_rejects_a_document_that_the_engine_cannot_use(
        self, stored_sync_config: AsyncMock
    ) -> None:
        """Fail the run at its start, before any work."""
        stored_sync_config.return_value = '{"schemas": {"app": 1}}'

        with pytest.raises(ValidationError):
            await workflow_body(steps.load_sync_config)()

    async def test_fails_when_the_database_fails(
        self, stored_sync_config: AsyncMock
    ) -> None:
        """Raise, so that DBOS retries the step."""
        stored_sync_config.side_effect = OperationalError("down")

        with pytest.raises(OperationalError):
            await workflow_body(steps.load_sync_config)()


@pytest.mark.usefixtures("proxy_standbys")
class TestNotifyProxies:
    """The reload workflow asks every proxy pod to read the configuration again."""

    async def test_resolves_the_pods_and_reloads_each_of_them(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """The step passes the addresses of the headless service to the notifier."""
        reload = AsyncMock()
        monkeypatch.setattr(
            settings, "PROXY_ADMIN_URL", "http://proxy-admin:8081/reload"
        )
        monkeypatch.setattr(
            steps, "proxy_addresses", AsyncMock(return_value=["10.0.0.1"])
        )
        monkeypatch.setattr(steps, "reload_proxies", reload)

        await workflow_body(steps.notify_proxies)()

        assert reload.await_args is not None
        assert reload.await_args.args[1:] == (
            "http://proxy-admin:8081/reload",
            ["10.0.0.1"],
        )

    async def test_waits_for_the_standbys_before_it_asks_the_pods(
        self, monkeypatch: pytest.MonkeyPatch, proxy_standbys: AsyncMock
    ) -> None:
        """The proxy reads the configuration from a standby, so the standbys must have replayed the change first."""
        events: list[str] = []

        async def wait(pg_conn: object) -> None:
            assert pg_conn is CONNECTION
            events.append("wait")

        async def reload(*_: object) -> None:
            events.append("reload")

        proxy_standbys.side_effect = wait
        monkeypatch.setattr(
            settings, "PROXY_ADMIN_URL", "http://proxy-admin:8081/reload"
        )
        monkeypatch.setattr(
            steps, "proxy_addresses", AsyncMock(return_value=["10.0.0.1"])
        )
        monkeypatch.setattr(steps, "reload_proxies", reload)

        await workflow_body(steps.notify_proxies)()

        assert events == ["wait", "reload"]

    async def test_does_nothing_without_an_address_for_the_proxy(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """A deployment without a proxy has nobody to notify."""
        resolve = AsyncMock()
        monkeypatch.setattr(settings, "PROXY_ADMIN_URL", None)
        monkeypatch.setattr(steps, "proxy_addresses", resolve)

        await workflow_body(steps.notify_proxies)()

        resolve.assert_not_awaited()


class TestRunProvision:
    """The provision Job, made from the CronJob template of the chart."""

    @staticmethod
    def stub_cluster(
        monkeypatch: pytest.MonkeyPatch,
    ) -> tuple[AsyncMock, AsyncMock]:
        """Replace the Kubernetes calls of the step, and return both mocks."""

        @asynccontextmanager
        async def client() -> AsyncGenerator[str]:
            yield "client"

        create = AsyncMock(return_value="release-provision-ab12")
        wait = AsyncMock()
        monkeypatch.setattr(steps, "k8s_client", client)
        monkeypatch.setattr(steps, "create_job", create)
        monkeypatch.setattr(steps, "wait_for_job", wait)
        monkeypatch.setattr(settings, "PROVISION_CRONJOB", "release-provision")
        return create, wait

    async def test_creates_the_job_from_the_cronjob_and_waits_for_it(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """The step makes one Job from the template, and waits for that Job."""
        create, wait = self.stub_cluster(monkeypatch)

        await workflow_body(steps.run_provision)()

        create.assert_awaited_once_with("client", "release-provision")
        wait.assert_awaited_once_with(
            "client", "release-provision-ab12", settings.PROVISION_TIMEOUT_SECONDS
        )

    async def test_does_nothing_without_the_name_of_the_cronjob(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """A deployment without the template, for example a local run, has nothing to call."""
        create, _ = self.stub_cluster(monkeypatch)
        monkeypatch.setattr(settings, "PROVISION_CRONJOB", None)

        await workflow_body(steps.run_provision)()

        create.assert_not_awaited()


class TestPublishSwaggerSchemas:
    """The step that writes the schema names of the console into the ConfigMap of the Swagger UI page."""

    @staticmethod
    def stub_cluster(monkeypatch: pytest.MonkeyPatch) -> AsyncMock:
        """Replace the Kubernetes calls of the step, and return the publish mock."""

        @asynccontextmanager
        async def client() -> AsyncGenerator[str]:
            yield "client"

        publish = AsyncMock()
        monkeypatch.setattr(steps, "k8s_client", client)
        monkeypatch.setattr(steps, "publish_schemas", publish)
        return publish

    async def test_publishes_the_sorted_names_of_the_document(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """The page lists the schemas in the same order every time."""
        publish = self.stub_cluster(monkeypatch)
        monkeypatch.setattr(settings, "SWAGGER_SCHEMAS_CONFIGMAP", "release-schemas")
        document = SyncConfig(
            projects={
                "default": ProjectConfig(
                    schemas={
                        "b": SchemaConfig(
                            connection="test",
                        ),
                        "a": SchemaConfig(
                            connection="test",
                        ),
                    }
                )
            }
        ).model_dump_json()

        await workflow_body(steps.publish_swagger_schemas)(document)

        publish.assert_awaited_once_with(
            "client", "release-schemas", ["default__a", "default__b"]
        )

    async def test_does_nothing_without_the_name_of_the_configmap(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """A deployment without the Swagger UI page has no list to write."""
        publish = self.stub_cluster(monkeypatch)
        monkeypatch.setattr(settings, "SWAGGER_SCHEMAS_CONFIGMAP", None)

        await workflow_body(steps.publish_swagger_schemas)(DOCUMENT)

        publish.assert_not_awaited()


class TestRemoveDroppedTables:
    """The step removes what the console no longer lists, for each schema."""

    @staticmethod
    def stub(
        monkeypatch: pytest.MonkeyPatch, dropped: list[str]
    ) -> tuple[object, AsyncMock, AsyncMock]:
        """Replace the catalog, the bucket and the state with mocks."""
        connection = object()

        @asynccontextmanager
        async def duckdb_connect() -> AsyncGenerator[object]:
            yield connection

        @asynccontextmanager
        async def pg_connect(dsn: str) -> AsyncGenerator[object]:
            yield connection

        purge = AsyncMock()
        forget = AsyncMock()
        monkeypatch.setattr(DuckDB, "connect", duckdb_connect)
        monkeypatch.setattr(Postgres, "connect", pg_connect)
        monkeypatch.setattr(steps, "attach_catalog", AsyncMock())
        monkeypatch.setattr(
            steps, "drop_tables_except", AsyncMock(return_value=dropped)
        )
        monkeypatch.setattr(steps, "clear_s3_prefix", purge)
        monkeypatch.setattr(steps, "delete_removed_state", forget)
        return connection, purge, forget

    @pytest.mark.asyncio
    async def test_drops_purges_and_forgets_each_removed_table(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """The folder of a dropped table goes, and the state keeps only the listed tables."""
        connection, purge, forget = self.stub(monkeypatch, ["old"])
        document = sync_config([FullTable(name="p.d.t")]).model_dump_json()

        removed = await workflow_body(steps.remove_dropped_tables)(document)

        assert removed == ["default__app.old"]
        purge.assert_awaited_once_with(table_prefix("default__app", "old"))
        forget.assert_awaited_once_with(connection, {"p.d.t"})

    @pytest.mark.asyncio
    async def test_purges_nothing_when_no_table_was_dropped(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """A schema without removed tables leaves its bucket alone."""
        _, purge, _ = self.stub(monkeypatch, [])
        document = sync_config([FullTable(name="p.d.t")]).model_dump_json()

        assert await workflow_body(steps.remove_dropped_tables)(document) == []

        purge.assert_not_awaited()

    @pytest.mark.asyncio
    async def test_the_workflow_also_removes_the_credentials_of_removed_schemas(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """cleanup_tables gives the same loaded config to both steps."""
        monkeypatch.setattr(
            workflows,
            "load_sync_config",
            AsyncMock(return_value=LoadedConfig(revision="r", document=DOCUMENT)),
        )
        remove = AsyncMock(return_value=[])
        monkeypatch.setattr(workflows, "remove_dropped_tables", remove)
        cleanup = AsyncMock(return_value=[])
        monkeypatch.setattr(workflows, "cleanup_s3_credentials", cleanup)

        await workflow_body(workflows.cleanup_tables)()

        remove.assert_awaited_once_with(DOCUMENT)
        cleanup.assert_awaited_once_with(DOCUMENT)


class TestCleanupS3CredentialsStep:
    """The step removes the S3 identities of the schemas that the config no longer lists."""

    @pytest.mark.asyncio
    async def test_removes_the_identities_of_schemas_outside_the_config(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """The config lists app, so every other schema loses its identity."""
        monkeypatch.setattr(settings, "S3_IDENTITIES", True)
        remove = AsyncMock(return_value=["gone"])
        monkeypatch.setattr(steps, "remove_stale_identities", remove)
        document = sync_config([FullTable(name="p.d.t")]).model_dump_json()

        removed = await workflow_body(steps.cleanup_s3_credentials)(document)

        assert removed == ["gone"]
        remove.assert_awaited_once_with({"default__app"})

    @pytest.mark.asyncio
    async def test_does_nothing_when_the_console_makes_no_identities(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """A deployment without per-schema identities has no IAM API to call."""
        remove = AsyncMock()
        monkeypatch.setattr(steps, "remove_stale_identities", remove)
        monkeypatch.setattr(settings, "S3_IDENTITIES", False)
        document = sync_config([FullTable(name="p.d.t")]).model_dump_json()

        assert await workflow_body(steps.cleanup_s3_credentials)(document) == []

        remove.assert_not_awaited()


class TestReconcileIdleSchemasStep:
    """The step reconciles the scope of the run against the whole config."""

    @pytest.mark.asyncio
    @pytest.mark.parametrize(
        ("scope", "schemas", "tables"),
        [
            pytest.param(
                SyncScope(),
                ["default__app", "default__other"],
                {
                    "default__app": {"p.app.a", "p.app.b"},
                    "default__other": {"p.other.c"},
                },
                id="every-table",
            ),
            pytest.param(
                SyncScope(schemas=["default__app"]),
                ["default__app"],
                {"default__app": {"p.app.a", "p.app.b"}},
                id="one-schema",
            ),
            pytest.param(
                SyncScope(tables=["default__app.a"]),
                ["default__app"],
                {"default__app": {"p.app.a"}},
                id="one-table",
            ),
        ],
    )
    async def test_reconciles_only_the_scope_and_keeps_the_full_config(
        self,
        monkeypatch: pytest.MonkeyPatch,
        scope: SyncScope,
        schemas: list[str],
        tables: dict[str, set[str]],
    ) -> None:
        """Hand the full config to the reconcile, so the cleanup never drops a table outside the scope."""
        config = SyncConfig(
            projects={
                "default": ProjectConfig(
                    schemas={
                        "app": SchemaConfig(
                            connection="test",
                            tables=[
                                FullTable(name="p.app.a"),
                                FullTable(name="p.app.b"),
                            ],
                        ),
                        "other": SchemaConfig(
                            connection="test", tables=[FullTable(name="p.other.c")]
                        ),
                    }
                )
            }
        )
        connection = object()

        @asynccontextmanager
        async def connect(_dsn: str) -> AsyncGenerator[object]:
            yield connection

        reconcile = AsyncMock(return_value=True)
        monkeypatch.setattr(Postgres, "connect", connect)
        monkeypatch.setattr(steps, "reconcile_views", reconcile)

        result = await workflow_body(steps.reconcile_idle_schemas)(
            config.model_dump_json(), scope
        )

        reconcile.assert_awaited_once()
        call = reconcile.await_args
        assert call is not None
        pg_conn, passed, schema_names, table_names = call.args
        assert isinstance(passed, SyncConfig)
        assert pg_conn is connection
        assert sorted(passed.schemas) == ["default__app", "default__other"]
        assert schema_names == schemas
        assert table_names == tables
        assert result is True


class TestSeedSchemasStep:
    """The seed reconciles the whole schema of a plan, and the stored signature skips the tables that did not change."""

    @pytest.mark.asyncio
    async def test_reconciles_every_table_of_a_planned_schema(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """A plan that lists one table still reconciles the other tables of its schema, so one run applies a change of a template."""
        config = SyncConfig(
            projects={
                "default": ProjectConfig(
                    schemas={
                        "app": SchemaConfig(
                            connection="test",
                            tables=[
                                FullTable(name="p.app.a"),
                                FullTable(name="p.app.b"),
                            ],
                        ),
                        "other": SchemaConfig(
                            connection="test", tables=[FullTable(name="p.other.c")]
                        ),
                    }
                )
            }
        )
        connection = object()

        @asynccontextmanager
        async def connect(_dsn: str) -> AsyncGenerator[object]:
            yield connection

        reconcile = AsyncMock(return_value=True)
        monkeypatch.setattr(Postgres, "connect", connect)
        monkeypatch.setattr(steps, "reconcile_views", reconcile)

        result = await workflow_body(steps.seed_schemas)(
            [
                SyncPlan(
                    schema_name="default__app",
                    signatures={"p.app.a": "s"},
                    paths={"p.app.a": ["default__a.parquet"]},
                )
            ],
            config.model_dump_json(),
        )

        reconcile.assert_awaited_once()
        call = reconcile.await_args
        assert call is not None
        pg_conn, passed, schema_names, table_names = call.args
        assert isinstance(passed, SyncConfig)
        assert pg_conn is connection
        assert sorted(passed.schemas) == ["default__app", "default__other"]
        assert schema_names == ["default__app"]
        assert table_names == {"default__app": {"p.app.a", "p.app.b"}}
        assert result is True


class TestReloadPostgrestStep:
    """The step tells PostgREST to reload through the primary."""

    @pytest.mark.asyncio
    async def test_notifies_postgrest_through_one_connection(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Opens the application connection and sends the notification on it."""
        connection = object()
        connections: list[object] = []

        @asynccontextmanager
        async def connect(dsn: str) -> AsyncGenerator[object]:
            connections.append(dsn)
            yield connection

        notify = AsyncMock()
        monkeypatch.setattr(Postgres, "connect", connect)
        monkeypatch.setattr(steps, "notify_postgrest", notify)

        await workflow_body(steps.reload_postgrest)()

        assert connections == [settings.PG_DATABASE_URL.get_secret_value()]
        notify.assert_awaited_once_with(connection)


class TestApplyDucklakeMaintenanceStep:
    """The maintenance step attaches the schema catalog of the configured location."""

    @pytest.mark.asyncio
    async def test_maintains_the_schema_catalog_and_returns_its_snapshot(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        connection = object()
        connections: list[object] = []
        maintain = AsyncMock(return_value=9)

        @asynccontextmanager
        async def connect() -> AsyncGenerator[object]:
            connections.append(connection)
            yield connection

        monkeypatch.setattr(DuckDB, "connect", connect)
        monkeypatch.setattr(steps, "apply_maintenance", maintain)

        document = sync_config([FullTable(name="p.d.t")]).model_dump_json()

        snapshot_id = await workflow_body(steps.apply_ducklake_maintenance)(
            "default__app", document
        )

        assert snapshot_id == 9
        assert connections == [connection]
        maintain.assert_awaited_once_with(
            connection, DuckLakePaths.for_schema("default__app"), False
        )


class TestExtractTaskLogs:
    """The extract step tells the console what each dump does."""

    @staticmethod
    def record(
        monkeypatch: pytest.MonkeyPatch,
    ) -> list[tuple[str, str, dict[str, object]]]:
        """Replace the log functions with recorders and the DuckDB connection with a stub."""
        lines: list[tuple[str, str, dict[str, object]]] = []

        def recorder(level: str) -> Callable[..., Awaitable[None]]:
            async def write(message: str, /, **fields: object) -> None:
                lines.append((level, message, fields))

            return write

        @asynccontextmanager
        async def connect() -> AsyncGenerator[object]:
            yield object()

        monkeypatch.setattr(steps.logs, "info", recorder("info"))
        monkeypatch.setattr(steps.logs, "warning", recorder("warning"))
        monkeypatch.setattr(DuckDB, "connect", connect)
        return lines

    @pytest.mark.asyncio
    async def test_logs_the_source_and_each_partition_of_a_dump(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """The lines of one dump say the columns, then the rows of each partition."""
        task = dump_task()
        lines = self.record(monkeypatch)

        async def extract(
            connection: object, task: object, report: Callable[..., Awaitable[None]]
        ) -> None:
            await report("Source described", columns=3)
            await report(
                "Partition written", partition_number=1, partition_count=1, rows=10
            )

        monkeypatch.setattr(steps, "run_extraction", extract)

        await workflow_body(steps.extract_task)(task)

        assert [
            (message, fields.get("columns"), fields.get("rows"))
            for _, message, fields in lines
        ] == [
            ("Extraction started", None, None),
            ("Source described", 3, None),
            ("Partition written", None, 10),
            ("Extraction completed", None, None),
        ]
        assert {fields["task_id"] for _, _, fields in lines} == {task.task_id}

    @pytest.mark.asyncio
    async def test_warns_with_the_error_of_a_failed_attempt_and_raises_it_again(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Each retry of a failing dump leaves a line, and the step still fails."""
        task = dump_task()
        lines = self.record(monkeypatch)

        async def extract(
            connection: object, task: object, report: Callable[..., Awaitable[None]]
        ) -> None:
            raise RuntimeError("write failed")

        monkeypatch.setattr(steps, "run_extraction", extract)

        with pytest.raises(RuntimeError, match=exactly("write failed")):
            await workflow_body(steps.extract_task)(task)

        level, message, fields = lines[-1]
        assert (level, message) == ("warning", "Extraction attempt failed")
        assert str(fields["error"]).startswith("RuntimeError: write failed")


class TestExtractTaskCancellation:
    """A dump that a run timeout or a console user cancelled stops at its next partition."""

    @staticmethod
    def stub_status(monkeypatch: pytest.MonkeyPatch, statuses: list[str]) -> AsyncMock:
        """Answer each status check with the next status of the list, and the last one after that."""
        answers = iter(statuses)
        last = statuses[-1]

        async def status(workflow_id: str) -> SimpleNamespace:
            return SimpleNamespace(status=next(answers, last))

        read = AsyncMock(side_effect=status)
        monkeypatch.setattr(
            steps,
            "DBOS",
            SimpleNamespace(workflow_id="dump-1", get_workflow_status_async=read),
        )
        return read

    @pytest.mark.parametrize(
        ("statuses", "written", "cancelled"),
        [
            pytest.param(["PENDING"], 5, False, id="never-cancelled"),
            pytest.param(
                ["PENDING", "PENDING", "CANCELLED"],
                3,
                True,
                id="cancelled-on-the-third",
            ),
            pytest.param(["CANCELLED"], 1, True, id="cancelled-at-once"),
        ],
    )
    @pytest.mark.asyncio
    async def test_stops_after_the_partition_that_it_wrote_when_the_dump_is_cancelled(
        self,
        monkeypatch: pytest.MonkeyPatch,
        statuses: list[str],
        written: int,
        cancelled: bool,
    ) -> None:
        lines = TestExtractTaskLogs.record(monkeypatch)
        self.stub_status(monkeypatch, statuses)
        done: list[int] = []

        async def extract(
            connection: object, task: object, report: Callable[..., Awaitable[None]]
        ) -> None:
            for number in range(1, 6):
                done.append(number)
                await report("Partition written", partition_number=number)

        monkeypatch.setattr(steps, "run_extraction", extract)

        if cancelled:
            with pytest.raises(dbos_error.DBOSWorkflowCancelledError):
                await workflow_body(steps.extract_task)(dump_task())
        else:
            await workflow_body(steps.extract_task)(dump_task())

        messages = [message for _, message, _ in lines]
        assert len(done) == written
        assert ("Extraction cancelled" in messages) is cancelled
        assert ("Extraction completed" in messages) is not cancelled
        assert "Extraction attempt failed" not in messages

    @pytest.mark.asyncio
    async def test_does_not_retry_a_cancelled_dump(self) -> None:
        """The error that DBOS raises for a cancel is not a backend failure, so the step never retries it."""
        error = dbos_error.DBOSWorkflowCancelledError("cancelled")

        assert utils.retry_transient(error) is False


class TestStepMetrics:
    """The step that does the work counts it, once, when the work ends."""

    @pytest.mark.asyncio
    async def test_counts_a_dump_when_it_succeeds(
        self, monkeypatch: pytest.MonkeyPatch, step_counters: dict[str, Counted]
    ) -> None:
        """Count the dump after the extraction, so a retry counts once."""
        monkeypatch.setattr(steps, "run_extraction", AsyncMock())

        await workflow_body(steps.extract_task)(dump_task(table="p.d.t"))

        assert step_counters["dump_tasks_total"].adds == [
            (1, {"table": "p.d.t", "schema": "default__app", "status": "success"})
        ]

    @pytest.mark.asyncio
    async def test_counts_nothing_for_a_failed_attempt(
        self, monkeypatch: pytest.MonkeyPatch, step_counters: dict[str, Counted]
    ) -> None:
        """The failure is counted by the step that records it, not by each attempt."""
        monkeypatch.setattr(
            steps, "run_extraction", AsyncMock(side_effect=RuntimeError("boom"))
        )

        with pytest.raises(RuntimeError, match=exactly("boom")):
            await workflow_body(steps.extract_task)(dump_task())

        assert step_counters["dump_tasks_total"].adds == []

    @pytest.mark.asyncio
    async def test_counts_a_dump_that_failed(
        self, monkeypatch: pytest.MonkeyPatch, step_counters: dict[str, Counted]
    ) -> None:
        """Count the failure where the step records it."""
        monkeypatch.setattr(steps, "emit_error", AsyncMock())

        await workflow_body(steps.record_dump_failure)(dump_task(table="p.d.t"), "boom")

        assert step_counters["dump_tasks_total"].adds == [
            (1, {"table": "p.d.t", "schema": "default__app", "status": "error"})
        ]

    @pytest.mark.asyncio
    async def test_counts_a_seed_for_each_schema_plan(
        self, monkeypatch: pytest.MonkeyPatch, step_counters: dict[str, Counted]
    ) -> None:
        """One count for each plan that the seed reconciled."""
        monkeypatch.setattr(steps, "reconcile_views", AsyncMock(return_value=False))

        await workflow_body(steps.seed_schemas)(
            [
                SyncPlan(schema_name="default__app"),
                SyncPlan(schema_name="default__one"),
            ],
            DOCUMENT,
        )

        assert step_counters["seed_runs_total"].adds == [
            (1, {"schema": "default__app", "status": "success"}),
            (1, {"schema": "default__one", "status": "success"}),
        ]

    @pytest.mark.asyncio
    async def test_counts_the_tables_that_published_and_the_ones_that_did_not(
        self, monkeypatch: pytest.MonkeyPatch, step_counters: dict[str, Counted]
    ) -> None:
        """Two tables in the plan and one published give one success and one error."""
        plan = SyncPlan(
            schema_name="default__app",
            signatures={"default__a": "s", "default__b": "s"},
            paths={
                "default__a": ["default__a.parquet"],
                "default__b": ["default__b.parquet"],
            },
        )
        result = PublicationResult(
            plan=plan, published_tables={"default__a"}, snapshot_id=3
        )
        monkeypatch.setattr(steps, "publish_schema", AsyncMock(return_value=result))

        await workflow_body(steps.commit_ducklake_snapshot)(plan, set(), DOCUMENT)

        assert step_counters["publish_tables_total"].adds == [
            (1, {"schema": "default__app", "status": "success"}),
            (1, {"schema": "default__app", "status": "error"}),
        ]
