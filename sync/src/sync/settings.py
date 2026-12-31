"""Application settings loaded from environment variables."""

from functools import cached_property
from pathlib import Path
from typing import TYPE_CHECKING, ClassVar, Literal
from urllib.parse import urlsplit, urlunsplit

from pydantic import Field, SecretStr
from pydantic_settings import BaseSettings, SettingsConfigDict
from redis.asyncio import Redis

from .plugins import (
    DuckDBBackend,
    DuckDBWorker,
    read_duckdb_backend,
    read_duckdb_worker,
)
from .sources.connections import Connection

if TYPE_CHECKING:
    from dbos._queue import QueueRateLimit


class Settings(BaseSettings):
    """Settings for the data-proxy DBOS sync service."""

    model_config: ClassVar[SettingsConfigDict] = {
        "extra": "ignore",
        "env_file": ".env",
    }

    AUTH_USER_ROLE: str = "dp_api"
    DBOS_APPLICATION_NAME: str = "data-proxy-sync"
    DBOS_APPLICATION_VERSION: str = "9.0.0"
    DBOS_SHUTDOWN_TIMEOUT_SECONDS: int = Field(default=300, gt=0)
    DBOS_SYSTEM_DATABASE_URL: SecretStr = Field(default=...)
    DBOS_SYSTEM_SCHEMA: str = "dbos"
    DUCKLAKE_CATALOG_URL: SecretStr = Field(default=...)
    DUCKLAKE_COMMIT_MAX_ATTEMPTS: int = Field(default=60, gt=0)
    DUCKLAKE_COMMIT_RETRY_SECONDS: float = Field(default=1.0, gt=0)
    DUMP_BATCH_BYTES: int = Field(default=268_435_456, gt=0)
    DUMP_QUEUE_MAX_ATTEMPTS: int = Field(default=3, gt=0)
    DUMP_QUEUE_RATE_LIMIT: int = Field(default=0, ge=0)
    DUMP_QUEUE_WORKER_CONCURRENCY: int = Field(default=2, gt=0)
    LISTEN_QUEUES: str = ""
    MAX_REMOVALS: int = Field(default=10, gt=0)
    LOG_LEVEL: Literal["DEBUG", "INFO", "WARNING", "ERROR", "CRITICAL"] = "INFO"
    OTLP_LOGS_ENDPOINT: str = Field(default="")
    OTLP_METRICS_ENDPOINT: str = Field(default="")
    OTLP_TRACES_ENDPOINT: str = Field(default="")
    PLUGINS_CONFIG_DIR: Path = Path("/plugins")
    PG_DATABASE_URL: SecretStr = Field(default=...)
    PROXY_CACHE_REDIS_DB: int = Field(default=1, ge=0)
    REDIS_WRITE: SecretStr = SecretStr("redis://localhost:6379/0")
    S3_ACCESS_KEY: str = Field(default=...)
    S3_BUCKET: str = "test-bucket"
    S3_IDENTITIES: bool = False
    S3_ENDPOINT: str = "localhost:8333"
    S3_REGION: str = "us-east-1"
    S3_SCRATCH_PREFIX: str = "tmp"
    S3_SECRET_KEY: SecretStr = Field(default=...)
    S3_USE_SSL: bool = False
    SYNC_QUEUE_CONCURRENCY: int = Field(default=1, gt=0)
    SYNC_RUN_TIMEOUT_SECONDS: int = Field(default=3600, gt=0)
    SYNC_SCHEDULE: str = "0 2 * * *"
    SYNC_STEP_MAX_ATTEMPTS: int = Field(default=3, gt=0)
    PROXY_ADMIN_URL: str | None = None
    PROVISION_CRONJOB: str | None = None
    SWAGGER_SCHEMAS_CONFIGMAP: str | None = None
    PROVISION_TIMEOUT_SECONDS: int = Field(default=600, gt=0)

    @cached_property
    def duckdb(self) -> DuckDBWorker:
        """Read the `duckdb` entry of the sync plugin file once for this worker."""
        return read_duckdb_worker(self.PLUGINS_CONFIG_DIR)

    @cached_property
    def duckdb_backend(self) -> DuckDBBackend:
        """Read the `pg_data_proxy_duckdb` entry of the data-proxy plugin file once for this worker."""
        return read_duckdb_backend(self.PLUGINS_CONFIG_DIR)

    @cached_property
    def connections(self) -> dict[str, Connection]:
        """Return the named connections of the DuckDB backend entry."""
        return self.duckdb_backend.connections

    @cached_property
    def dump_queue_limiter(self) -> QueueRateLimit | None:
        """Return the dump queue rate limiter configuration, or None when disabled."""
        if self.DUMP_QUEUE_RATE_LIMIT <= 0:
            return None

        return {"limit": self.DUMP_QUEUE_RATE_LIMIT, "period": 60.0}

    def redis(self, db: int) -> Redis:
        """Return a Redis client for the write address, on the database that the caller picks."""
        address = urlsplit(self.REDIS_WRITE.get_secret_value())._replace(path=f"/{db}")

        return Redis.from_url(urlunsplit(address))


settings = Settings()
