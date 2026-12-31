"""Step functions for source view reconciliation."""

import json
from typing import TYPE_CHECKING

from psycopg.rows import TupleRow

from sync.constants import PROTECTED_VIEW_NAMES
from sync.executor import Executor
from sync.models import SyncConfig, TableConfig
from sync.types import PostgresParams
from sync.utils import destination_name

from .mappings import (
    column_types_from_duckdb,
    publication_mapping,
    serving_definition_signature,
)

if TYPE_CHECKING:
    from sync.postgres import Postgres


def desired_views(
    config: SyncConfig, schema_names: set[str] | None = None
) -> set[tuple[str, str]]:
    """Return configured table views for selected schemas."""
    selected = set(config.schemas) if schema_names is None else schema_names
    return {
        (schema_name, table.table_name)
        for schema_name, schema_config in config.schemas.items()
        if schema_name in selected
        for table in schema_config.tables
    }


async def published_tables(
    pg_conn: Postgres, schema_names: list[str]
) -> dict[tuple[str, str], str | None]:
    """Read managed foreign tables and their publication signatures."""
    rows = await pg_conn.query(
        "SELECT * FROM data_proxy.published_tables(ARRAY(SELECT jsonb_array_elements_text(%s::jsonb)))",
        params=(json.dumps(schema_names),),
    )
    return {
        (str(schema), str(table)): None if signature is None else str(signature)
        for schema, table, signature in rows
    }


async def drop_view_objects(
    pg_conn: Postgres, schema_name: str, view_name: str
) -> None:
    """Unpublish one foreign table and its metadata atomically."""
    await pg_conn.execute(
        "SELECT data_proxy.unpublish(%s, %s)", params=(schema_name, view_name)
    )


async def drop_removed_views(pg_conn: Postgres, removed: set[tuple[str, str]]) -> None:
    """Drop functions and views for names no longer in the sync config."""
    for schema_name, view_name in removed:
        if view_name not in PROTECTED_VIEW_NAMES:
            await drop_view_objects(pg_conn, schema_name, view_name)


async def create_table_views(
    pg_conn: Postgres,
    schema: str,
    table: TableConfig,
    columns: list[tuple[str, str]],
    claim: str | None,
) -> None:
    """Publish the foreign table, metadata and grant in one transaction."""
    if len(columns) == 0:
        table_name = destination_name(table.resolved_schema, table.table_name)
        raise RuntimeError(f"DuckDB returned no columns for table {table_name}")

    executor: Executor[PostgresParams, list[TupleRow]] = Executor(conn=pg_conn)

    await executor.execute(
        "postgres/publish", params=publication_mapping(schema, table, columns, claim)
    )


async def reconcile_schema(
    pg_conn: Postgres,
    schema_name: str,
    config: SyncConfig,
    signatures: dict[tuple[str, str], str | None],
    table_names: set[str] | None,
    failed_tables: set[str] | None = None,
) -> bool:
    """Reconcile changed generated serving objects in one schema."""
    schema_config = config.schemas[schema_name]
    changed = False

    for table in schema_config.tables:
        if failed_tables is not None and table.name in failed_tables:
            continue
        if (
            table_names is not None
            and table.name not in table_names
            and (schema_name, table.table_name) in signatures
        ):
            continue
        columns = await column_types_from_duckdb(pg_conn, table)
        signature = serving_definition_signature(
            schema_name, table, columns, schema_config.claim
        )
        key = (schema_name, table.table_name)
        if signatures.get(key) == signature:
            continue
        await create_table_views(
            pg_conn, schema_name, table, columns, schema_config.claim
        )
        changed = True

    return changed
