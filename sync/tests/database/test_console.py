import psycopg
import pytest

from tests.fixtures.console import (
    add_schema,
    as_token,
    refusal,
    start,
    two_schemas,
)
from tests.fixtures.types import Postgres
from tests.helpers.console import add_schedule, set_status
from tests.helpers.core import scalar, values
from tests.helpers.routing import add_files_function


@pytest.mark.postgres
class TestResourceRPCs:
    """The resource RPCs validate commands and preserve scope and import isolation."""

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
        assert await refusal(console_api, f"SELECT syncs.run({arguments})") == "PT400"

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
            await refusal(console_api, f"SELECT syncs.schedule({arguments})") == "PT400"
        )

    async def test_resource_reads_keep_scope(self, console_api: Postgres) -> None:
        """A token without read_sync sees no executions or schedules."""
        await as_token(console_api, "dp_api", ["*"], database_role=True)
        assert await scalar(console_api, "SELECT count(*) FROM syncs.run()") == 0
        assert await scalar(console_api, "SELECT count(*) FROM syncs.schedule()") == 0

    async def test_only_supported_management_functions_remain_served(
        self, console_api: Postgres
    ) -> None:
        """A function that the request role cannot run is not an HTTP operation, so the helpers of syncs are closed."""
        rows = await (
            await console_api.connection.execute(
                "SELECT n.nspname, array_agg(DISTINCT p.proname ORDER BY p.proname) "
                "FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace "
                "WHERE n.nspname IN ('api', 'config', 'console', 'syncs', 'access') AND p.prokind = 'f' "
                "AND p.prorettype <> 'trigger'::regtype AND has_function_privilege('dp_api', p.oid, 'EXECUTE') "
                "GROUP BY n.nspname ORDER BY 1"
            )
        ).fetchall()
        assert rows == [
            ("access", ["reaches", "validate_range"]),
            ("api", ["approx_count_distinct", "changes", "current_snapshot", "files"]),
            ("config", ["current", "permissions", "rules"]),
            ("console", ["permissions"]),
            ("syncs", ["run", "schedule", "schedule_schema", "sees", "username"]),
        ]


@pytest.mark.postgres
class TestSyncsTables:
    """The sync engine writes scope and error_log in syncs. No request role reads them, and the views do."""

    async def test_the_tables_moved_out_of_data_proxy(
        self, console_api: Postgres
    ) -> None:
        """Each table lives in one schema, so the engine and the views name one place."""
        found = await (
            await console_api.connection.execute(
                "SELECT n.nspname || '.' || c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace "
                "WHERE c.relkind = 'r' AND c.relname IN ('scope', 'errors', 'error_log') "
                "AND n.nspname IN ('data_proxy', 'syncs') ORDER BY 1"
            )
        ).fetchall()

        assert [row[0] for row in found] == ["syncs.error_log", "syncs.scope"]

    @pytest.mark.parametrize("table", ["scope", "error_log"])
    @pytest.mark.parametrize("role", ["dp_api", "anon"])
    async def test_no_request_role_reads_the_tables(
        self, console_api: Postgres, table: str, role: str
    ) -> None:
        """A request role reaches the rows only through the views, which filter by the token."""
        assert (
            await scalar(
                console_api,
                "SELECT has_table_privilege(%s, %s, 'SELECT, INSERT, UPDATE, DELETE')",
                role,
                f"syncs.{table}",
            )
            is False
        )

    async def test_the_error_view_reads_the_error_log(
        self, console_api: Postgres
    ) -> None:
        """An error row of a schema that the token reaches shows in syncs.errors, and one of another schema does not."""
        await two_schemas(console_api)
        await console_api.connection.execute(
            "INSERT INTO syncs.error_log (reason, fields) VALUES "
            '(\'probe_mine\', \'{"schema": "default__sales", "table": "p.d.mine"}\'), '
            '(\'probe_other\', \'{"schema": "default__other", "table": "p.d.other"}\')'
        )
        await as_token(
            console_api, "dp_console", ["default__sales"], database_role=True
        )

        rows = await (
            await console_api.connection.execute(
                "SELECT reason FROM syncs.errors WHERE reason LIKE 'probe_%' ORDER BY 1"
            )
        ).fetchall()

        assert rows == [("probe_mine",)]


