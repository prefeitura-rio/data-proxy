import asyncio
from unittest.mock import AsyncMock, Mock

import pytest
from minio import Minio
from psycopg import AsyncConnection
from psycopg.sql import Composable

from sync.postgres import Postgres
from sync.settings import settings
from tests.fixtures import db
from tests.fixtures.types import Storage
from tests.helpers.core import exactly
from tests.helpers.dbos import workflow_body


class TestAtomic:
    @pytest.mark.asyncio
    async def test_commits_after_success(self) -> None:
        """Commit the connection after a successful block."""
        connection = AsyncMock(spec=AsyncConnection)

        async with Postgres(connection=connection).atomic():
            pass

        connection.commit.assert_awaited_once()
        connection.rollback.assert_not_awaited()

    @pytest.mark.asyncio
    async def test_rolls_back_and_reraises_failure(self) -> None:
        """Roll back and re-raise an exception from the block."""
        connection = AsyncMock(spec=AsyncConnection)

        with pytest.raises(RuntimeError, match=exactly("failed")):
            async with Postgres(connection=connection).atomic():
                raise RuntimeError("failed")

        connection.rollback.assert_awaited_once()
        connection.commit.assert_not_awaited()

    @pytest.mark.asyncio
    async def test_rolls_back_a_cancellation_too(self) -> None:
        """A cancelled task is not an Exception, and it must not leave the transaction open."""
        connection = AsyncMock(spec=AsyncConnection)

        with pytest.raises(asyncio.CancelledError):
            async with Postgres(connection=connection).atomic():
                raise asyncio.CancelledError

        connection.rollback.assert_awaited_once()
        connection.commit.assert_not_awaited()


@pytest.fixture
def fixture_resources(
    monkeypatch: pytest.MonkeyPatch,
) -> tuple[Storage, list[AsyncMock], list[str]]:
    """Record owned resources without accessing PostgreSQL or object storage."""
    connections: list[AsyncMock] = []
    statements: list[str] = []

    async def connect(*args: object, **kwargs: object) -> AsyncMock:
        connection = AsyncMock(spec=AsyncConnection)
        connection.__aenter__.return_value = connection

        async def close(*args: object) -> None:
            await connection.close()

        async def execute(query: object, *args: object) -> None:
            text = query.as_string() if isinstance(query, Composable) else str(query)
            statements.append(text)

        connection.__aexit__.side_effect = close
        connection.execute.side_effect = execute
        connections.append(connection)
        return connection

    monkeypatch.setattr(db.psycopg.AsyncConnection, "connect", connect)
    monkeypatch.setattr(
        settings, "DBOS_SYSTEM_DATABASE_URL", settings.DBOS_SYSTEM_DATABASE_URL
    )
    return Storage("unused", 0, Mock(spec=Minio)), connections, statements


@pytest.mark.parametrize(
    "failure",
    [None, RuntimeError("body failed"), asyncio.CancelledError()],
    ids=["normal", "error", "cancelled"],
)
async def test_postgres_fixture_restores_state_and_closes_resources(
    fixture_resources: tuple[Storage, list[AsyncMock], list[str]],
    failure: BaseException | None,
) -> None:
    storage, connections, statements = fixture_resources
    original = settings.DBOS_SYSTEM_DATABASE_URL
    fixture = workflow_body(db.postgres)(storage, "fixture_lifecycle")
    await anext(fixture)
    if failure is None:
        await fixture.aclose()
    else:
        with pytest.raises(type(failure)) as caught:
            await fixture.athrow(failure)
        assert caught.value is failure
    assert settings.DBOS_SYSTEM_DATABASE_URL == original
    assert any(statement.startswith("DROP SCHEMA") for statement in statements)
    for connection in connections:
        connection.close.assert_awaited_once()


async def test_postgres_fixture_cleans_schema_when_upload_fails(
    fixture_resources: tuple[Storage, list[AsyncMock], list[str]],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    storage, connections, statements = fixture_resources
    monkeypatch.setattr(
        storage.client, "fput_object", Mock(side_effect=RuntimeError("upload failed"))
    )
    fixture = workflow_body(db.postgres)(storage, "fixture_lifecycle")
    with pytest.raises(RuntimeError, match="upload failed"):
        await anext(fixture)
    assert any(statement.startswith("DROP SCHEMA") for statement in statements)
    for connection in connections:
        connection.close.assert_awaited_once()


async def test_postgres_fixture_closes_connection_when_initialization_fails(
    fixture_resources: tuple[Storage, list[AsyncMock], list[str]],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    storage, connections, statements = fixture_resources
    monkeypatch.setattr(
        db, "render_template", Mock(side_effect=RuntimeError("initialization failed"))
    )
    fixture = workflow_body(db.postgres)(storage, "fixture_lifecycle")
    with pytest.raises(RuntimeError, match="initialization failed"):
        await anext(fixture)
    assert any(statement.startswith("DROP SCHEMA") for statement in statements)
    for connection in connections:
        connection.close.assert_awaited_once()
