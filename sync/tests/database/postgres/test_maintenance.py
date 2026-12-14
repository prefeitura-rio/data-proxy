import json
from time import time
from typing import Final

import pytest
from psycopg.sql import SQL, Identifier, Literal

from sync.templates import render_template
from tests.constants import (
    TEST_SQL_DIR,
)
from tests.fixtures.types import Postgres, Psql
from tests.helpers.core import (
    execute_sql,
    fetch_all,
    function_exists,
    helm_sql,
    psql_script,
    relation_exists,
    scalar,
)

HOUR_MS: Final = 3_600_000


@pytest.mark.postgres
class TestMaintenanceTemplates:
    """The templates that clean up stale objects, prune old rows and recover workflows."""

    async def test_cleanup_stale_objects_drops_only_views_missing_from_the_config(
        self, postgres: Postgres, psql: Psql
    ) -> None:
        """Drops only views missing from the config, with their table and aggregate functions."""
        schema = postgres.namespace.schema
        target = postgres.namespace.identifier
        try:
            psql.run(
                psql_script(
                    f"INSERT INTO data_proxy.meta (schema_name, table_name, source_table, scope_path, claim_setting, data_path, view, max_rows, column_names, rls_mappings, fallbacks) "
                    f"SELECT '{schema}', t, t, t, 'c', 'p', 'v', 1, '{{}}', '[]', '[]' FROM unnest(ARRAY['stale', 'kept']) AS t",
                    render_template(
                        "postgres/create_view",
                        {"schema": target, "view_name": Identifier("kept")},
                        root=TEST_SQL_DIR,
                    ),
                    render_template(
                        "postgres/create_view",
                        {"schema": target, "view_name": Identifier("stale")},
                        root=TEST_SQL_DIR,
                    ),
                    render_template(
                        "postgres/create_stub_function",
                        {"schema": target, "function_name": Identifier("stale_fn")},
                        root=TEST_SQL_DIR,
                    ),
                    helm_sql(
                        "call_cleanup_stale_objects",
                        {
                            "schema": Identifier("data_proxy"),
                            "schema_argument": Literal(schema),
                        },
                    ),
                ),
                {
                    "config": json.dumps(
                        {
                            "schemas": {
                                schema: {"tables": [{"name": f"p.{schema}.kept"}]}
                            }
                        }
                    )
                },
            )

            assert [
                await relation_exists(postgres, schema, "kept"),
                await relation_exists(postgres, schema, "stale"),
                await function_exists(postgres, schema, "stale_fn()"),
                await scalar(
                    postgres,
                    f"SELECT array_agg(table_name ORDER BY table_name) FROM data_proxy.meta WHERE schema_name = '{schema}'",
                ),
            ] == [True, False, False, ["kept"]]

        finally:
            psql.run(
                psql_script(
                    f"DELETE FROM data_proxy.meta WHERE schema_name = '{schema}'"
                )
            )

    @pytest.mark.parametrize(
        "selected_only", [False, True], ids=["all-configured", "one-schema"]
    )
    async def test_cleanup_respects_schema_selection_and_reserved_views(
        self, postgres: Postgres, psql: Psql, selected_only: bool
    ) -> None:
        first = postgres.namespace.schema
        sibling, unconfigured = first + "_other", first + "_outside"
        schemas = [first, sibling, unconfigured]
        statements: list[str] = []
        for schema in schemas:
            statements.append(
                SQL("CREATE SCHEMA IF NOT EXISTS {}")
                .format(Identifier(schema))
                .as_string()
            )
            for name in ["stale", "kept", "access_policy", "access_log"]:
                statements.append(
                    SQL("CREATE VIEW {}.{} AS SELECT 1 AS id")
                    .format(Identifier(schema), Identifier(name))
                    .as_string()
                )
            statements.append(
                SQL(
                    "CREATE FUNCTION {}.stale_fn() RETURNS integer LANGUAGE SQL AS 'SELECT 1'"
                )
                .format(Identifier(schema))
                .as_string()
            )
            statements.append(
                f"INSERT INTO data_proxy.meta (schema_name,table_name,source_table,scope_path,claim_setting,data_path,view,max_rows,column_names,rls_mappings,fallbacks) SELECT '{schema}',t,t,t,'c','p','v',1,'{{}}','[]','[]' FROM unnest(ARRAY['stale','kept']) t"
            )
        command = helm_sql(
            "call_cleanup_stale_objects",
            {
                "schema": Identifier("data_proxy"),
                "schema_argument": Literal(first if selected_only else None),
            },
        )
        try:
            psql.run(
                psql_script(*statements, command),
                {
                    "config": json.dumps(
                        {
                            "schemas": {
                                schema: {"tables": [{"name": "p.d.kept"}]}
                                for schema in [first, sibling]
                            }
                        }
                    )
                },
            )
            for schema in schemas:
                removed = schema == first or (schema == sibling and not selected_only)
                assert await relation_exists(postgres, schema, "stale") is not removed
                assert (
                    await function_exists(postgres, schema, "stale_fn()") is not removed
                )
                for name in ["kept", "access_policy", "access_log"]:
                    assert await relation_exists(postgres, schema, name)
                assert await scalar(
                    postgres,
                    "SELECT array_agg(table_name ORDER BY table_name) FROM data_proxy.meta WHERE schema_name = %s",
                    schema,
                ) == (["kept"] if removed else ["kept", "stale"])
        finally:
            cleanup = [
                SQL("DELETE FROM data_proxy.meta WHERE schema_name = {}")
                .format(Literal(schema))
                .as_string()
                for schema in schemas
            ]
            cleanup.extend(
                SQL("DROP SCHEMA IF EXISTS {} CASCADE")
                .format(Identifier(schema))
                .as_string()
                for schema in [sibling, unconfigured]
            )
            psql.run(psql_script(*cleanup))

    async def test_prune_access_log_keeps_only_recent_rows(
        self, postgres: Postgres, psql: Psql
    ) -> None:
        """Keeps only the rows of the log that are newer than the retention."""
        for subject, age in (("stale", "100 days"), ("recent", "1 day")):
            await postgres.connection.execute(
                b"INSERT INTO access.audit VALUES (%s, 'sales', 'unit', 'unit_1', 'insert', now() - %s::interval)",
                (subject, age),
            )
        await postgres.connection.commit()

        try:
            psql.run(
                psql_script(helm_sql("call_prune_access_log", {})),
                {"retention": "90 days"},
            )

            assert await fetch_all(
                postgres, "postgres/access_log_entries", mapping={}
            ) == [("recent", "unit", "unit_1", "insert")]
        finally:
            await postgres.connection.execute(b"CALL access.prune_log('0 seconds')")
            await postgres.connection.commit()

    @pytest.mark.parametrize(
        ("status", "age_days", "kept"),
        [
            pytest.param("SUCCESS", 100, False, id="old-success"),
            pytest.param("ERROR", 100, False, id="old-error"),
            pytest.param("CANCELLED", 100, False, id="old-cancelled"),
            pytest.param(
                "MAX_RECOVERY_ATTEMPTS_EXCEEDED", 100, False, id="old-max-attempts"
            ),
            pytest.param("SUCCESS", 1, True, id="recent-success"),
            pytest.param("PENDING", 100, True, id="old-pending"),
            pytest.param("ENQUEUED", 100, True, id="old-enqueued"),
        ],
    )
    async def test_prune_workflows_deletes_only_old_finished_workflows(
        self,
        isolated_postgres: Postgres,
        status: str,
        age_days: int,
        kept: bool,
    ) -> None:
        """Deletes a finished workflow older than the retention with its scope rows, and keeps the others."""
        postgres = isolated_postgres
        psql = Psql(postgres.connection.info.dbname)
        target = postgres.namespace.identifier
        dbos = {"dbos_schema": Identifier("dbos")}
        workflow = f"{postgres.namespace.schema}-workflow"
        try:
            await execute_sql(
                postgres,
                "postgres/insert_aged_workflow",
                mapping=dbos,
                params={
                    "workflow_uuid": workflow,
                    "status": status,
                    "updated_at": int(time() * 1000) - age_days * 24 * HOUR_MS,
                },
            )
            await postgres.connection.execute(
                "INSERT INTO syncs.scope (workflow_id, run_id, schema_name) VALUES (%s, 'r1', 's1')",
                (workflow,),
            )
            await postgres.connection.commit()

            psql.run(
                psql_script(
                    helm_sql("call_prune_workflows", {"schema": target}),
                ),
                {"retention": "90 days"},
            )

            assert await fetch_all(
                postgres,
                "postgres/select_workflows",
                mapping=dbos,
                params={"prefix": workflow},
            ) == ([(workflow, status, True)] if kept else [])
            assert await scalar(
                postgres,
                "SELECT count(*) FROM syncs.scope",
            ) == (1 if kept else 0)
        finally:
            await postgres.connection.rollback()
            await execute_sql(
                postgres,
                "postgres/delete_workflows",
                mapping=dbos,
                params={"prefix": workflow},
            )
            await postgres.connection.commit()

    @pytest.mark.parametrize(
        ("age_days", "kept"),
        [
            pytest.param(100, False, id="old-error"),
            pytest.param(1, True, id="recent-error"),
        ],
    )
    async def test_prune_workflows_deletes_only_errors_older_than_the_retention(
        self,
        isolated_postgres: Postgres,
        age_days: int,
        kept: bool,
    ) -> None:
        """The errors table has no other owner of its rows, so the same retention that ends a run ends its error."""
        postgres = isolated_postgres
        psql = Psql(postgres.connection.info.dbname)
        target = postgres.namespace.identifier
        await postgres.connection.execute(
            "INSERT INTO syncs.error_log (reason, fields, recorded_at) "
            "VALUES ('prune_probe', '{}', now() - make_interval(days => %s))",
            (age_days,),
        )
        await postgres.connection.commit()

        psql.run(
            psql_script(
                helm_sql("call_prune_workflows", {"schema": target}),
            ),
            {"retention": "90 days"},
        )

        assert await scalar(
            postgres,
            "SELECT count(*) FROM syncs.error_log WHERE reason = 'prune_probe'",
        ) == (1 if kept else 0)
        await postgres.connection.execute(
            "DELETE FROM syncs.error_log WHERE reason = 'prune_probe'"
        )
        await postgres.connection.commit()

    async def test_recover_orphaned_workflows_re_enqueues_only_orphaned_workflows(
        self, postgres: Postgres, psql: Psql, dbos_schema: str
    ) -> None:
        """Re enqueues only orphaned workflows."""
        schema = postgres.namespace.schema
        dbos = {"dbos_schema": Identifier(dbos_schema)}
        prefix = f"{schema}-"
        now_ms = int(time() * 1000)
        workflows = {
            "orphaned": (schema, "q", "gone", HOUR_MS),
            "live-executor": (schema, "q", "live", HOUR_MS),
            "within-grace": (schema, "q", "gone", 0),
            "other-application": (f"{schema}_other", "q", "gone", HOUR_MS),
            "not-queued": (schema, None, "gone", HOUR_MS),
        }
        try:
            for name, (application, queue, executor, age_ms) in workflows.items():
                await execute_sql(
                    postgres,
                    "postgres/insert_workflow",
                    mapping=dbos,
                    params={
                        "workflow_uuid": f"{prefix}{name}",
                        "application_name": application,
                        "queue_name": queue,
                        "executor_id": executor,
                        "started_at_epoch_ms": now_ms - age_ms,
                    },
                )
            await postgres.connection.commit()

            psql.run(
                psql_script(
                    helm_sql(
                        "recover_orphaned_workflows",
                        {
                            "schema": postgres.namespace.identifier,
                            "application_name": Literal(schema),
                        },
                    ),
                    helm_sql(
                        "call_recover_orphaned_workflows",
                        {
                            "schema": postgres.namespace.identifier,
                            "live_executor_ids": Literal(json.dumps(["live"])),
                            "grace_seconds": "60",
                        },
                    ),
                )
            )

            assert await fetch_all(
                postgres,
                "postgres/select_workflows",
                mapping=dbos,
                params={"prefix": prefix},
            ) == [
                (f"{prefix}live-executor", "PENDING", False),
                (f"{prefix}not-queued", "PENDING", False),
                (f"{prefix}orphaned", "ENQUEUED", True),
                (f"{prefix}other-application", "PENDING", False),
                (f"{prefix}within-grace", "PENDING", False),
            ]
        finally:
            await postgres.connection.rollback()
            await execute_sql(
                postgres,
                "postgres/delete_workflows",
                mapping=dbos,
                params={"prefix": prefix},
            )
            await postgres.connection.commit()


pytestmark = pytest.mark.postgres