@pytest.mark.postgres
class TestSyncsHelpers:
    """The helpers of the sync commands live in syncs, a schema that PostgREST serves. They are not routes."""

    HELPERS = (
        "syncs.start_sync(text[], text[])",
        "syncs.start_scope(text[], text[])",
        "syncs.retry_run(text)",
        "syncs.control_run(text, text)",
        "syncs.guard_run(text, text[])",
        "syncs.guard_schedule(text)",
        "syncs.control_schedule(text, text)",
        "syncs.set_schedule(text, text)",
        "syncs.schedule_schema(text)",
        "syncs.sees(text, text)",
        "syncs.username()",
    )

    OPEN = ("syncs.schedule_schema(text)", "syncs.sees(text, text)", "syncs.username()")

    async def test_only_the_three_readers_of_the_views_run_for_the_request_role(
        self, console_api: Postgres
    ) -> None:
        """The views and the stamp trigger call three helpers with the rights of the caller. Every other helper is closed.

        A helper with EXECUTE would be an HTTP route, because PostgREST serves syncs.
        """
        rows = await (
            await console_api.connection.execute(
                "SELECT p.oid::regprocedure::text FROM pg_proc p "
                "WHERE p.pronamespace = 'syncs'::regnamespace AND p.proname NOT IN ('run', 'schedule', 'refuse_write') "
                "AND (has_function_privilege('dp_api', p.oid, 'EXECUTE') "
                "OR has_function_privilege('anon', p.oid, 'EXECUTE')) ORDER BY 1"
            )
        ).fetchall()

        assert sorted(row[0].replace(" ", "") for row in rows) == sorted(
            name.replace(" ", "") for name in self.OPEN
        )

    async def test_no_helper_runs_for_the_public(self, console_api: Postgres) -> None:
        """PUBLIC holds no EXECUTE on any helper."""
        rows = await (
            await console_api.connection.execute(
                "SELECT p.oid::regprocedure::text FROM pg_proc p "
                "WHERE p.pronamespace = 'syncs'::regnamespace AND p.proname NOT IN ('run', 'schedule', 'refuse_write') "
                "AND (p.proacl IS NULL OR EXISTS (SELECT FROM aclexplode(p.proacl) a WHERE a.grantee = 0)) ORDER BY 1"
            )
        ).fetchall()

        assert rows == []

    async def test_the_helpers_of_the_schema_are_the_known_ones(
        self, console_api: Postgres
    ) -> None:
        """A new function in syncs needs a decision about its grant, so the list is closed."""
        rows = await (
            await console_api.connection.execute(
                "SELECT p.oid::regprocedure::text FROM pg_proc p "
                "WHERE p.pronamespace = 'syncs'::regnamespace AND p.proname NOT IN ('run', 'schedule', 'refuse_write')"
            )
        ).fetchall()

        assert sorted(row[0].replace(" ", "") for row in rows) == sorted(
            name.replace(" ", "") for name in self.HELPERS
        )

    @pytest.mark.parametrize(
        "call",
        [
            pytest.param("SELECT syncs.start_sync('{}', '{}')", id="start_sync"),
            pytest.param("SELECT syncs.retry_run('x')", id="retry_run"),
            pytest.param(
                "SELECT syncs.control_run('cancel_run', 'x')", id="control_run"
            ),
            pytest.param(
                "SELECT syncs.set_schedule('sync-x', '* * * * *')", id="set_schedule"
            ),
            pytest.param(
                "SELECT syncs.control_schedule('pause_schedule', 'sync-x')",
                id="control_schedule",
            ),
        ],
    )
    async def test_a_helper_refuses_a_token_without_the_permission_even_for_its_owner(
        self, console_api: Postgres, call: str
    ) -> None:
        """Each helper checks the token on its own, so a call that skips syncs.run is still refused."""
        await two_schemas(console_api)
        await as_token(console_api, "dp_api", ["default__sales"])

        assert await refusal(console_api, call) == INSUFFICIENT

    @pytest.mark.parametrize(
        ("call", "role", "permission"),
        [
            pytest.param(
                "SELECT syncs.run(action => 'start', schemas => ARRAY['default__sales'])",
                "dp_api",
                "start_sync",
                id="run-start",
            ),
            pytest.param(
                "SELECT syncs.run(action => 'cancel', id => 'x')",
                "dp_api",
                "control_sync",
                id="run-cancel",
            ),
            pytest.param(
                "SELECT syncs.schedule(action => 'pause', name => 'sync-default__sales')",
                "dp_api",
                "control_sync",
                id="schedule-pause",
            ),
        ],
    )
    async def test_the_public_function_is_refused_by_the_helper_that_it_calls(
        self, console_api: Postgres, call: str, role: str, permission: str
    ) -> None:
        """run and schedule run as the owner and check nothing. The helper that they call refuses the token as forbidden."""
        await two_schemas(console_api)
        await as_token(console_api, role, ["default__sales"], database_role=True)
        assert await scalar(console_api, "SELECT rbac.can(%s)", permission) is False

        assert await refusal(console_api, call) == INSUFFICIENT

    async def test_each_helper_checks_the_permission_of_its_action(
        self, console_api: Postgres
    ) -> None:
        """A token that holds control_sync and not start_sync may cancel a run and may not start one. Each helper checks its own permission."""
        await two_schemas(console_api)
        await console_api.connection.execute(
            "UPDATE rbac.roles SET permissions = array_remove(permissions, 'start_sync') WHERE name = 'dp_console'"
        )
        await console_api.connection.execute("SELECT rbac.load()")
        await as_token(
            console_api, "dp_console", ["default__sales"], database_role=True
        )

        assert (
            await refusal(
                console_api,
                "SELECT syncs.run(action => 'start', schemas => ARRAY['default__sales'])",
            )
            == INSUFFICIENT
        )
        assert (
            await refusal(
                console_api, "SELECT syncs.run(action => 'cancel', id => 'ghost')"
            )
            == NOT_FOUND
        )

    @pytest.mark.parametrize(
        "call",
        [
            pytest.param("SELECT syncs.start_sync(%s, '{}')", id="start_sync"),
            pytest.param("SELECT syncs.start_scope(%s, '{}')", id="start_scope"),
        ],
    )
    async def test_a_start_refuses_a_schema_outside_the_token(
        self, console_api: Postgres, call: str
    ) -> None:
        """start_sync checks the scope itself. A run for another schema is refused."""
        await two_schemas(console_api)
        await as_token(console_api, "dp_console", ["default__hr"])

        assert await refusal(console_api, call, ["default__sales"]) == INSUFFICIENT


