"""BigQuery ingestion source adapter."""

import json
import re
from dataclasses import dataclass, field, replace
from pathlib import Path
from typing import TYPE_CHECKING, ClassVar

from psycopg.sql import SQL, Composable, Identifier, Literal
from pydantic import BaseModel, ConfigDict

from sync.utils import sha256_hex

from .clients import BigQuery
from .models import BIGQUERY_TABLE_REFERENCE_PATTERN
from .partitions import (
    parse_table_reference,
    physical_partitions,
    table_modified,
)

if TYPE_CHECKING:
    from sync.sources.connections import Connection
    from sync.sources.partitions import PartitionRequest, PhysicalPartition


class BigQuerySourceSettings(BaseModel):
    """Non-secret settings accepted by the BigQuery source."""

    model_config: ClassVar[ConfigDict] = ConfigDict({"extra": "forbid"})


@dataclass
class BigQuerySource:
    """Build BigQuery expressions and isolate clients by named connection."""

    name: str = "bigquery"
    settings: BigQuerySourceSettings = field(default_factory=BigQuerySourceSettings)
    connection: str = ""
    key_path: Path | None = None
    clients: dict[str, BigQuery] = field(default_factory=dict)

    def configure(self, name: str, connection: Connection) -> BigQuerySource:
        """Configure one connection without changing the registered adapter."""
        return replace(
            self,
            settings=BigQuerySourceSettings.model_validate(connection.settings),
            connection=name,
            key_path=(
                None
                if connection.credentials_directory is None
                else connection.credentials_directory / "key.json"
            ),
            clients={},
        )

    def validate(self, table: str) -> None:
        """Reject a non-BigQuery project.dataset.table reference."""
        if re.fullmatch(BIGQUERY_TABLE_REFERENCE_PATTERN, table) is None:
            raise ValueError(f"Invalid BigQuery table reference: {table}")

    def catalog(self, table: str) -> str:
        """Return a safe catalog identity for this connection and project."""
        self.validate(table)
        reference = parse_table_reference(table)
        return "source_" + sha256_hex(json.dumps([self.connection, reference.project]))

    def prepare(self, table: str) -> Composable:
        """Attach a read-only catalog with an explicit per-connection secret."""
        catalog = Identifier(self.catalog(table))
        reference = parse_table_reference(table)
        statements: list[Composable] = [SQL("LOAD bigquery")]
        secret = SQL("")
        if self.key_path is not None:
            statements.append(
                SQL(
                    "CREATE SECRET IF NOT EXISTS {} (TYPE bigquery, "
                    "SERVICE_ACCOUNT_PATH {}, SCOPE {})"
                ).format(
                    catalog,
                    Literal(str(self.key_path)),
                    Literal("data-proxy://" + self.catalog(table)),
                )
            )
            secret = SQL(", SECRET {}").format(catalog)
        statements.append(
            SQL("ATTACH IF NOT EXISTS {} AS {} (TYPE bigquery, READ_ONLY{})").format(
                Literal("project=" + reference.project), catalog, secret
            )
        )
        return SQL("; ").join(statements) + SQL(";")

    def scan(self, table: str) -> Composable:
        """Read through the explicitly authenticated catalog."""
        catalog = self.catalog(table)
        reference = parse_table_reference(table)
        return Identifier(catalog, reference.dataset, reference.table)

    async def modified(self, table: str) -> str:
        """Return the BigQuery modification value for one source table."""
        return await table_modified(await self.client_for(table), table)

    async def partitions(
        self, request: PartitionRequest
    ) -> tuple[str, dict[str, PhysicalPartition]]:
        """Return the BigQuery partition signature and physical partitions."""
        return await physical_partitions(
            await self.client_for(request.table),
            request.table,
            json.dumps(request.config, sort_keys=True),
            request.keep_latest,
        )

    async def client_for(self, table: str) -> BigQuery:
        """Return this connection's cached client for the table project."""
        self.validate(table)
        reference = parse_table_reference(table)
        client = self.clients.get(reference.project)
        if client is None:
            client = await BigQuery.create(reference.project, self.key_path)
            self.clients[reference.project] = client
        return client

    async def close(self) -> None:
        """Close every cached project client."""
        for client in self.clients.values():
            await client.close()
        self.clients.clear()
