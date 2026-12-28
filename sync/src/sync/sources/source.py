"""Contracts and registry for external synchronization sources."""

from dataclasses import dataclass, field
from typing import TYPE_CHECKING, Protocol, Self, runtime_checkable

if TYPE_CHECKING:
    from psycopg.sql import Composable

    from .connections import Connection
    from .partitions import PartitionRequest, PhysicalPartition


class Source(Protocol):
    """One configured external synchronization source."""

    name: str

    def configure(self, name: str, connection: Connection) -> Self:
        """Return a fresh adapter configured for one named connection."""
        ...

    def validate(self, table: str) -> None:
        """Reject a table reference that this source cannot read."""
        ...

    def prepare(self, table: str) -> Composable:
        """Return the DuckDB setup statements for this connection and table."""
        ...

    def scan(self, table: str) -> Composable:
        """Return a SQL-safe DuckDB FROM expression for a valid table reference."""
        ...

    async def modified(self, table: str) -> str:
        """Return a stable modification value for one source table."""
        ...

    async def close(self) -> None:
        """Release every client held by this source."""
        ...


@runtime_checkable
class PartitionedSource(Source, Protocol):
    """A source that supports physical partition synchronization."""

    async def partitions(
        self, request: PartitionRequest
    ) -> tuple[str, dict[str, PhysicalPartition]]:
        """Return the current partition signature and physical partitions."""
        ...


@dataclass
class Sources:
    """Registry of external source dataclass instances."""

    sources: dict[str, Source] = field(default_factory=dict)

    def register(self, sources: list[Source]) -> Self:
        """Register source instances by their configured names."""
        for source in sources:
            if source.name in self.sources:
                raise ValueError(f"source already registered: {source.name}")
            self.sources[source.name] = source
        return self

    def configure(self, name: str) -> Source:
        """Resolve a connection name, then configure its registered adapter type."""
        from sync.settings import settings

        connection = settings.connections.get(name)
        if connection is None:
            raise ValueError(f"unknown connection: {name}")
        source = self.sources.get(connection.type)
        if source is None:
            known = ", ".join(sorted(self.sources))
            raise ValueError(
                f"unknown source type: {connection.type} (known sources: {known})"
            )
        return source.configure(name, connection)
