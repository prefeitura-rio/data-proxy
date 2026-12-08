import json
from decimal import Decimal
from typing import Final

from psycopg.rows import TupleRow
from psycopg.sql import SQL, Identifier, Literal
from psycopg.types.json import Jsonb
from pydantic import TypeAdapter

from sync.executor import Executor
from sync.settings import settings
from sync.types import (
    DatabaseRow,
    PostgresParams,
)
from sync.views.mappings import scope_path
from tests.constants import (
    PROXY_FILTER_CASES,
    ROUTED_TABLE,
)
from tests.fixtures.types import FilterCase, Postgres
from tests.helpers.core import (
    execute_sql,
    fetch_all,
    response_headers,
    scalar,
    set_request_headers,
    set_setting,
)


async def render_filter_node(
    pg: Postgres, node: dict[str, object], columns: list[str]
) -> str | None:
    """Render one node of a filter tree with the columns that the table has."""
    rendered = await scalar(
        pg,
        "SELECT data_proxy.render_filter_node(%s::jsonb, %s::text[])",
        json.dumps(node),
        columns,
    )
    assert rendered is None or isinstance(rendered, str)
    return rendered


async def insert_access_policy(
    pg: Postgres,
    subject: str,
    unit_type: str,
    unit_id: str,
    *,
    scope: str | None = None,
) -> None:
    """Insert one grant into access.policy, at the scope of the test schema unless the test gives another."""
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


