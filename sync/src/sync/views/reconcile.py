"""Source view reconciliation pipeline."""

from dataclasses import dataclass, field
from typing import TYPE_CHECKING

from .stages import (
    desired_views,
    drop_removed_views,
    published_tables,
    reconcile_schema,
)

if TYPE_CHECKING:
    from sync.models import SyncConfig
    from sync.postgres import Postgres


@dataclass
class ReconciliationContext:
    """Pipeline state for one view reconciliation run."""

    pg_conn: Postgres
    config: SyncConfig
    schema_names: list[str]
    table_names: dict[str, set[str]] | None = None
    failed_tables: set[str] | None = None
    existing_views: set[tuple[str, str]] = field(default_factory=set)
    existing_view_signatures: dict[tuple[str, str], str | None] = field(
        default_factory=dict
    )
    postgrest_reload_required: bool = False

    async def detect(self) -> None:
        """Compare desired views and functions against the database state."""
        selected = set(self.schema_names)
        desired = desired_views(self.config, selected)

        self.existing_view_signatures = await published_tables(
            self.pg_conn, self.schema_names
        )
        self.existing_views = set(self.existing_view_signatures)
        self.postgrest_reload_required = self.existing_views != desired

    async def cleanup(self) -> None:
        """Drop views and functions no longer in the sync config."""
        selected = set(self.schema_names)
        desired = desired_views(self.config, selected)
        await drop_removed_views(self.pg_conn, self.existing_views - desired)

    async def reconcile(self) -> None:
        """Reconcile changed generated serving objects in planned schemas."""
        for schema_name in self.schema_names:
            table_names = (
                None
                if self.table_names is None
                else self.table_names.get(schema_name, set())
            )

            changed = await reconcile_schema(
                self.pg_conn,
                schema_name,
                self.config,
                self.existing_view_signatures,
                table_names,
                **(
                    {"failed_tables": self.failed_tables}
                    if self.failed_tables is not None
                    else {}
                ),
            )

            self.postgrest_reload_required = self.postgrest_reload_required or changed

    async def commit(self) -> bool:
        """Commit and report whether PostgREST must reload."""
        await self.pg_conn.commit()
        return self.postgrest_reload_required


async def reconcile_views(
    pg_conn: Postgres,
    config: SyncConfig,
    schema_names: list[str] | None = None,
    table_names: dict[str, set[str]] | None = None,
    failed_tables: set[str] | None = None,
) -> bool:
    """Reconcile planned PostgreSQL schemas and report a reload requirement."""
    selected = sorted(config.schemas) if schema_names is None else schema_names
    ctx = ReconciliationContext(
        pg_conn=pg_conn,
        config=config,
        schema_names=selected,
        table_names=table_names,
        failed_tables=failed_tables,
    )

    await ctx.detect()
    await ctx.cleanup()
    await ctx.reconcile()
    return await ctx.commit()
