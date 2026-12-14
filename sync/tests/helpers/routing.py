import json
from typing import Final

from psycopg.rows import TupleRow
from psycopg.sql import SQL, Identifier, Literal
from psycopg.types.json import Jsonb

from sync.executor import Executor
from sync.settings import settings
from sync.types import (
    DatabaseRow,
    PostgresParams,
)
from sync.views.mappings import scope_path
from tests.constants import (
    ROUTED_TABLE,
)
from tests.fixtures.types import Postgres
from tests.helpers.core import (
    execute_sql,
    fetch_all,
    set_setting,
)


async def insert_access_policy(
    pg: Postgres,
    subject: str,
    unit_type: str,
    unit_id: str,
    *,
    scope: str | None = None,
) -> None:
    """Insert one grant into access.policies, at the scope of the test schema unless the test gives another."""
    await execute_sql(
        pg,
        "postgres/insert_access_policy",
        params={
            "subject": subject,
            "scope": scope_path(pg.namespace.schema) if scope is None else scope,
            "unit_type": unit_type,
            "unit_id": unit_id,
        },
    )


async def grant_unit(pg: Postgres, subject: str) -> None:
    """Act as the subject and grant it the unit u1."""
    await set_setting(pg, "app.claim_sub", subject)
    await insert_access_policy(pg, subject, "unit", "u1")


async def grant_everything(pg: Postgres, subject: str = "u") -> None:
    """Act as the subject and give it the wildcard grant (*, *), which reads every row of the schema."""
    await set_setting(pg, "app.claim_sub", subject)
    await insert_access_policy(pg, subject, "*", "*")


STUB_COLUMNS: Final = [
    ("unit_id", "VARCHAR"),
    ("grp", "VARCHAR"),
    ("qty", "BIGINT"),
    ("day", "DATE"),
    ("flag", "BOOLEAN"),
    ("tags", "JSON"),
    ("ratio", "DOUBLE"),
    ("label", "VARCHAR"),
    ("amount", "DECIMAL(18,2)"),
    ("stamp", "TIMESTAMP"),
]


async def install_table_function(
    pg: Postgres,
    *,
    has_rls: bool,
    fallbacks: list[str],
    rls_type: str = "VARCHAR",
    rules: list[dict[str, str]] | None = None,
    columns: list[tuple[str, str]] | None = None,
) -> None:
    """Render the private scan executor over the stub source helpers. A table without row rules (`has_rls=False`) has no unit mapping."""
    from sync.views.mappings import function_columns, rls_mappings_json

    described = function_columns(
        [("source", "VARCHAR"), ("arg1", "VARCHAR"), ("arg2", "VARCHAR")]
        if columns is None
        else columns,
        raw_json=True,
    )
    await Executor[PostgresParams, list[TupleRow]](conn=pg.backend).execute(
        "postgres/views/create_executor",
        mapping={
            "schema": pg.namespace.identifier,
            "app_schema": Identifier(settings.DBOS_APP_SCHEMA),
            "function_name": Identifier("t_fn"),
            "dl_function": Identifier("t_dl_fn"),
            "duckdb_view": "dl_t",
            "columns": described,
            "claim_setting": Literal("app.claim_sub"),
            "rls_mappings": Literal(
                json.dumps(
                    rls_mappings_json(
                        rules
                        if rules is not None
                        else [
                            {
                                "column": "unit_id",
                                "unit_type": "unit",
                                "duckdb_type": rls_type,
                                "group": "",
                            }
                        ]
                        if has_rls
                        else []
                    )
                )
            ),
            "filter_columns": Literal("{}"),
            "source_table": Literal(ROUTED_TABLE),
            "fallback_sources": [
                {
                    "name": name,
                    "function": Identifier(
                        f"t_{'bq_fn' if name == 'bigquery' else name}"
                    ),
                    "view": "source_t",
                }
                for name in fallbacks
            ],
            "user_role": Identifier(settings.AUTH_USER_ROLE),
            "schema_literal": Literal(pg.namespace.schema),
            "scope_path": Literal(scope_path(pg.namespace.schema, "t")),
        },
    )