INSUFFICIENT = "42501"


NOT_FOUND = "PT404"


CONFLICT = "PT409"


BAD_REQUEST = "PT400"


@pytest.mark.postgres
class TestPermissions:
    """config.permissions() gives the permissions of the role of the token."""

    @pytest.mark.parametrize(
        ("role", "has", "lacks"),
        [
            pytest.param("dp_api", ["read_api"], ["read_sync", "start_sync"], id="api"),
            pytest.param(
                "dp_console",
                [
                    "read_api",
                    "read_sync",
                    "start_sync",
                    "control_sync",
                    "read_config",
                    "create_config",
                    "edit_config",
                    "delete_config",
                    "import_config",
                ],
                ["read_files", "read_ducklake", "create_policy", "grant_all"],
                id="console",
            ),
            pytest.param(
                "dp_policy",
                ["read_policy", "create_policy", "read_config"],
                ["read_sync", "create_config", "edit_config", "start_sync"],
                id="policy",
            ),
            pytest.param(
                "dp_admin",
                [
                    "start_sync",
                    "control_sync",
                    "import_config",
                    "read_files",
                    "grant_all",
                ],
                [],
                id="admin",
            ),
        ],
    )
    async def test_lists_what_the_role_may_do(
        self, console_api: Postgres, role: str, has: list[str], lacks: list[str]
    ) -> None:
        """Show the console the actions that it may offer."""
        await as_token(console_api, role, ["default__sales"])

        granted = await scalar(console_api, "SELECT config.permissions()")

        assert isinstance(granted, list)
        assert set(has) <= set(granted)
        assert set(lacks).isdisjoint(granted)

    async def test_lists_nothing_for_a_request_with_no_token(
        self, console_api: Postgres
    ) -> None:
        """Give an anonymous request no permission."""
        assert await scalar(console_api, "SELECT config.permissions()") == []


