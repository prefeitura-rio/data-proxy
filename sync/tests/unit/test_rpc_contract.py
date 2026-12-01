import asyncio
import json

import pytest
from psycopg import AsyncConnection
from psycopg.sql import Identifier
from psycopg.types.json import Jsonb

from tests.fixtures.console import as_token, refusal, seed
from tests.fixtures.types import Postgres
from tests.helpers.core import helm_sql, scalar
from tests.helpers.migrations import GOOSE, goose, scratch_url
from tests.helpers.rbac import RBAC, SOURCE_HASH


@pytest.mark.postgres
class TestResourceRPCs:
    """The resource RPCs validate commands and preserve scope and import isolation."""

    @pytest.mark.parametrize("preview", [True, False], ids=["preview", "apply"])
    async def test_import_reports_project_changes(
        self, console_api: Postgres, preview: bool
    ) -> None:
        """Preview and apply report the same change, but only apply stores the project and audit."""
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        audit_before = await scalar(console_api, "SELECT count(*) FROM config.audit")
        assert isinstance(audit_before, int)
        workflows_before = await scalar(
            console_api, "SELECT count(*) FROM console.runs"
        )
        result = await scalar(
            console_api,
            "SELECT config.config(document => %s::jsonb, preview => %s)",
            json.dumps({"projects": {"fresh": {"schemas": {}}}}),
            preview,
        )
        assert result == {
            "preview": preview,
            "changes": [
                {
                    "object": "projects",
                    "schema_name": "",
                    "key": "fresh",
                    "action": "insert",
                }
            ],
        }
        assert await scalar(
            console_api, "SELECT count(*) FROM config.projects WHERE name = 'fresh'"
        ) == int(not preview)
        assert await scalar(
            console_api, "SELECT count(*) FROM config.audit"
        ) == audit_before + int(not preview)
        assert (
            await scalar(console_api, "SELECT count(*) FROM console.runs")
            == workflows_before
        )

    async def test_rules_use_table_for_reads_and_writes(
        self, console_api: Postgres
    ) -> None:
        """A single rules resource replaces and reads the groups with the same table field."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        await console_api.connection.execute(
            'SELECT config.rules("table" => %s, groups => %s)',
            ("p.d.orders", Jsonb([])),
        )
        rows = await (
            await console_api.connection.execute("SELECT * FROM config.rules()")
        ).fetchall()
        assert all(row[0] != "p.d.orders" for row in rows)
        cursor = await console_api.connection.execute(
            "SELECT * FROM config.rules() LIMIT 0"
        )
        columns = cursor.description
        assert columns is not None
        assert [column.name for column in columns] == ["table", "groups"]

    @pytest.mark.parametrize(
        "arguments",
        [
            "action => 'unknown'",
            "action => 'cancel'",
            "action => 'start', id => 'old'",
            "action => 'resume', id => 'x', schemas => '{}'::text[]",
            "action => 'retry', id => ''",
            "action => NULL",
        ],
        ids=[
            "unknown",
            "missing-id",
            "start-with-id",
            "resume-with-schemas",
            "empty-id",
            "null-action",
        ],
    )
    async def test_sync_rejects_invalid_commands(
        self, console_api: Postgres, arguments: str
    ) -> None:
        """Reject invalid action combinations before dispatch."""
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        assert (
            await refusal(console_api, f"SELECT console.sync({arguments})") == "PT400"
        )

    @pytest.mark.parametrize(
        "arguments",
        [
            "action => 'unknown', name => 'x'",
            "action => 'set', name => 'x'",
            "action => 'pause', name => 'x', cron => '* * * * *'",
            "action => 'resume', name => ''",
        ],
        ids=["unknown", "missing-cron", "pause-with-cron", "empty-name"],
    )
    async def test_schedule_rejects_invalid_commands(
        self, console_api: Postgres, arguments: str
    ) -> None:
        """Only set accepts cron and every action requires a name."""
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        assert (
            await refusal(console_api, f"SELECT console.schedule({arguments})")
            == "PT400"
        )

    async def test_resource_reads_keep_scope(self, console_api: Postgres) -> None:
        """A token without read_sync sees no executions or schedules."""
        await as_token(console_api, "dp_api", ["*"], database_role=True)
        assert await scalar(console_api, "SELECT count(*) FROM console.sync()") == 0
        assert await scalar(console_api, "SELECT count(*) FROM console.schedule()") == 0

    async def test_only_supported_management_functions_remain_served(
        self, console_api: Postgres
    ) -> None:
        """Helper functions and superseded command names are not HTTP operations."""
        rows = await (
            await console_api.connection.execute(
                "SELECT n.nspname, array_agg(DISTINCT p.proname ORDER BY p.proname) "
                "FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace "
                "WHERE n.nspname IN ('config', 'console', 'access') AND p.prokind = 'f' "
                "AND p.prorettype <> 'trigger'::regtype GROUP BY n.nspname ORDER BY 1"
            )
        ).fetchall()
        assert rows == [
            ("config", ["config", "rules"]),
            ("console", ["files", "permissions", "schedule", "sync"]),
        ]

    @pytest.mark.skipif(GOOSE is None, reason="goose is not installed")
    async def test_preview_reports_only_its_own_changes_during_another_commit(
        self, scratch_databases: tuple[str, str]
    ) -> None:
        """An advisory-lock handshake lets another editor commit between preview start and its first insert."""
        app, _ = scratch_databases
        assert (await goose("console", app, "up")).returncode == 0
        async with (
            await AsyncConnection.connect(scratch_url(app)) as editor,
            await AsyncConnection.connect(scratch_url(app)) as preview,
        ):
            await editor.execute(
                helm_sql(
                    "load_rbac",
                    {
                        "rules": RBAC.context(),
                        "anonymous_role": Identifier("anon"),
                        "source_hash": SOURCE_HASH,
                    },
                ).encode()
            )
            await editor.execute(
                "CREATE FUNCTION public.wait_for_editor() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN IF NEW.name = 'target' THEN PERFORM pg_advisory_xact_lock(841295); END IF; RETURN NEW; END $$"
            )
            await editor.execute(
                "CREATE TRIGGER wait_for_editor BEFORE INSERT ON config.projects FOR EACH ROW EXECUTE FUNCTION public.wait_for_editor()"
            )
            await editor.commit()
            await preview.execute(
                "SELECT set_config('app.claim_role', 'dp_admin', false); SELECT rbac.load()"
            )
            await editor.execute("SELECT pg_advisory_xact_lock(841295)")
            importing = asyncio.create_task(
                preview.execute(
                    'SELECT config.config(document => \'{"projects":{"target":{"schemas":{}}}}\'::jsonb, preview => true)'
                )
            )
            try:
                async with asyncio.timeout(10):
                    while True:
                        waiting = await (
                            await editor.execute(
                                "SELECT EXISTS (SELECT FROM pg_locks WHERE pid = %s AND locktype = 'advisory' AND NOT granted)",
                                (preview.info.backend_pid,),
                            )
                        ).fetchone()
                        if waiting == (True,):
                            break
                        await asyncio.sleep(0.01)
                await editor.execute(
                    "INSERT INTO config.projects (name) VALUES ('other')"
                )
                await editor.commit()
                cursor = await asyncio.wait_for(importing, 10)
                row = await cursor.fetchone()
                assert row == (
                    {
                        "preview": True,
                        "changes": [
                            {
                                "object": "projects",
                                "schema_name": "",
                                "key": "target",
                                "action": "insert",
                            }
                        ],
                    },
                )
                await preview.commit()
                assert await (
                    await editor.execute(
                        "SELECT name FROM config.projects WHERE name IN ('target', 'other')"
                    )
                ).fetchall() == [("other",)]
                assert await (
                    await editor.execute(
                        "SELECT key FROM config.audit WHERE object = 'projects'"
                    )
                ).fetchall() == [("other",)]
            finally:
                await editor.rollback()
                importing.cancel()
                await asyncio.gather(importing, return_exceptions=True)

    async def test_import_cannot_create_a_reserved_project(
        self, console_api: Postgres
    ) -> None:
        """The database enforces reserved routing names for imports, not just browser forms."""
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        assert (
            await refusal(
                console_api,
                "SELECT config.config(document => %s)",
                Jsonb({"projects": {"config": {"schemas": {}}}}),
            )
            == "23514"
        )
