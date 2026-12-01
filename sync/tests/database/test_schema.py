from asyncio import timeout
from time import perf_counter

import pytest
from psycopg import AsyncConnection
from psycopg.sql import SQL, Identifier, Literal

from sync.postgres import Postgres as PgBackend
from sync.schema import notify_postgrest, wait_for_standbys
from sync.settings import settings
from tests.fixtures.types import Postgres
from tests.helpers.console import names_of_scopes, role_setting
from tests.helpers.core import (
    helm_sql,
    scalar,
)
from tests.helpers.migrations import migration_sql


@pytest.mark.postgres
class TestReloadAndTriggers:
    """The reload and the console triggers."""

    async def test_reload_notifies_postgrest_and_does_not_wait_without_a_standby(
        self, postgres: Postgres
    ) -> None:
        """A listener on the pgrst channel gets the message at once when no standby streams."""
        async with (
            await AsyncConnection.connect(postgres.dsn, autocommit=True) as writer,
            await AsyncConnection.connect(postgres.dsn, autocommit=True) as listener,
        ):
            await listener.execute(b"LISTEN pgrst")
            started = perf_counter()

            await notify_postgrest(PgBackend(connection=writer))
            await wait_for_standbys(PgBackend(connection=writer))

            async with timeout(2):
                async for notification in listener.notifies():
                    assert notification.payload == "reload schema"
                    break
            assert perf_counter() - started < 1


@pytest.mark.postgres
class TestSchemaLifecycle:
    """The templates that create and remove the schemas and the state tables."""

    async def test_the_state_migration_makes_the_state_error_and_scope_tables(
        self, postgres: Postgres
    ) -> None:
        """The migration makes the three tables of the engine, and running it again changes nothing."""
        statement = migration_sql("console", "00002_state.sql").encode()

        await postgres.connection.execute(statement)
        await postgres.connection.execute(statement)

        assert (
            await scalar(
                postgres,
                "SELECT count(*) FROM information_schema.tables WHERE table_schema = %s AND table_name IN ('state', 'errors', 'scope')",
                settings.DBOS_APP_SCHEMA,
            )
            == 3
        )

    async def test_create_schema_makes_the_schema_once_and_lets_the_request_role_use_it(
        self, postgres: Postgres
    ) -> None:
        """Create a schema and give the request role usage of it, and run it again without an error."""
        name = f"{postgres.namespace.schema}_new"
        statement = helm_sql(
            "create_schema",
            {
                "schema": Identifier(name),
                "user_role": Identifier(settings.AUTH_USER_ROLE),
            },
        ).encode()

        await postgres.connection.execute(statement)
        await postgres.connection.execute(statement)

        assert (
            await scalar(
                postgres, "SELECT count(*) FROM pg_namespace WHERE nspname = %s", name
            )
            == 1
        )
        assert (
            await scalar(
                postgres,
                "SELECT has_schema_privilege(%s, %s, 'USAGE')",
                settings.AUTH_USER_ROLE,
                name,
            )
            is True
        )

    async def test_remove_schema_drops_the_schema_and_what_the_engine_kept_for_it(
        self, postgres: Postgres
    ) -> None:
        """The state, the scope and the errors of a removed schema go with it, and the other schemas keep theirs."""
        name = f"{postgres.namespace.schema}_gone"
        app = Identifier(settings.DBOS_APP_SCHEMA)
        await postgres.connection.execute(
            SQL(
                """
                CREATE SCHEMA {gone};
                CREATE VIEW {gone}.people AS SELECT 1 AS id;
                INSERT INTO {app}.state VALUES
                    ('p.d.people', '{{}}'), ('p.d.other', '{{}}');
                INSERT INTO {app}.scope VALUES
                    ('w1', 'r1', {name}, ''), ('w2', 'r2', 'kept', '');
                INSERT INTO {app}.errors (reason, fields) VALUES
                    ('table_blocked', '{{"table": "p.d.people"}}'),
                    ('table_blocked', '{{"table": "p.d.other"}}');
                INSERT INTO access.policy VALUES
                    ('ana', {name}::ltree, 'unit', '1'),
                    ('ana', {table}::ltree, 'unit', '1'),
                    ('ana', {kept}::ltree, 'unit', '1')
                """
            ).format(
                gone=Identifier(name),
                app=app,
                name=Literal(name),
                table=Literal(f"{name}.people"),
                kept=Literal(f"{name}_other"),
            )
        )
        statement = helm_sql(
            "remove_schema",
            {"schema": Identifier(name), "name": Literal(name), "app_schema": app},
        ).encode()

        await postgres.connection.execute(statement)
        await postgres.connection.execute(statement)

        assert (
            await scalar(
                postgres, "SELECT count(*) FROM pg_namespace WHERE nspname = %s", name
            )
            == 0
        )
        cursor = await postgres.connection.execute(
            SQL(
                """
                SELECT
                    (SELECT array_agg(table_name) FROM {app}.state
                     WHERE table_name IN ('p.d.people', 'p.d.other')),
                    (SELECT array_agg(schema_name) FROM {app}.scope
                     WHERE workflow_id IN ('w1', 'w2')),
                    (SELECT array_agg(fields ->> 'table') FROM {app}.errors
                     WHERE fields ->> 'table' IN ('p.d.people', 'p.d.other'))
                """
            ).format(app=app)
        )
        assert await cursor.fetchone() == (["p.d.other"], ["kept"], ["p.d.other"])
        assert await names_of_scopes(postgres, name) == [f"{name}_other"]

    async def test_drop_catalog_schema_drops_the_metadata_schema_and_is_repeatable(
        self, postgres: Postgres
    ) -> None:
        """The catalog database keeps one metadata schema for each application schema."""
        name = f"{postgres.namespace.schema}_catalog"
        await postgres.connection.execute(
            SQL(
                "CREATE SCHEMA {}; CREATE TABLE {}.ducklake_snapshot (id integer)"
            ).format(Identifier(name), Identifier(name))
        )
        statement = helm_sql(
            "drop_catalog_schema", {"schema": Identifier(name)}
        ).encode()

        await postgres.connection.execute(statement)
        await postgres.connection.execute(statement)

        assert (
            await scalar(
                postgres, "SELECT count(*) FROM pg_namespace WHERE nspname = %s", name
            )
            == 0
        )