@pytest.mark.postgres
class TestViewsAreScopedBySchema:
    """The views and the tables of the console show a token only its schemas."""

    async def test_runs_are_the_runs_of_the_schemas_of_the_token(
        self, console_api: Postgres
    ) -> None:
        """Hide a run of another schema, and show the schemas of the run that the token reaches."""
        await two_schemas(console_api)
        await start(console_api, ["default__sales"])
        await start(console_api, ["default__hr"])
        await as_token(
            console_api, "dp_console", ["default__sales"], database_role=True
        )

        rows = await values(console_api, "SELECT schemas FROM syncs.runs")

        assert rows == [["default__sales"]]

    async def test_a_run_shows_only_the_schemas_that_the_token_reaches(
        self, console_api: Postgres
    ) -> None:
        """Do not tell a user the other schemas of a run that covers several."""
        await two_schemas(console_api)
        await start(console_api, ["default__sales", "default__hr"])
        await as_token(console_api, "dp_console", ["default__hr"], database_role=True)

        assert await values(console_api, "SELECT schemas FROM syncs.runs") == [
            ["default__hr"]
        ]

    async def test_no_run_is_visible_without_the_permission_to_read_them(
        self, console_api: Postgres
    ) -> None:
        """A client of the data API sees no run, even of its own schema."""
        await two_schemas(console_api)
        await start(console_api, ["default__sales"])
        await as_token(console_api, "dp_api", ["default__sales"], database_role=True)

        assert await values(console_api, "SELECT id FROM syncs.runs") == []

    async def test_errors_belong_to_the_schema_of_their_fields_or_of_their_table(
        self, console_api: Postgres
    ) -> None:
        """Place an error by its schema field, or by the schema of the table that it names."""
        await two_schemas(console_api)
        await console_api.connection.execute(
            """
            INSERT INTO syncs.error_log (reason, fields) VALUES
                ('in sales by schema', '{"schema": "default__sales"}'),
                ('in sales by table', '{"table": "p.d.orders"}'),
                ('in hr by table', '{"table": "p.d.staff"}'),
                ('nowhere', '{}')
            """
        )
        await as_token(
            console_api, "dp_console", ["default__sales"], database_role=True
        )

        reasons = await values(
            console_api, "SELECT reason FROM syncs.errors ORDER BY reason"
        )

        assert reasons == ["in sales by schema", "in sales by table"]

    @pytest.mark.parametrize(
        ("role", "schemas", "expected"),
        [
            pytest.param(
                "dp_console",
                ["default__sales"],
                ["default__sales"],
                id="console-of-one-schema",
            ),
            pytest.param(
                "dp_admin",
                ["default__sales", "default__hr"],
                ["default__hr", "default__sales"],
                id="admin-of-both",
            ),
            pytest.param("dp_console", ["other"], [], id="console-of-another-schema"),
            pytest.param("dp_api", ["default__sales"], [], id="no-config-permission"),
            pytest.param(
                "dp_admin", ["*"], ["default__hr", "default__sales"], id="every-schema"
            ),
        ],
    )
    async def test_the_configuration_is_the_one_of_the_schemas_of_the_token(
        self,
        console_api: Postgres,
        role: str,
        schemas: list[str],
        expected: list[str],
    ) -> None:
        """Show the schemas, and with them the tables, to a token that reads the configuration."""
        await two_schemas(console_api)
        await as_token(console_api, role, schemas, database_role=True)

        assert (
            await values(console_api, "SELECT name FROM config.schemas ORDER BY name")
            == expected
        )
        assert (
            await values(
                console_api, "SELECT DISTINCT schema FROM config.tables ORDER BY 1"
            )
            == expected
        )

    @pytest.mark.parametrize(
        ("role", "schemas", "refused"),
        [
            pytest.param("dp_api", ["default__sales"], True, id="no-create-permission"),
            pytest.param(
                "dp_console", ["default__hr"], True, id="schema-outside-the-claim"
            ),
            pytest.param(
                "dp_console", ["default__sales"], False, id="schema-of-the-claim"
            ),
        ],
    )
    async def test_a_token_adds_a_schema_only_inside_its_claim(
        self, console_api: Postgres, role: str, schemas: list[str], refused: bool
    ) -> None:
        """Let the row policy decide who creates a schema."""
        await as_token(console_api, role, schemas, database_role=True)

        state = await refusal(
            console_api, "INSERT INTO config.schemas (name) VALUES ('default__sales')"
        )

        assert state == (INSUFFICIENT if refused else None)

    async def test_schedules_are_the_schedules_of_the_schemas_of_the_token(
        self, console_api: Postgres
    ) -> None:
        """Show each schedule with its schema, and hide the schedules of the other schemas."""
        await two_schemas(console_api)
        await add_schedule(console_api, "sync-default__sales")
        await add_schedule(console_api, "sync-default__hr")
        await add_schedule(console_api, "sync")
        await as_token(
            console_api, "dp_console", ["default__sales"], database_role=True
        )

        cursor = await console_api.connection.execute(
            b"SELECT name, schema FROM syncs.schedules ORDER BY name"
        )

        assert await cursor.fetchall() == [("sync-default__sales", "default__sales")]

    async def test_health_tells_a_schema_that_does_not_exist_from_one_that_does(
        self, console_api: Postgres
    ) -> None:
        """Say that a schema is provisioned when its schema exists in the database."""
        await add_schema(console_api, "default__sales", claim="cpf")
        await add_schema(console_api, "default__hr", claim="cpf", provisioned=False)
        await as_token(
            console_api,
            "dp_admin",
            ["default__sales", "default__hr"],
            database_role=True,
        )

        cursor = await console_api.connection.execute(
            b"SELECT name, schema_exists FROM api.health ORDER BY name"
        )

        assert await cursor.fetchall() == [
            ("default__hr", False),
            ("default__sales", True),
        ]


@pytest.mark.postgres
class TestConsoleWrappers:
    """The schema console keeps three one-line wrappers for one release. An older provider calls them."""

    async def test_the_schema_holds_only_the_three_wrappers(
        self, console_api: Postgres
    ) -> None:
        """A new object in console needs a decision, so the list is closed."""
        rows = await (
            await console_api.connection.execute(
                "SELECT c.relname FROM pg_class c WHERE c.relnamespace = 'console'::regnamespace AND c.relkind IN ('r', 'v') "
                "UNION ALL SELECT p.proname FROM pg_proc p WHERE p.pronamespace = 'console'::regnamespace ORDER BY 1"
            )
        ).fetchall()

        assert [row[0] for row in rows] == ["health", "permissions", "synced"]

    async def test_a_wrapper_gives_what_the_new_name_gives(
        self, console_api: Postgres
    ) -> None:
        """The old provider reads the same rows and the same permissions as the new one."""
        await two_schemas(console_api)
        await as_token(
            console_api, "dp_console", ["default__sales"], database_role=True
        )

        old = await (
            await console_api.connection.execute(
                "SELECT * FROM console.health ORDER BY 1"
            )
        ).fetchall()
        new = await (
            await console_api.connection.execute("SELECT * FROM api.health ORDER BY 1")
        ).fetchall()
        old_synced = await (
            await console_api.connection.execute(
                "SELECT * FROM console.synced ORDER BY 1, 2"
            )
        ).fetchall()
        new_synced = await (
            await console_api.connection.execute(
                "SELECT * FROM api.synced ORDER BY 1, 2"
            )
        ).fetchall()

        assert old == new
        assert old_synced == new_synced
        assert old != []
        assert await scalar(
            console_api, "SELECT console.permissions()"
        ) == await scalar(console_api, "SELECT config.permissions()")
        assert (
            await scalar(console_api, "SELECT 'read_sync' = ANY (config.permissions())")
            is True
        )

    @pytest.mark.parametrize("view", ["health", "synced"])
    async def test_a_wrapper_view_checks_the_grant_of_the_caller_on_the_new_view(
        self, console_api: Postgres, view: str
    ) -> None:
        """A wrapper view is security_invoker. Without the grant on api.<view>, the request role cannot read it by the old name."""
        await console_api.connection.execute(
            f"REVOKE SELECT ON api.{view} FROM dp_api".encode()
        )
        await as_token(
            console_api, "dp_console", ["default__sales"], database_role=True
        )

        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            await console_api.connection.execute(
                f"SELECT * FROM console.{view}".encode()
            )

    async def test_a_wrapper_hides_what_the_caller_may_not_see(
        self, console_api: Postgres
    ) -> None:
        """A wrapper view runs with the rights of the caller, so a token for another schema sees no row."""
        await two_schemas(console_api)
        await as_token(
            console_api, "dp_console", ["default__other"], database_role=True
        )

        rows = await (
            await console_api.connection.execute(
                "SELECT name FROM console.health WHERE name = 'default__sales'"
            )
        ).fetchall()

        assert rows == []

    async def test_no_wrapper_runs_for_the_public(self, console_api: Postgres) -> None:
        """The wrapper function has the grants of the old one, so only the request role runs it."""
        assert (
            await scalar(
                console_api,
                "SELECT has_function_privilege('public', 'console.permissions()', 'EXECUTE')",
            )
            is False
        )