async def install_table_function(
    pg: Postgres,
    *,
    has_rls: bool,
    fallbacks: list[str],
    rls_type: str = "VARCHAR",
    rules: list[dict[str, str]] | None = None,
) -> None:
    """Render the per-table function over the stub source helpers. A table without row rules (`has_rls=False`) has no unit mapping."""
    from sync.views.mappings import function_columns, rls_mappings_json

    columns = function_columns(
        [("source", "VARCHAR"), ("arg1", "VARCHAR"), ("arg2", "VARCHAR")],
        raw_json=True,
    )
    await Executor[PostgresParams, list[TupleRow]](conn=pg.backend).execute(
        "postgres/views/create_function",
        mapping={
            "schema": pg.namespace.identifier,
            "app_schema": Identifier(settings.DBOS_APP_SCHEMA),
            "function_name": Identifier("t_fn"),
            "dl_function": Identifier("t_dl_fn"),
            "duckdb_view": "dl_t",
            "columns": columns,
            "claim_setting": Literal("app.claim_sub"),
            "has_rls": str(has_rls).lower(),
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


async def install_view_over_stub(
    pg: Postgres, *, mappings: list[dict[str, str | None]] | None = None
) -> None:
    """Render the table function and the boundary view that the sync stage creates, over the rows of the stub helper.

    The view is the object that PostgREST reads, so a test that reads it sees the types that a client sees.
    """
    from sync.views.mappings import boundary_view_mapping, function_columns

    await Executor[PostgresParams, list[TupleRow]](conn=pg.backend).execute(
        "postgres/views/create_function",
        mapping={
            "schema": pg.namespace.identifier,
            "app_schema": Identifier(settings.DBOS_APP_SCHEMA),
            "function_name": Identifier("t_fn"),
            "dl_function": Identifier("t_dl_fn"),
            "duckdb_view": "dl_t",
            "columns": function_columns(STUB_COLUMNS, raw_json=True),
            "claim_setting": Literal("app.claim_sub"),
            "rls_mappings": Literal(json.dumps([] if mappings is None else mappings)),
            "source_table": Literal(ROUTED_TABLE),
            "fallback_sources": [],
            "user_role": Identifier(settings.AUTH_USER_ROLE),
            "schema_literal": Literal(pg.namespace.schema),
            "scope_path": Literal(scope_path(pg.namespace.schema, "t")),
        },
    )
    await Executor[PostgresParams, list[TupleRow]](conn=pg.backend).execute(
        "postgres/views/create_view",
        mapping=boundary_view_mapping(
            pg.namespace.schema, "t_view", "t_fn", STUB_COLUMNS
        ),
    )


async def install_aggregate_function(
    pg: Postgres,
    *,
    has_rls: bool,
    fallbacks: list[str],
    extra_columns: int = 0,
    max_rows: int = 1000,
) -> None:
    """Write the row of `meta` for the stub table and create the wrappers of the test schema.

    The extra columns exist only in the metadata, to test a table with many columns.
    """
    from sync.views.mappings import meta_columns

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
        *[(f"extra_{index}", "BIGINT") for index in range(extra_columns)],
    ]
    mappings: list[dict[str, str | None]] = (
        [{"col": "unit_id", "ut": "unit", "ty": "VARCHAR", "grp": None}]
        if has_rls
        else []
    )
    await pg.connection.execute(
        SQL(
            "INSERT INTO {app}.meta (schema_name, table_name, source_table, scope_path, claim_setting, "
            "data_path, view, max_rows, columns, rls_mappings, fallbacks) "
            "VALUES (%s, 't', %s, %s, 'app.claim_sub', 's3://unused', 'dl_t', %s, %s, %s, %s) "
            "ON CONFLICT (schema_name, table_name) DO UPDATE SET max_rows = excluded.max_rows, "
            "columns = excluded.columns, rls_mappings = excluded.rls_mappings, fallbacks = excluded.fallbacks"
        ).format(app=Identifier(settings.DBOS_APP_SCHEMA)),
        (
            pg.namespace.schema,
            ROUTED_TABLE,
            scope_path(pg.namespace.schema, "t"),
            max_rows,
            Jsonb(meta_columns(columns)),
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


async def response_status(pg: Postgres) -> str | None:
    """Return the status that the function asked PostgREST to send, or None if it asked for none."""
    raw = await scalar(pg, "SELECT current_setting('response.status', true)")
    return None if raw is None or len(str(raw)) == 0 else str(raw)


async def call_aggregate_function(
    pg: Postgres,
    document: dict[str, object] | None,
    role: str = "dp_api",
    schemas: str | None = None,
    *,
    exact: bool = False,
) -> tuple[object, dict[str, str]]:
    """Call the aggregate function as a token, with the filter header of the document.

    The first value is the parsed answer. It is None when the function answers null.
    With `exact` a number with a fraction is a Decimal, so a test can compare every digit.
    """
    await act_as_token(pg, role, pg.namespace.schema if schemas is None else schemas)
    if document is not None:
        await set_request_headers(pg, {"x-ducklake-filter": json.dumps(document)})
    raw = await scalar(pg, f"SELECT data_proxy.agg('{pg.namespace.schema}', 't')::text")
    answer = (
        None
        if raw is None
        else json.loads(str(raw), parse_float=Decimal if exact else float)
    )
    return answer, await response_headers(pg)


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
                coalesce((SELECT wrapped FROM rbac.roles WHERE name = %s), ''),
                false
            ),
            set_config('rbac.schemas', ',' || %s || ',', false),
            set_config('app.claim_role', %s, false),
            set_config('app.claim_schemas', %s, false)
        """,
        (role, physical, role, short),
    )


async def call_table_function(
    pg: Postgres, role: str = "dp_api", schemas: str | None = None
) -> tuple[list[DatabaseRow], dict[str, str]]:
    """Call the per-table function as a token with one role and, by default, the test schema in its claim."""
    await act_as_token(pg, role, pg.namespace.schema if schemas is None else schemas)
    rows = await fetch_all(
        pg,
        "postgres/select_table_function",
        mapping={"schema": pg.namespace.identifier},
    )
    return rows, await response_headers(pg)


def proxy_filter_cases() -> list[FilterCase]:
    """Read the cases that the Lua parser specs share with the PostgreSQL filter tests."""
    return TypeAdapter(list[FilterCase]).validate_json(PROXY_FILTER_CASES.read_text())


type GroupColumn = str | tuple[str, str]


def aggregate(
    *items: dict[str, str],
    group: list[GroupColumn] | None = None,
    order: list[dict[str, object]] | None = None,
    limit: int | None = None,
    offset: int | None = None,
) -> dict[str, object]:
    """Build the filter document of an aggregate.

    A group column is a name, or a pair of the column and the alias.
    """
    body: dict[str, object] = {"items": list(items)}
    if group is not None:
        body["group"] = [
            {"column": entry, "alias": entry}
            if isinstance(entry, str)
            else {"column": entry[0], "alias": entry[1]}
            for entry in group
        ]
    tail = {"order": order, "limit": limit, "offset": offset}
    body.update({name: value for name, value in tail.items() if value is not None})
    return {"aggregate": body}


def by(
    column: str, *, descending: bool = False, nulls: str | None = None
) -> dict[str, object]:
    """Build one order entry."""
    entry: dict[str, object] = {"column": column, "descending": descending}
    if nulls is not None:
        entry["nulls"] = nulls
    return entry


def comparison(
    column: str, operator: str, value: object, *, negated: bool = False
) -> dict[str, object]:
    """Build one comparison node of a filter tree."""
    return {
        "kind": "comparison",
        "column": column,
        "operator": operator,
        "value": value,
        "negated": negated,
    }


def group(
    operator: str, *items: dict[str, object], negated: bool = False
) -> dict[str, object]:
    """Build one group node of a filter tree."""
    return {
        "kind": "group",
        "operator": operator,
        "items": list(items),
        "negated": negated,
    }


def total(alias: str = "n") -> dict[str, str]:
    """Build the aggregate item sum(qty)."""
    return {"fn": "sum", "column": "qty", "alias": alias}


def ordered(rows: object) -> list[dict[str, object]]:
    """Sort the rows by their text, because the function gives the groups in no order."""
    assert isinstance(rows, list)
    return sorted(rows, key=lambda row: json.dumps(row, sort_keys=True, default=str))


async def add_files_function(pg: Postgres, schema: str) -> None:
    """Add a stand-in for the function that lists the files of a table, which the sync worker makes."""
    await pg.connection.execute(
        f"""
        CREATE FUNCTION {schema}.files(table_name text)
        RETURNS TABLE (path text, size_bytes bigint, delete_file text)
        LANGUAGE sql AS $$ SELECT table_name || '.parquet', 10::bigint, NULL::text $$
        """.encode()
    )


async def fetch_all_rows(pg: Postgres, sql: str) -> list[dict[str, object]]:
    """Run a query and give its rows as dicts, with a number kept as it is, so the digits can be compared."""
    cursor = await pg.connection.execute(sql.encode())
    description = cursor.description
    assert description is not None
    names = [column.name for column in description]
    return [dict(zip(names, row, strict=True)) for row in await cursor.fetchall()]
