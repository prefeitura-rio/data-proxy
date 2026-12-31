"""Typed plugin configuration read from the plugins directory.

Each file maps every plugin name to its configuration. This module reads only the entries of the
plugins that this service uses and ignores all others.
"""

from pathlib import Path
from typing import Annotated, ClassVar, Final, Literal

from pydantic import (
    BaseModel,
    ConfigDict,
    Field,
    JsonValue,
    TypeAdapter,
    field_validator,
)

from .sources.connections import Connection
from .types import NonEmptyString

CREDENTIALS_ROOT: Final = Path("/sources")


class Credentials(BaseModel):
    """The Secret that holds the credentials of one connection."""

    model_config: ClassVar[ConfigDict] = ConfigDict(
        extra="forbid", populate_by_name=True
    )

    existing_secret: Annotated[str, Field(alias="existingSecret")] = ""


class SourceConfig(BaseModel):
    """One raw connection of the plugin configuration. It holds no secret data."""

    model_config: ClassVar[ConfigDict] = ConfigDict(extra="forbid")

    type: Literal["bigquery"]
    settings: dict[str, JsonValue] = Field(default_factory=dict)
    credentials: Credentials = Field(default_factory=Credentials)
    credentials_directory: Annotated[
        Path | None, Field(alias="credentialsDirectory")
    ] = None

    @field_validator("credentials_directory", mode="before")
    @classmethod
    def reject_empty_directory(cls, value: object) -> object:
        """Distinguish an absent directory from an empty path."""
        if value == "":
            raise ValueError("Credentials directory must not be empty")
        return value

    def connection(self, name: str) -> Connection:
        """Return the adapter connection. A mounted Secret sets the credential directory."""
        directory = self.credentials_directory
        if directory is None and self.credentials.existing_secret != "":
            directory = CREDENTIALS_ROOT / name
        return Connection(
            type=self.type, settings=self.settings, credentials_directory=directory
        )


class DuckDBWorker(BaseModel):
    """The `duckdb` entry of the sync plugin file."""

    model_config: ClassVar[ConfigDict] = ConfigDict(
        extra="ignore", populate_by_name=True
    )

    memory_limit: Annotated[str, Field(alias="memoryLimit")] = "1GB"
    threads: int = Field(default=2, gt=0)
    temp_directory: Annotated[str, Field(alias="tempDirectory")] = "/tmp/duckdb"  # ruff: ignore[hardcoded-temp-file]
    sources: list[NonEmptyString] = Field(default_factory=list)


class DuckLake(BaseModel):
    """The `ducklake` object of the backend entry."""

    model_config: ClassVar[ConfigDict] = ConfigDict(
        extra="ignore", populate_by_name=True
    )

    catalog_path: Annotated[NonEmptyString, Field(alias="catalogPath")] = "ducklake"
    target_file_size: Annotated[str, Field(alias="targetFileSize")] = "512MB"
    snapshot_expiration: Annotated[str, Field(alias="snapshotExpiration")] = "7d"
    max_snapshots: Annotated[int, Field(alias="maxSnapshots", gt=0)] = 5
    max_compacted_files: Annotated[int, Field(alias="maxCompactedFiles", gt=0)] = 10
    rewrite_delete_threshold: Annotated[
        float, Field(alias="rewriteDeleteThreshold", gt=0, le=1)
    ] = 0.95

    @field_validator("snapshot_expiration")
    @classmethod
    def validate_snapshot_expiration(cls, value: str) -> str:
        """Require a positive integer followed by d (days)."""
        if not value.endswith("d") or not value[:-1].isdigit() or int(value[:-1]) <= 0:
            raise ValueError("snapshotExpiration must be like '7d'")
        return value


class DuckDBBackend(BaseModel):
    """The `pg_data_proxy_duckdb` entry of the data-proxy plugin file."""

    model_config: ClassVar[ConfigDict] = ConfigDict(extra="ignore")

    ducklake: DuckLake = Field(default_factory=DuckLake)
    sources: dict[NonEmptyString, SourceConfig] = Field(default_factory=dict)

    @property
    def connections(self) -> dict[str, Connection]:
        """Return the adapter connections by name."""
        return {name: raw.connection(name) for name, raw in self.sources.items()}


def read_entry(directory: Path, file: str, plugin: str) -> object:
    """Return the configuration of one plugin, and fail when the file or the entry is absent."""
    path = directory / file
    document = TypeAdapter(dict[str, JsonValue]).validate_json(path.read_bytes())
    if plugin not in document:
        raise ValueError(f"{path} has no entry for plugin {plugin}")
    return document[plugin]


def read_duckdb_worker(directory: Path) -> DuckDBWorker:
    """Read the sync worker configuration of the DuckDB plugin."""
    return DuckDBWorker.model_validate(read_entry(directory, "sync.json", "duckdb"))


def read_duckdb_backend(directory: Path) -> DuckDBBackend:
    """Read the backend configuration of the DuckDB plugin."""
    return DuckDBBackend.model_validate(
        read_entry(directory, "data-proxy.json", "pg_data_proxy_duckdb")
    )