@pytest.mark.postgres
class TestDbSchemasSetting:
    """set_db_schemas and reset_db_schemas keep the list of schemas that PostgREST serves."""

    async def test_sets_the_schemas_as_a_setting_of_the_serving_role_and_resets_them(
        self, postgres: Postgres
    ) -> None:
        """Store the comma-separated list, and remove it so that the environment applies again."""
        await postgres.connection.execute(b"CREATE ROLE serving_t NOLOGIN")
        assert await role_setting(postgres, "serving_t") is None

        await postgres.connection.execute(
            helm_sql(
                "set_db_schemas",
                {
                    "serving_role": Identifier("serving_t"),
                    "db_schemas": Literal("a,b,console"),
                },
            ).encode()
        )

        assert (
            await role_setting(postgres, "serving_t") == "pgrst.db_schemas=a,b,console"
        )

        await postgres.connection.execute(
            helm_sql(
                "reset_db_schemas", {"serving_role": Identifier("serving_t")}
            ).encode()
        )

        assert await role_setting(postgres, "serving_t") is None

    async def test_a_second_set_replaces_the_first(self, postgres: Postgres) -> None:
        """Keep one value, the last one."""
        await postgres.connection.execute(b"CREATE ROLE serving_t NOLOGIN")

        for schemas in ("a,console", "a,b,console"):
            await postgres.connection.execute(
                helm_sql(
                    "set_db_schemas",
                    {
                        "serving_role": Identifier("serving_t"),
                        "db_schemas": Literal(schemas),
                    },
                ).encode()
            )

        assert (
            await role_setting(postgres, "serving_t") == "pgrst.db_schemas=a,b,console"
        )


pytestmark = pytest.mark.postgres