@pytest.mark.postgres
class TestStartSync:
    """syncs.start_sync() and syncs.start_scope() check the token, and then queue the run."""

    async def test_queues_one_run_with_its_scope_and_the_user_name(
        self, console_api: Postgres
    ) -> None:
        """Queue run_sync for the schemas that the user asked for."""
        await two_schemas(console_api)
        await as_token(
            console_api, "dp_admin", ["default__sales", "default__hr"], user="lia"
        )

        run = await scalar(
            console_api, "SELECT syncs.start_sync(%s, %s)", ["default__hr"], []
        )

        cursor = await console_api.connection.execute(
            b"SELECT name, queue_name, status, authenticated_user FROM dbos.workflow_status WHERE workflow_uuid = %s",
            (run,),
        )
        assert await cursor.fetchall() == [("run_sync", "sync", "ENQUEUED", "lia")]
        assert await values(
            console_api,
            "SELECT schema_name FROM syncs.scope WHERE run_id = %s",
            run,
        ) == ["default__hr"]

    async def test_a_run_with_no_scope_covers_every_schema_of_the_token(
        self, console_api: Postgres
    ) -> None:
        """Default to the schemas that the token reaches, in order."""
        await two_schemas(console_api)
        await as_token(console_api, "dp_admin", ["default__sales", "default__hr"])

        scope = await scalar(console_api, "SELECT syncs.start_scope('{}', '{}')")

        assert scope == ["default__hr", "default__sales"]

    async def test_tables_alone_give_the_schemas_that_they_belong_to(
        self, console_api: Postgres
    ) -> None:
        """Start the schemas of the tables that the user chose."""
        await two_schemas(console_api)
        await as_token(console_api, "dp_admin", ["default__sales", "default__hr"])

        scope = await scalar(
            console_api, "SELECT syncs.start_scope('{}', %s)", ["p.d.staff"]
        )

        assert scope == ["default__hr"]

    @pytest.mark.parametrize(
        ("role", "schemas", "asked", "tables"),
        [
            pytest.param(
                "dp_api",
                ["default__sales"],
                ["default__sales"],
                [],
                id="no-start-permission",
            ),
            pytest.param(
                "dp_console",
                ["default__sales"],
                ["default__hr"],
                [],
                id="schema-outside-the-claim",
            ),
            pytest.param(
                "dp_console",
                ["default__sales"],
                [],
                ["p.d.staff"],
                id="table-outside-the-claim",
            ),
            pytest.param(
                "dp_console",
                ["default__sales"],
                [],
                ["p.d.nothing"],
                id="table-that-does-not-exist",
            ),
            pytest.param(
                "dp_console",
                ["other"],
                [],
                [],
                id="a-claim-with-no-schema-of-the-console",
            ),
        ],
    )
    async def test_refuses_what_the_token_does_not_reach(
        self,
        console_api: Postgres,
        role: str,
        schemas: list[str],
        asked: list[str],
        tables: list[str],
    ) -> None:
        """Answer insufficient privilege, and queue nothing."""
        await two_schemas(console_api)
        await as_token(console_api, role, schemas)
        before = await scalar(console_api, "SELECT count(*) FROM dbos.workflow_status")

        state = await refusal(
            console_api, "SELECT syncs.start_sync(%s, %s)", asked, tables
        )

        assert state == INSUFFICIENT
        assert (
            await scalar(console_api, "SELECT count(*) FROM dbos.workflow_status")
            == before
        )

    async def test_refuses_a_schema_that_the_provision_job_has_not_made(
        self, console_api: Postgres
    ) -> None:
        """Tell the user to wait, with a conflict, for a schema with no access policy yet."""
        await add_schema(console_api, "default__sales", claim="cpf", provisioned=False)
        await as_token(console_api, "dp_admin", ["default__sales"])

        state = await refusal(console_api, "SELECT syncs.start_sync('{}', '{}')")

        assert state == CONFLICT

    async def test_refuses_a_schema_that_is_not_in_the_console(
        self, console_api: Postgres
    ) -> None:
        """Say that the schema is unknown, for a request that names one that the console lacks."""
        await as_token(console_api, "dp_admin", ["*"])

        state = await refusal(
            console_api, "SELECT syncs.start_sync(%s, '{}')", ["default__ghost"]
        )

        assert state == BAD_REQUEST


