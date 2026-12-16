import psycopg
import pytest
from psycopg.sql import SQL, Identifier, Literal

from sync.models import (
    BackendConfig,
    FullTable,
    SchemaConfig,
    SyncConfig,
    TableConfig,
)
from sync.postgres import Postgres as PgBackend
from sync.settings import settings
from sync.views import stages
from sync.views.reconcile import reconcile_views
from tests.fixtures.types import Postgres
from tests.helpers.core import (
    fetch_all,
    function_exists,
    helm_sql,
    relation_exists,
    scalar,
)
from tests.helpers.rbac import install_rbac
from tests.helpers.routing import install_table_function
from tests.helpers.state import (
    initialize_schemas,
    reconcile_one_table,
)


@pytest.mark.postgres
class TestInstalledObjects:
    """The functions and views that the reconcile installs for each table."""

    async def test_every_security_definer_function_pins_its_search_path(
        self, table_function: Postgres
    ) -> None:
        """A function that runs with its owner rights must not trust the search_path of the caller."""
        await install_table_function(
            table_function, has_rls=True, fallbacks=["bigquery"]
        )
        await install_rbac(table_function)
        await table_function.connection.execute(
            helm_sql(
                "recover_orphaned_workflows",
                {
                    "schema": Identifier(settings.DBOS_APP_SCHEMA),
                    "application_name": Literal("app"),
                },
            ).encode()
        )

        cursor = await table_function.connection.execute(
            """
            SELECT p.oid::regprocedure::text
            FROM pg_proc AS p
            INNER JOIN pg_namespace AS n ON p.pronamespace = n.oid
            WHERE n.nspname = ANY(%s) AND p.prosecdef AND NOT EXISTS (
                SELECT FROM unnest(coalesce(p.proconfig, '{}')) AS c
                WHERE c LIKE 'search_path=pg_catalog%%'
            )
            """,
            ([table_function.namespace.schema, settings.DBOS_APP_SCHEMA, "rbac"],),
        )

        assert await cursor.fetchall() == []

    async def test_reconcile_creates_the_view_and_every_managed_function(
        self, postgres: Postgres, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Publication creates a foreign table without private table readers."""
        prior_reference_helper = await function_exists(
            postgres, settings.DBOS_APP_SCHEMA, "plan_sources(text, text[])"
        )
        await reconcile_one_table(postgres, monkeypatch, [("cpf", "BIGINT")])
        schema = postgres.namespace.schema

        assert [
            await relation_exists(postgres, schema, "people"),
            await function_exists(postgres, schema, "people_fn()"),
            await function_exists(
                postgres, schema, "people_dl_fn(text, text, boolean)"
            ),
            await function_exists(postgres, schema, "changes(text, bigint, bigint)"),
            await function_exists(postgres, schema, "snapshot()"),
            await function_exists(
                postgres,
                settings.DBOS_APP_SCHEMA,
                "plan_sources(text, text[])",
            ),
            await function_exists(postgres, schema, "people_bq_fn(text, text)"),
        ] == [True, False, False, False, False, prior_reference_helper, False]
        assert (
            await scalar(
                postgres,
                "SELECT c.relkind FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace "
                "WHERE n.nspname=%s AND c.relname='people'",
                schema,
            )
            == "f"
        )

    async def test_reconcile_rejects_unmanaged_views(self, postgres: Postgres) -> None:
        """A hard cut never deletes an unrelated view or its functions."""
        schema = postgres.namespace.identifier
        await postgres.connection.execute(
            SQL(
                "CREATE FUNCTION {}.people_fn() RETURNS TABLE(cpf bigint) "
                "LANGUAGE sql AS 'SELECT 1::bigint'; "
                "CREATE VIEW {}.people AS SELECT * FROM {}.people_fn(); "
                "CREATE FUNCTION {}.agg(text) RETURNS json LANGUAGE sql AS 'SELECT NULL::json'; "
                "CREATE FUNCTION {}.hll(text,text,text,integer) RETURNS json LANGUAGE sql AS 'SELECT NULL::json'"
            ).format(schema, schema, schema, schema, schema)
        )
        with pytest.raises(psycopg.errors.WrongObjectType):
            async with postgres.connection.transaction():
                await stages.create_table_views(
                    postgres.backend,
                    postgres.namespace.schema,
                    FullTable(name=f"p.{postgres.namespace.schema}.people"),
                    [("cpf", "BIGINT")],
                    None,
                )
        name = postgres.namespace.schema
        assert await function_exists(postgres, name, "people_fn()")
        assert await function_exists(postgres, name, "agg(text)")
        assert await function_exists(postgres, name, "hll(text,text,text,integer)")
        assert (
            await scalar(
                postgres,
                "SELECT c.relkind FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace "
                "WHERE n.nspname=%s AND c.relname='people'",
                name,
            )
            == "v"
        )

    async def test_reconcile_repairs_missing_publication_metadata(
        self, postgres: Postgres, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """A table comment alone cannot hide a missing publication row."""
        await reconcile_one_table(postgres, monkeypatch, [("cpf", "BIGINT")])
        await postgres.connection.execute(
            "DELETE FROM data_proxy.meta WHERE schema_name = %s AND table_name = 'people'",
            (postgres.namespace.schema,),
        )
        await reconcile_one_table(postgres, monkeypatch, [("cpf", "BIGINT")])
        assert (
            await scalar(
                postgres,
                "SELECT count(*) FROM data_proxy.meta WHERE schema_name = %s AND table_name = 'people'",
                postgres.namespace.schema,
            )
            == 1
        )

    async def test_reconcile_declares_variant_as_jsonb(
        self, postgres: Postgres, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """The generated foreign table exposes VARIANT as native PostgreSQL JSONB."""
        await reconcile_one_table(postgres, monkeypatch, [("payload", "VARIANT")])
        assert (
            await scalar(
                postgres,
                "SELECT format_type(a.atttypid,a.atttypmod) FROM pg_attribute a "
                "JOIN pg_class c ON c.oid=a.attrelid JOIN pg_namespace n ON n.oid=c.relnamespace "
                "WHERE n.nspname=%s AND c.relname='people' AND a.attname='payload'",
                postgres.namespace.schema,
            )
            == "jsonb"
        )

    async def test_reconcile_publishes_bigquery_without_a_private_helper(
        self, postgres: Postgres, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Read backends reach metadata without creating source reader functions."""
        await reconcile_one_table(
            postgres,
            monkeypatch,
            [("cpf", "BIGINT")],
            backends=[
                BackendConfig(backend="duckdb", source="ducklake"),
                BackendConfig(backend="duckdb", source="bigquery"),
            ],
        )
        assert not await function_exists(
            postgres, postgres.namespace.schema, "people_bq_fn(text, text)"
        )
        assert await scalar(
            postgres,
            "SELECT backends FROM data_proxy.meta WHERE schema_name = %s AND table_name = 'people'",
            postgres.namespace.schema,
        ) == [
            {"backend": "duckdb", "source": "ducklake"},
            {"backend": "duckdb", "source": "bigquery"},
        ]

    async def test_reconcile_replaces_the_columns_of_the_view_after_a_source_change(
        self, postgres: Postgres, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """A new source column reaches the view without dropping it."""
        await reconcile_one_table(
            postgres, monkeypatch, [("cpf", "BIGINT"), ("name", "VARCHAR")]
        )
        await reconcile_one_table(
            postgres,
            monkeypatch,
            [("cpf", "BIGINT"), ("name", "VARCHAR"), ("active", "BOOLEAN")],
        )

        rows = await fetch_all(
            postgres,
            "postgres/view_columns",
            params={"schema_name": postgres.namespace.schema, "table_name": "people"},
        )

        assert [row[0] for row in rows] == ["cpf", "name", "active"]

    async def test_reconcile_of_one_table_leaves_the_other_tables_of_the_schema_alone(
        self, postgres: Postgres, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """A source change reaches only the table that the reconcile names, and the others stay."""
        schema = postgres.namespace.schema
        config = SyncConfig(
            schemas={
                schema: SchemaConfig(
                    tables=[
                        FullTable(name=f"p.{schema}.people"),
                        FullTable(name=f"p.{schema}.pets"),
                    ]
                )
            }
        )
        columns = [("cpf", "BIGINT")]

        async def source_columns(
            _pg_conn: PgBackend, _table: TableConfig
        ) -> list[tuple[str, str]]:
            return columns

        monkeypatch.setattr(stages, "column_types_from_duckdb", source_columns)
        await initialize_schemas(postgres.backend, config)
        await reconcile_views(postgres.backend, config)
        columns = [("cpf", "BIGINT"), ("name", "VARCHAR")]

        await reconcile_views(
            postgres.backend, config, [schema], {schema: {f"p.{schema}.people"}}
        )

        names = {
            view: [
                row[0]
                for row in await fetch_all(
                    postgres,
                    "postgres/view_columns",
                    params={"schema_name": schema, "table_name": view},
                )
            ]
            for view in ("people", "pets")
        }
        assert names == {"people": ["cpf", "name"], "pets": ["cpf"]}

    async def test_reconcile_of_a_table_with_a_long_name_needs_no_reload_the_second_time(
        self, postgres: Postgres, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """A long table name needs no function of its own, so the second reconcile finds nothing to change."""
        schema = postgres.namespace.schema
        config = SyncConfig(
            schemas={
                schema: SchemaConfig(tables=[FullTable(name=f"p.{schema}.{'t' * 60}")])
            }
        )

        async def source_columns(
            _pg_conn: PgBackend, _table: TableConfig
        ) -> list[tuple[str, str]]:
            return [("cpf", "BIGINT")]

        monkeypatch.setattr(stages, "column_types_from_duckdb", source_columns)
        await initialize_schemas(postgres.backend, config)
        assert await reconcile_views(postgres.backend, config) is True

        assert await reconcile_views(postgres.backend, config) is False

    async def test_reconcile_of_an_unchanged_table_keeps_the_objects_of_its_view(
        self, postgres: Postgres, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """An idle run reconciles every table, so a table that didn't change must keep its view and functions."""
        schema = postgres.namespace.schema
        config = SyncConfig(
            schemas={
                schema: SchemaConfig(tables=[FullTable(name=f"p.{schema}.people")])
            }
        )

        async def source_columns(
            _pg_conn: PgBackend, _table: TableConfig
        ) -> list[tuple[str, str]]:
            return [("cpf", "BIGINT")]

        async def object_ids() -> list[tuple[str, int]]:
            cursor = await postgres.connection.execute(
                """
                SELECT p.proname, p.oid::int
                FROM pg_proc AS p
                WHERE p.pronamespace = (SELECT oid FROM pg_namespace WHERE nspname = %(schema)s)
                UNION ALL
                SELECT c.relname, c.oid::int
                FROM pg_class AS c
                WHERE c.relnamespace = (SELECT oid FROM pg_namespace WHERE nspname = %(schema)s)
                  AND c.relkind = 'f'
                ORDER BY 1
                """,
                {"schema": schema},
            )
            return [(str(name), int(oid)) for name, oid in await cursor.fetchall()]

        monkeypatch.setattr(stages, "column_types_from_duckdb", source_columns)
        await initialize_schemas(postgres.backend, config)
        first = await reconcile_views(postgres.backend, config)
        before = await object_ids()

        second = await reconcile_views(postgres.backend, config)

        assert (first, second, await object_ids()) == (True, False, before)

    async def test_reconcile_drops_the_views_and_functions_that_the_config_dropped(
        self, postgres: Postgres, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """A table that leaves the config loses its view and its functions."""
        await reconcile_one_table(postgres, monkeypatch, [("cpf", "BIGINT")])
        schema = postgres.namespace.schema

        await reconcile_views(
            postgres.backend, SyncConfig(schemas={schema: SchemaConfig(tables=[])})
        )

        assert [
            await relation_exists(postgres, schema, "people"),
            await function_exists(postgres, schema, "people_fn()"),
            await function_exists(
                postgres, schema, "people_dl_fn(text, text, boolean)"
            ),
            await function_exists(postgres, schema, "changes(text, bigint, bigint)"),
            await scalar(
                postgres,
                f"SELECT count(*) FROM {settings.DBOS_APP_SCHEMA}.meta WHERE schema_name = %s",
                schema,
            ),
        ] == [False, False, False, False, 0]


pytestmark = pytest.mark.postgres
