import asyncio
from contextlib import closing
from pathlib import Path

import duckdb
import pytest

from sync.duckdb import DuckDB, limits_sql, spill_directory
from sync.settings import settings


def test_every_connection_spills_to_a_folder_of_its_own() -> None:
    """Connections that share a spill folder overwrite the files of each other, and DuckDB crashes with a segmentation fault."""
    folders = {spill_directory() for _ in range(50)}

    assert len(folders) == 50
    assert all(
        folder.parent == Path(settings.DUCKDB_TEMP_DIRECTORY) for folder in folders
    )


def test_limits_set_the_memory_the_threads_and_the_spill_folder_of_the_settings(
    tmp_path: Path,
) -> None:
    """A connection takes 80% of the memory by default, so the tasks of one pod together fill the pod."""
    reference = duckdb.connect(":memory:")
    reference.execute(f"SET memory_limit = '{settings.DUCKDB_MEMORY_LIMIT}'")
    expected_memory = reference.execute("SELECT current_setting('memory_limit')")
    memory = expected_memory.fetchone()
    reference.close()
    spill = tmp_path / "spill"

    connection = duckdb.connect(":memory:")
    connection.execute(limits_sql(spill))
    rows = connection.execute(
        """
        SELECT
            current_setting('memory_limit'),
            current_setting('threads'),
            current_setting('temp_directory')
        """
    ).fetchall()
    connection.close()

    assert rows == [
        (
            memory[0] if memory is not None and len(memory) > 0 else None,
            settings.DUCKDB_THREADS,
            str(spill),
        )
    ]


def test_limits_preserve_native_async_io_and_memory_budgeted_read_ahead(
    tmp_path: Path,
) -> None:
    query = (
        "SELECT current_setting('async_threads'), current_setting('read_ahead_depth')"
    )
    with closing(duckdb.connect()) as connection:
        expected = connection.execute(query).fetchall()

        connection.execute(limits_sql(tmp_path / "spill"))

        assert connection.execute(query).fetchall() == expected


async def test_atomic_commits_on_success() -> None:
    with closing(duckdb.connect(":memory:")) as connection:
        connection.execute("CREATE TABLE items (id INTEGER)")
        database = DuckDB(connection=connection)
        async with database.atomic():
            await database.execute("INSERT INTO items VALUES (1)")
        assert await database.query("SELECT id FROM items") == [(1,)]


@pytest.mark.parametrize(
    "failure",
    [
        pytest.param(RuntimeError("boom"), id="error"),
        pytest.param(asyncio.CancelledError(), id="cancellation"),
    ],
)
async def test_atomic_rolls_back_and_propagates_failure(failure: BaseException) -> None:
    with closing(duckdb.connect(":memory:")) as connection:
        connection.execute("CREATE TABLE items (id INTEGER)")
        database = DuckDB(connection=connection)
        with pytest.raises(type(failure)) as caught:
            async with database.atomic():
                await database.execute("INSERT INTO items VALUES (1)")
                raise failure
        assert caught.value is failure
        assert await database.query("SELECT id FROM items") == []