@pytest.mark.postgres
class TestRunControl:
    """Cancel, resume and run again follow the status of the run and the schemas of the token."""

    @pytest.mark.parametrize(
        ("function", "status", "queued"),
        [
            pytest.param(
                "cancel_run", "ENQUEUED", "cancel_run", id="cancel-a-queued-run"
            ),
            pytest.param(
                "cancel_run", "PENDING", "cancel_run", id="cancel-a-running-run"
            ),
            pytest.param(
                "resume_run", "CANCELLED", "resume_run", id="resume-a-cancelled-run"
            ),
            pytest.param(
                "resume_run",
                "MAX_RECOVERY_ATTEMPTS_EXCEEDED",
                "resume_run",
                id="resume-a-run-that-gave-up",
            ),
        ],
    )
    async def test_queues_the_control_workflow_for_a_run_in_the_right_status(
        self, console_api: Postgres, function: str, status: str, queued: str
    ) -> None:
        """Hand the action to the control queue, with the run id as its argument."""
        await two_schemas(console_api)
        run = await start(console_api, ["default__sales"])
        await set_status(console_api, run, status)

        await console_api.connection.execute(
            f"SELECT syncs.run(action => '{function.removesuffix('_run')}', id => %s)".encode(),
            (run,),
        )

        cursor = await console_api.connection.execute(
            b"SELECT queue_name, authenticated_user FROM dbos.workflow_status WHERE name = %s",
            (queued,),
        )
        assert await cursor.fetchall() == [("control", "ana")]

    @pytest.mark.parametrize(
        ("function", "status"),
        [
            pytest.param("cancel_run", "SUCCESS", id="cancel-a-finished-run"),
            pytest.param("cancel_run", "CANCELLED", id="cancel-a-cancelled-run"),
            pytest.param("resume_run", "ENQUEUED", id="resume-a-queued-run"),
            pytest.param("resume_run", "SUCCESS", id="resume-a-finished-run"),
        ],
    )
    async def test_answers_a_conflict_for_a_run_in_the_wrong_status(
        self, console_api: Postgres, function: str, status: str
    ) -> None:
        """Refuse an action that the status of the run does not allow."""
        await two_schemas(console_api)
        run = await start(console_api, ["default__sales"])
        await set_status(console_api, run, status)

        assert (
            await refusal(
                console_api,
                f"SELECT syncs.run(action => '{function.removesuffix('_run')}', id => %s)",
                run,
            )
            == CONFLICT
        )

    @pytest.mark.parametrize(
        ("role", "schemas", "expected"),
        [
            pytest.param(
                "dp_api", ["default__sales"], INSUFFICIENT, id="no-control-permission"
            ),
            pytest.param(
                "dp_console", ["default__hr"], NOT_FOUND, id="run-of-another-schema"
            ),
            pytest.param(
                "dp_console", ["default__sales"], None, id="run-of-the-schema"
            ),
        ],
    )
    async def test_the_token_controls_only_the_runs_of_its_schemas(
        self,
        console_api: Postgres,
        role: str,
        schemas: list[str],
        expected: str | None,
    ) -> None:
        """Answer not found for a run that the token cannot see, and insufficient privilege without the right."""
        await two_schemas(console_api)
        run = await start(console_api, ["default__sales"])
        await as_token(console_api, role, schemas)

        assert (
            await refusal(
                console_api, "SELECT syncs.run(action => 'cancel', id => %s)", run
            )
            == expected
        )

    async def test_answers_not_found_for_a_run_that_does_not_exist(
        self, console_api: Postgres
    ) -> None:
        """Do not tell a missing run from a run that the token cannot see."""
        await two_schemas(console_api)
        await as_token(console_api, "dp_admin", ["default__sales"])

        assert (
            await refusal(
                console_api, "SELECT syncs.run(action => 'cancel', id => 'ghost')"
            )
            == NOT_FOUND
        )

    async def test_run_again_starts_a_new_run_for_the_schemas_of_the_old_one(
        self, console_api: Postgres
    ) -> None:
        """Copy the scope of a finished run to a new run."""
        await two_schemas(console_api)
        run = await start(console_api, ["default__sales", "default__hr"])
        await set_status(console_api, run, "ERROR")

        again = await scalar(console_api, "SELECT syncs.retry_run(%s)", run)

        assert again != run
        assert await values(
            console_api,
            "SELECT schema_name FROM syncs.scope WHERE run_id = %s ORDER BY 1",
            again,
        ) == ["default__hr", "default__sales"]

    async def test_run_again_keeps_only_the_schemas_that_the_token_reaches(
        self, console_api: Postgres
    ) -> None:
        """Do not widen the scope of a run for a user who sees part of it."""
        await two_schemas(console_api)
        run = await start(console_api, ["default__sales", "default__hr"])
        await set_status(console_api, run, "SUCCESS")
        await as_token(console_api, "dp_console", ["default__sales"])

        again = await scalar(console_api, "SELECT syncs.retry_run(%s)", run)

        assert await values(
            console_api,
            "SELECT schema_name FROM syncs.scope WHERE run_id = %s",
            again,
        ) == ["default__sales"]

    async def test_run_again_needs_a_run_that_has_finished(
        self, console_api: Postgres
    ) -> None:
        """Refuse to start a second copy of a run that is still queued."""
        await two_schemas(console_api)
        run = await start(console_api, ["default__sales"])

        assert await refusal(console_api, "SELECT syncs.retry_run(%s)", run) == CONFLICT


