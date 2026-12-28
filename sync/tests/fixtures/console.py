import json
from collections.abc import AsyncIterator
from contextlib import AsyncExitStack

import psycopg
import pytest
from psycopg import AsyncConnection
from psycopg.sql import SQL, Identifier

from sync.settings import settings
from sync.templates import render_template
from tests.constants import TEST_SQL_DIR
from tests.fixtures.types import Postgres
from tests.helpers.access import act_as_token
from tests.helpers.console import add_projects, add_schemas
from tests.helpers.core import scalar


@pytest.fixture
async def console_api(rbac: Postgres, dbos_schema: str) -> Postgres:
    """Give the test the console schema over the DBOS tables and the real rules of rbac.toml."""
    return rbac


async def add_schema(
    pg: Postgres, name: str, *, claim: str | None = None, provisioned: bool = True
) -> None:
    """Add a schema to the console by its name `<project>__<schema>`. A provisioned schema exists in the database."""
    project, _, short_name = name.partition("__")
    await pg.connection.execute(
        "INSERT INTO config.schemas (connection, project, short_name, claim) VALUES ('test', %s, %s, %s)",
        (project, short_name, claim),
    )

    if provisioned:
        await pg.connection.execute(
            SQL("CREATE SCHEMA IF NOT EXISTS {}").format(Identifier(name))
        )


async def add_table(
    pg: Postgres,
    name: str,
    schema: str,
    *,
    cache_ttl: int | None = None,
    rls: tuple[str, str] | None = None,
) -> None:
    """Add a table of a schema, with a row rule when `rls` has a column and a attribute."""
    await pg.connection.execute(
        "INSERT INTO config.tables (name, schema, cache_ttl) VALUES (%s, %s, %s)",
        (name, schema, cache_ttl),
    )

    if rls is not None:
        await pg.connection.execute(
            "INSERT INTO config.rls (table_name, column_name, attribute) VALUES (%s, %s, %s)",
            (name, *rls),
        )


async def as_token(
    pg: Postgres,
    role: str,
    schemas: list[str],
    *,
    project: str | None = None,
    user: str = "ana",
    database_role: bool = False,
) -> None:
    """Set one project, short schema claims and the subject for a request.

    With database_role, use the request role so PostgreSQL applies row policies.
    """
    await act_as_token(pg, role, ",".join(schemas), project=project)
    bound = str(await scalar(pg, "SELECT current_setting('rbac.project')"))
    await pg.connection.execute(
        "SELECT set_config('request.jwt.claims', %s, false)",
        (
            json.dumps(
                {
                    "preferred_username": user,
                    "role": role,
                    "project": bound,
                    "schemas": [name.removeprefix(f"{bound}__") for name in schemas],
                }
            ),
        ),
    )

    if database_role:
        await use_database_role(pg)


async def use_database_role(pg: Postgres) -> None:
    """Switch the connection to the database role of the requests, so the row policies of the console apply."""
    await pg.connection.execute(
        SQL(
            "GRANT USAGE ON SCHEMA rbac TO {role}; "
            "GRANT EXECUTE ON FUNCTION rbac.can(text), rbac.reaches(text), rbac.reaches(text, text) TO {role}; "
            "SET LOCAL ROLE {role}"
        ).format(role=Identifier(settings.AUTH_USER_ROLE))
    )


async def refusal(pg: Postgres, sql: str, *params: object) -> str | None:
    """Run a statement that the database may refuse, and return the SQLSTATE of the refusal.

    The statement runs in a savepoint, so the test transaction stays usable.
    """
    try:
        async with pg.connection.transaction():
            await pg.connection.execute(sql.encode(), params)
    except psycopg.Error as error:
        return error.sqlstate

    return None


@pytest.fixture
async def claim_database(
    isolated_postgres: Postgres,
) -> AsyncIterator[tuple[AsyncConnection, AsyncConnection]]:
    """Provide two committed sessions over current claim checks and seeded configuration."""
    async with AsyncExitStack() as stack:
        first, second = [
            await stack.enter_async_context(
                await AsyncConnection.connect(isolated_postgres.dsn, autocommit=True)
            )
            for _ in range(2)
        ]
        await first.execute(
            render_template("postgres/claim_fixture", {}, root=TEST_SQL_DIR)
        )
        yield first, second


async def two_schemas(pg: Postgres) -> None:
    """Add two provisioned schemas, one table in each, and a row rule on the first."""
    await add_schema(pg, "default__sales", claim="cpf")
    await add_schema(pg, "default__hr", claim="cpf")
    await add_table(
        pg, "p.d.orders", "default__sales", cache_ttl=60, rls=("cpf", "cpf")
    )
    await add_table(pg, "p.d.staff", "default__hr")


async def start(
    pg: Postgres, schemas: list[str], tables: list[str] | None = None
) -> str:
    """Start a run as an administrator of every schema, and return its id."""
    await as_token(pg, "dp_admin", ["default__sales", "default__hr"])
    run = await scalar(
        pg,
        "SELECT syncs.start_sync(%s, %s)",
        schemas,
        [] if tables is None else tables,
    )
    assert isinstance(run, str)

    return run


async def seed(pg: Postgres) -> None:
    """Add two schemas with a claim, two tables, a partitioned table and two row rules."""
    await add_schema(pg, "default__sales", claim="cpf")
    await add_schema(pg, "default__hr", claim="cpf")
    await add_table(
        pg, "p.d.orders", "default__sales", cache_ttl=60, rls=("cpf", "cpf")
    )
    await pg.connection.execute(
        "INSERT INTO config.rls (table_name, column_name, attribute) VALUES ('p.d.orders', 'cnpj', 'cnpj')"
    )
    await add_table(pg, "p.d.staff", "default__hr")
    await pg.connection.execute(
        """
        INSERT INTO config.tables (name, schema, strategy, n, backends, partitioning, sort)
        VALUES ('p.d.events', 'default__sales', 'partitioned', 4,
          '[{"backend":"duckdb","source":"ducklake"},{"backend":"duckdb","source":"test"}]',
          '[{"column": "dt"}]', ARRAY['dt', 'id'])
        """
    )


async def add_policy_schema(
    pg: Postgres, name: str, grants: dict[str, list[tuple[str, str]]], claim: str
) -> None:
    """Add a provisioned schema, and give each subject the grants in the table access.policies at the scope of the schema."""
    await add_schema(pg, name, claim=claim)
    scope = name.replace("__", ".", 1)
    for subject, units in grants.items():
        for attribute, value in units:
            await pg.connection.execute(
                "INSERT INTO access.policies (subject, scope, attribute, value) VALUES (%s, %s, %s, %s)",
                (subject, scope, attribute, value),
            )


@pytest.fixture
async def claim_seed(console_api: Postgres) -> None:
    """Make two projects with schemas, and a schema of default."""
    await add_projects(console_api, "sales", "hr")
    await add_schemas(
        console_api,
        ("sales", "orders"),
        ("sales", "crm"),
        ("hr", "staff"),
        ("default", "sample"),
    )


@pytest.fixture
async def rows_seed(console_api: Postgres) -> None:
    """Make two projects with a schema each, and an empty project."""
    await add_projects(console_api, "sales", "hr", "empty")
    await add_schemas(console_api, ("sales", "orders"), ("hr", "staff"))