async def install_executor_stub(
    pg: Postgres,
    *,
    has_rls: bool,
    fallbacks: list[str],
    max_rows: int = 1000,
) -> None:
    """Write the row of `meta` for the stub table and create the wrappers of the test schema."""
    columns = [
        ("unit_id", "VARCHAR"),
        ("grp", "VARCHAR"),
        ("qty", "BIGINT"),
        ("day", "DATE"),
        ("flag", "BOOLEAN"),
        ("tags", "JSON"),
        ("ratio", "DOUBLE"),
        ("label", "VARCHAR"),
        ("amount", "DECIMAL(18,2)"),
        ("stamp", "TIMESTAMP"),
    ]
    mappings: list[dict[str, str | None]] = (
        [{"col": "unit_id", "ut": "unit", "ty": "VARCHAR", "grp": None}]
        if has_rls
        else []
    )
    await pg.connection.execute(
        SQL(
            "INSERT INTO {app}.meta (schema_name, table_name, source_table, scope_path, claim_setting, "
            "data_path, view, max_rows, column_names, rls_mappings, fallbacks) "
            "VALUES (%s, 't', %s, %s, 'app.claim_sub', 's3://unused', 'dl_t', %s, %s, %s, %s) "
            "ON CONFLICT (schema_name, table_name) DO UPDATE SET max_rows = excluded.max_rows, "
            "column_names = excluded.column_names, rls_mappings = excluded.rls_mappings, fallbacks = excluded.fallbacks"
        ).format(app=Identifier(settings.DBOS_APP_SCHEMA)),
        (
            pg.namespace.schema,
            ROUTED_TABLE,
            scope_path(pg.namespace.schema, "t"),
            max_rows,
            [name for name, _ in columns],
            Jsonb(mappings),
            Jsonb([{"name": name} for name in fallbacks]),
        ),
    )
    await install_schema_rpc(pg)


async def install_schema_rpc(pg: Postgres) -> None:
    """Create the wrappers agg, hll and changes in the test schema, as the sync does for a data schema."""
    await Executor[PostgresParams, list[TupleRow]](conn=pg.backend).execute(
        "postgres/create_schema_rpc",
        mapping={
            "schema": pg.namespace.identifier,
            "schema_literal": Literal(pg.namespace.schema),
            "app_schema": Identifier(settings.DBOS_APP_SCHEMA),
            "user_role": Identifier(settings.AUTH_USER_ROLE),
        },
    )


async def act_as_token(
    pg: Postgres, role: str, schemas: str, *, project: str | None = None
) -> None:
    """Give the connection the permissions of one role and the schemas claim of a token.

    The settings last for the whole session, so they survive a commit. rbac.load()
    sets them for one transaction, as the pre-request function does for a request.
    """
    entries: list[str] = schemas.split(",") if schemas != "" else []
    project = (
        project
        if project is not None
        else next(
            (name.partition("__")[0] for name in entries if "__" in name), "default"
        )
    )
    short_entries = [name.removeprefix(f"{project}__") for name in entries]
    short = ",".join(short_entries)
    physical = ",".join(
        name if name == "*" else f"{project}__{name}" for name in short_entries
    )
    await pg.connection.execute(
        "SELECT set_config('rbac.project', %s, false), set_config('app.claim_project', %s, false)",
        (project, project),
    )
    await pg.connection.execute(
        """
        SELECT
            set_config(
                'rbac.permissions',
                coalesce((SELECT permissions::text FROM rbac.roles WHERE name = %s), ''),
                false
            ),
            set_config('rbac.schemas', %s::text[]::text, false),
            set_config('app.claim_role', %s, false),
            set_config('app.claim_schemas', %s, false)
        """,
        (role, physical.split(",") if len(physical) > 0 else [], role, short),
    )


async def call_table_function(
    pg: Postgres, role: str = "dp_api", schemas: str | None = None
) -> list[DatabaseRow]:
    """Call the scan executor as a token with one role and, by default, the test schema in its claim."""
    await act_as_token(pg, role, pg.namespace.schema if schemas is None else schemas)
    return await fetch_all(
        pg,
        "postgres/select_table_function",
        mapping={"app_schema": Identifier(settings.DBOS_APP_SCHEMA)},
    )


async def add_files_function(pg: Postgres, schema: str) -> None:
    """Add a stand-in for the function that lists the files of a table, which the sync worker makes."""
    await pg.connection.execute(
        f"""
        CREATE FUNCTION {schema}.files(table_name text)
        RETURNS TABLE (path text, size_bytes bigint, delete_file text)
        LANGUAGE sql AS $$ SELECT table_name || '.parquet', 10::bigint, NULL::text $$
        """.encode()
    )