@pytest.mark.postgres
class TestScheduleControl:
    """A schedule serves one schema, so a token needs that schema to see and control it."""

    @pytest.mark.parametrize(
        ("operation", "cron", "action"),
        [
            pytest.param("pause", None, "pause_schedule", id="pause"),
            pytest.param("resume", None, "resume_schedule", id="resume"),
            pytest.param("set", "30 3 * * 1", "set_schedule", id="change-the-cron"),
        ],
    )
    async def test_queues_the_action_for_a_token_that_reaches_the_schema(
        self, console_api: Postgres, operation: str, cron: str | None, action: str
    ) -> None:
        """Hand the action to the control queue."""
        await two_schemas(console_api)
        await add_schedule(console_api, "sync-default__sales")
        await as_token(console_api, "dp_admin", ["default__sales"])
        await console_api.connection.execute(
            "SELECT syncs.schedule(action => %s, name => %s, cron => %s)",
            (operation, "sync-default__sales", cron),
        )
        assert await values(
            console_api,
            "SELECT queue_name FROM dbos.workflow_status WHERE name = %s",
            action,
        ) == ["control"]

    @pytest.mark.parametrize(
        ("role", "schemas", "expected"),
        [
            pytest.param(
                "dp_console", ["default__sales"], None, id="the-schema-of-the-schedule"
            ),
            pytest.param("dp_console", ["*"], None, id="every-schema-by-star"),
            pytest.param("dp_console", ["default__hr"], NOT_FOUND, id="another-schema"),
            pytest.param(
                "dp_api", ["default__sales"], INSUFFICIENT, id="no-control-permission"
            ),
            pytest.param(
                "dp_admin", ["default__hr"], None, id="grant_all-reaches-any-schema"
            ),
        ],
    )
    @pytest.mark.parametrize(
        "statement",
        [
            "SELECT syncs.schedule(action => 'pause', name => 'sync-default__sales')",
            "SELECT syncs.set_schedule('sync-default__sales', '30 3 * * 1')",
        ],
    )
    async def test_needs_the_schema_of_the_schedule_and_the_permission_to_control(
        self,
        console_api: Postgres,
        role: str,
        schemas: list[str],
        expected: str | None,
        statement: str,
    ) -> None:
        """Hide the schedule from a token for another schema, and refuse a token without control_sync."""
        await two_schemas(console_api)
        await add_schedule(console_api, "sync-default__sales")
        await as_token(console_api, role, schemas)

        assert await refusal(console_api, statement) == expected

    @pytest.mark.parametrize(
        "name",
        [
            pytest.param("ghost", id="no-schedule"),
            pytest.param("sync-ghost", id="a-schedule-of-no-schema"),
            pytest.param("sync", id="the-old-global-schedule"),
        ],
    )
    async def test_answers_not_found_for_a_schedule_that_the_schemas_do_not_have(
        self, console_api: Postgres, name: str
    ) -> None:
        """Name no schedule that DBOS lacks, that no schema owns, or that has no schema in its name."""
        await two_schemas(console_api)
        await add_schedule(console_api, "sync-ghost")
        await add_schedule(console_api, "sync")
        await as_token(console_api, "dp_admin", ["*"])

        assert (
            await refusal(
                console_api,
                "SELECT syncs.schedule(action => 'pause', name => %s)",
                name,
            )
            == NOT_FOUND
        )

    @pytest.mark.parametrize(
        "cron",
        ["@daily", "30 3 *", "30 3 * * 1 1 1 1", "30 3 * * ;"],
        ids=["native-alias", "three-fields", "eight-fields", "bad-character"],
    )
    async def test_delegates_cron_parsing_to_the_workflow(
        self, console_api: Postgres, cron: str
    ) -> None:
        await two_schemas(console_api)
        await add_schedule(console_api, "sync-default__sales")
        await as_token(console_api, "dp_admin", ["default__sales"])
        assert (
            await refusal(
                console_api,
                "SELECT syncs.schedule(action=>'set',name=>'sync-default__sales',cron=>%s)",
                cron,
            )
            is None
        )
        assert await values(
            console_api,
            "SELECT queue_name FROM dbos.workflow_status WHERE name='set_schedule'",
        ) == ["control"]

    async def test_empty_cron_is_not_a_schedule_command(
        self, console_api: Postgres
    ) -> None:
        await two_schemas(console_api)
        await add_schedule(console_api, "sync-default__sales")
        await as_token(console_api, "dp_admin", ["default__sales"])
        assert (
            await refusal(
                console_api,
                "SELECT syncs.schedule(action=>'set',name=>'sync-default__sales',cron=>'')",
            )
            == BAD_REQUEST
        )
        assert (
            await values(
                console_api,
                "SELECT queue_name FROM dbos.workflow_status WHERE name='set_schedule'",
            )
            == []
        )


