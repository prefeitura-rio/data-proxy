from asyncio import to_thread
from collections.abc import AsyncGenerator, AsyncIterator, Callable
from contextlib import asynccontextmanager
from functools import partial
from os import environ
from unittest.mock import AsyncMock
from urllib.parse import urlsplit
from uuid import uuid4

import psycopg
import pytest
from google.api_core.client_options import ClientOptions
from google.api_core.retry import Retry
from google.auth.credentials import AnonymousCredentials
from google.cloud.bigquery import Client, DatasetReference
from minio import Minio
from psycopg.sql import SQL, Identifier
from pydantic import SecretStr

from sync import identities
from sync.settings import settings
from sync.sources.bigquery import clients as bigquery_clients
from sync.sources.bigquery.clients import BigQuery
from tests.constants import (
    FILES,
    POSTGRES_URL,
    S3_ACCESS_KEY,
    S3_ENDPOINT,
    S3_SECRET_KEY,
)
from tests.fixtures.types import Storage
from tests.helpers.core import one_worker_at_a_time


@pytest.fixture
async def dbos_conn(
    monkeypatch: pytest.MonkeyPatch, dbos_database: str
) -> AsyncIterator[psycopg.AsyncConnection]:
    """Provide an async connection to the DBOS system database with the data_proxy schema initialized."""
    url = f"{POSTGRES_URL}/{dbos_database}"
    monkeypatch.setattr(settings, "DBOS_SYSTEM_DATABASE_URL", SecretStr(url))
    async with await psycopg.AsyncConnection.connect(url, autocommit=True) as conn:
        await conn.execute(
            SQL("TRUNCATE {}.state, syncs.error_log").format(
                Identifier("data_proxy"),
            )
        )
        yield conn


@pytest.fixture
async def bigquery(monkeypatch: pytest.MonkeyPatch) -> AsyncIterator[BigQuery]:
    endpoint = environ["BIGQUERY_EMULATOR_HOST"]
    address = urlsplit(endpoint)
    if address.scheme != "https" or address.hostname not in {"localhost", "127.0.0.1"}:
        raise ValueError("BigQuery tests require the local TLS emulator")

    def emulator_constructor[**P](
        initialize: Callable[P, None],
    ) -> Callable[P, None]:
        def construct(*args: P.args, **kwargs: P.kwargs) -> None:
            kwargs["credentials"] = AnonymousCredentials()
            kwargs["client_options"] = ClientOptions(api_endpoint=endpoint)
            initialize(*args, **kwargs)

        return construct

    monkeypatch.setattr(
        bigquery_clients.Client, "__init__", emulator_constructor(Client.__init__)
    )
    connection = await BigQuery.create("test")
    client = connection.client
    monkeypatch.setattr(
        client,
        "query",
        partial(client.query, retry=Retry(timeout=5), job_retry=None, timeout=5),
    )
    try:
        yield connection
    finally:
        await connection.close()


@pytest.fixture
async def bigquery_dataset(bigquery: BigQuery) -> AsyncIterator[DatasetReference]:
    dataset = DatasetReference("test", f"case_{uuid4().hex}")
    await to_thread(bigquery.client.create_dataset, dataset)
    try:
        yield dataset
    finally:
        await to_thread(
            bigquery.client.delete_dataset,
            dataset,
            delete_contents=True,
            not_found_ok=True,
        )


@pytest.fixture(scope="session")
def storage(tmp_path_factory: pytest.TempPathFactory) -> Storage:
    """Provide the object storage populated with the Parquet test fixtures."""
    host, _, port = S3_ENDPOINT.partition(":")
    client = Minio(
        S3_ENDPOINT,
        access_key=S3_ACCESS_KEY,
        secret_key=S3_SECRET_KEY,
        secure=False,
    )
    with one_worker_at_a_time(tmp_path_factory):
        if not client.bucket_exists("test-bucket"):
            client.make_bucket("test-bucket")
    for fixture in FILES.glob("*.parquet"):
        client.fput_object("test-bucket", f"app/people/{fixture.name}", str(fixture))
        if fixture.name == "people_partition_10.parquet":
            client.fput_object("test-bucket", "app/people/data.parquet", str(fixture))
    return Storage(host, int(port), client)


@pytest.fixture
def identity_removal(monkeypatch: pytest.MonkeyPatch) -> AsyncMock:
    """Stand in for the object store with three stale identities, and return the delete call."""

    @asynccontextmanager
    async def client(*_: object) -> AsyncGenerator[None]:
        yield

    remove = AsyncMock()
    monkeypatch.setattr(identities, "create_iam_client", client)
    monkeypatch.setattr(
        identities,
        "list_users",
        AsyncMock(return_value=["sig_a", "sig_b", "sig_c"]),
    )
    monkeypatch.setattr(identities, "remove_user", remove)

    return remove
