from collections.abc import Iterator

import psycopg
import pytest
from psycopg.rows import TupleRow

from tests.constants import POSTGRES_URL
from tests.fixtures.types import Postgres
from tests.helpers.rbac import install_rbac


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