@pytest.mark.postgres
class TestTableFiles:
    """api.files() lists the files of one table for a token that may read them."""

    async def test_lists_the_files_of_a_table_by_its_short_name(
        self, console_api: Postgres
    ) -> None:
        """Pass the part of the table name after the last dot to the function of the schema."""
        await two_schemas(console_api)
        await add_files_function(console_api, "default__sales")
        await as_token(console_api, "dp_admin", ["default__sales"])

        paths = await values(
            console_api,
            "SELECT path FROM api.files('default__sales', 'p.d.orders')",
        )

        assert paths == ["orders.parquet"]

    @pytest.mark.parametrize(
        ("role", "schemas", "schema", "table"),
        [
            pytest.param(
                "dp_console",
                ["default__sales"],
                "default__sales",
                "p.d.orders",
                id="no-files-permission",
            ),
            pytest.param(
                "dp_admin",
                ["default__sales"],
                "default__sales",
                "p.d.staff",
                id="table-of-another-schema",
            ),
            pytest.param(
                "dp_admin",
                ["default__sales"],
                "default__sales",
                "p.d.ghost",
                id="table-that-does-not-exist",
            ),
        ],
    )
    async def test_refuses_what_the_token_does_not_reach(
        self,
        console_api: Postgres,
        role: str,
        schemas: list[str],
        schema: str,
        table: str,
    ) -> None:
        """Answer insufficient privilege, with one answer for a table that is not there and one that is forbidden."""
        await two_schemas(console_api)
        await add_files_function(console_api, "default__sales")
        await as_token(console_api, role, schemas)

        state = await refusal(
            console_api, "SELECT * FROM api.files(%s, %s)", schema, table
        )

        assert state == INSUFFICIENT

    async def test_answers_a_conflict_for_an_encrypted_schema(
        self, console_api: Postgres
    ) -> None:
        """Say that the files of an encrypted schema cannot be read in a notebook."""
        await two_schemas(console_api)
        await add_files_function(console_api, "default__sales")
        await console_api.connection.execute(
            "UPDATE config.schemas SET encrypted = TRUE WHERE name = 'default__sales'"
        )
        await as_token(console_api, "dp_admin", ["default__sales"])

        state = await refusal(
            console_api,
            "SELECT * FROM api.files('default__sales', 'p.d.orders')",
        )

        assert state == CONFLICT


pytestmark = pytest.mark.postgres


@pytest.mark.postgres
class TestBoundProjectConsole:
    @pytest.mark.parametrize("role", ["dp_api", "dp_policy", "dp_console", "dp_admin"])
    async def test_same_schema_and_subject_do_not_cross_projects(
        self, console_api: Postgres, role: str
    ) -> None:
        await two_schemas(console_api)
        await console_api.connection.execute(
            "INSERT INTO config.projects(name) VALUES ('other')"
        )
        await add_schema(console_api, "other__sales", claim="cpf")
        run = await start(console_api, ["default__sales"])
        await add_schedule(console_api, "sync-default__sales")
        await add_files_function(console_api, "default__sales")
        await console_api.connection.execute(
            'INSERT INTO dbos.streams(workflow_uuid,key,"offset",value,serialization) '
            "VALUES (%s,'logs',0,%s,'portable_json')",
            (
                run,
                '{"time":"2026-01-01T00:00:00Z","level":"INFO","message":"private","schema":"default__sales"}',
            ),
        )
        assert await scalar(console_api, "SELECT count(*) FROM syncs.logs") == 1
        await as_token(
            console_api, role, ["*"], project="other", user="ana", database_role=True
        )
        for relation in ["config.schemas", "api.health"]:
            assert (
                await scalar(
                    console_api,
                    f"SELECT count(*) FROM {relation} WHERE name = 'default__sales'",
                )
                == 0
            )
        for relation in ["syncs.runs", "syncs.logs", "syncs.schedules"]:
            assert await scalar(console_api, f"SELECT count(*) FROM {relation}") == 0
        assert (
            await refusal(
                console_api,
                "SELECT syncs.run(action => 'start', schemas => ARRAY['default__sales'])",
            )
            == INSUFFICIENT
        )
        assert (
            await refusal(
                console_api,
                "SELECT * FROM api.files('default__sales','p.d.orders')",
            )
            == INSUFFICIENT
        )
