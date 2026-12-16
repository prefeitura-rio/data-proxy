from collections.abc import Iterator

import psycopg
import pytest
from psycopg.rows import TupleRow
from psycopg.sql import Identifier

from sync.executor import Executor
from sync.settings import settings
from sync.types import PostgresParams
from tests.constants import FULL, POSTGRES_URL, ROUTED_TABLE
from tests.fixtures.types import Postgres
from tests.helpers.core import execute_sql
from tests.helpers.rbac import install_rbac
from tests.helpers.routing import install_executor_stub
from tests.helpers.state import put_state

ROUTING_TEMPLATES = (
    "quoting",
    "snapshot",
    "coverage",
    "plan",
    "response",
    "scan",
    "scan_aggregate",
    "ranges",
    "generic",
)


@pytest.fixture
async def routing(postgres: Postgres) -> Postgres:
    """Install the routing functions in the test transaction."""
    for template in ROUTING_TEMPLATES:
        await Executor[PostgresParams, list[TupleRow]](conn=postgres.backend).execute(
            f"postgres/views/routing/{template}",
            mapping={"schema": Identifier(settings.DBOS_APP_SCHEMA)},
        )
    return postgres


@pytest.fixture
async def table_function(routing: Postgres) -> Postgres:
    """Install helpers that report the arguments the per-table function passes."""
    await execute_sql(
        routing,
        "postgres/create_routing_stubs",
        mapping={"schema": routing.namespace.identifier},
    )
    return routing


@pytest.fixture
async def executor_stub(routing: Postgres) -> Postgres:
    """Install a DuckLake helper with six rows, for the aggregate function."""
    await execute_sql(
        routing,
        "postgres/create_aggregate_stubs",
        mapping={"schema": routing.namespace.identifier},
    )
    return routing


@pytest.fixture
async def rbac(postgres: Postgres) -> Postgres:
    """Install the rbac schema from the real rules file in the test transaction."""
    await install_rbac(postgres)
    await postgres.connection.execute(
        "SELECT set_config('app.claim_project', 'default', false)"
    )
    return postgres


@pytest.fixture
def rbac_connection(database: str) -> Iterator[psycopg.Connection[TupleRow]]:
    """Give a property test one synchronous connection to the test database."""
    with psycopg.connect(f"{POSTGRES_URL}/{database}") as connection:
        yield connection
        connection.rollback()


@pytest.fixture
async def ruled_aggregate(executor_stub: Postgres) -> Postgres:
    """Install the aggregate function for a table with row rules."""
    await install_executor_stub(executor_stub, has_rls=True)
    await put_state(executor_stub, ROUTED_TABLE, FULL)
    return executor_stub
