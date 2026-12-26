"""The application schema and the PostgREST reload operations."""

from typing import TYPE_CHECKING

from psycopg.rows import TupleRow

from .executor import Executor
from .types import PostgresParams

if TYPE_CHECKING:
    from .postgres import Postgres


async def notify_postgrest(pg_conn: Postgres) -> None:
    """Tell PostgREST to reload its schema, after every standby replayed the change."""
    await Executor[PostgresParams, list[TupleRow]](conn=pg_conn).execute(
        "postgres/notify_postgrest"
    )
    await pg_conn.commit()


async def wait_for_standbys(pg_conn: Postgres) -> None:
    """Wait until every streaming standby replayed what the primary has written."""
    await Executor[PostgresParams, list[TupleRow]](conn=pg_conn).execute(
        "postgres/wait_for_standbys"
    )
