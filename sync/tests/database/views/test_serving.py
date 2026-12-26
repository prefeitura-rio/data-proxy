import json

import psycopg
import pytest
from psycopg.sql import SQL

from sync.ducklake import data_path
from sync.templates import render_template
from tests.constants import S3_SECRET_INPUTS, TEST_SQL_DIR
from tests.fixtures.types import Postgres
from tests.helpers.access import act_as_token
from tests.helpers.core import (
    fetch_all,
    response_headers,
    scalar,
    set_request_headers,
    set_setting,
)

CHECK_VIEWS = """
SELECT count(*) FROM duckdb.query(
    'SELECT 1 FROM duckdb_views() WHERE view_name = ''dl_snapshot_check'''
)
"""


class TestServingFunctions:
    """The functions that read the DuckLake catalog for the requests."""

    async def test_reader_links_httpfs_statically(self, postgres: Postgres) -> None:
        """The prebuilt reader needs no external httpfs binary on first use."""
        cursor = await postgres.connection.execute(
            "SELECT r['install_mode']::text "
            "FROM duckdb.query('SELECT install_mode FROM duckdb_extensions() "
            "WHERE extension_name = ''httpfs''') r"
        )
        assert await cursor.fetchall() == [("STATICALLY_LINKED",)]

    async def test_fresh_reader_opens_current_rows(
        self, ducklake_view: Postgres
    ) -> None:
        """A fresh backend serves current rows without automatic extension loading."""
        async with await psycopg.AsyncConnection.connect(
            ducklake_view.dsn, autocommit=True
        ) as connection:
            await connection.execute("SET duckdb.autoload_known_extensions = off")
            await connection.execute("SET duckdb.autoinstall_known_extensions = off")
            await connection.execute(
                render_template(
                    "postgres/create_s3_secret", S3_SECRET_INPUTS, root=TEST_SQL_DIR
                ).encode()
            )
            cold = Postgres(connection, ducklake_view.dsn, ducklake_view.namespace)
            await act_as_token(cold, "dp_api", "*", project="default")

            count = await scalar(
                cold,
                SQL("SELECT count(*) FROM {}.people")
                .format(ducklake_view.namespace.identifier)
                .as_string(None),
            )
            assert count == 20

    @pytest.mark.parametrize("role", ["dp_api", "dp_admin"])
    async def test_data_does_not_cross_the_token_project(
        self, ducklake_view: Postgres, role: str
    ) -> None:
        await act_as_token(ducklake_view, role, "*", project="default")
        query = f'SELECT count(*) FROM "{ducklake_view.namespace.schema}".people'
        assert await scalar(ducklake_view, query) == 20
        await act_as_token(ducklake_view, role, "*", project="other")
        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            await scalar(ducklake_view, query)

    async def test_operator_reaches_data_without_bypassing_subject_grants(
        self, ducklake_view: Postgres
    ) -> None:
        """Without a wildcard schema claim, operator reach still requires subject grants."""
        await act_as_token(ducklake_view, "dp_platform", "", project="*")
        query = f'SELECT count(*) FROM "{ducklake_view.namespace.schema}".people'
        assert await scalar(ducklake_view, query) == 20
        await set_setting(ducklake_view, "app.claim_sub", "operator_without_grants")
        assert await scalar(ducklake_view, query) == 0

    async def test_snapshot_does_not_cross_the_token_project(
        self, ducklake_view: Postgres
    ) -> None:
        """Snapshot metadata remains project-scoped even through direct PostgREST schema selection."""
        await act_as_token(ducklake_view, "dp_admin", "*", project="other")
        await set_request_headers(
            ducklake_view, {"x-data-proxy-schema": ducklake_view.namespace.schema}
        )
        with pytest.raises(psycopg.Error) as error:
            await scalar(ducklake_view, "SELECT api.current_snapshot()")
        assert error.value.sqlstate == "PT403"

    async def test_foreign_table_reads_current_rows(
        self, ducklake_view: Postgres
    ) -> None:
        """Read current rows without response metadata."""

        count = await scalar(
            ducklake_view,
            f'SELECT count(*) FROM "{ducklake_view.namespace.schema}".people',
        )

        assert count == 20
        assert await response_headers(ducklake_view) == {}

    async def test_request_headers_cannot_override_the_scan(
        self, ducklake_view: Postgres
    ) -> None:
        """Client headers cannot change SQL row counts or replace requested columns."""
        schema = ducklake_view.namespace.schema
        await set_request_headers(
            ducklake_view,
            {"x-ducklake-filter": json.dumps({"columns": ["cpf"], "limit": 3})},
        )
        assert (
            await scalar(ducklake_view, f'SELECT count(*) FROM "{schema}".people') == 20
        )
        cursor = await ducklake_view.connection.execute(
            f'SELECT cpf, name FROM "{schema}".people ORDER BY cpf LIMIT 3'.encode()
        )
        rows = await cursor.fetchall()
        assert len(rows) == 3
        assert all(name is not None for _, name in rows)

    async def test_foreign_table_orders_before_the_local_limit(
        self, ducklake_view: Postgres
    ) -> None:
        """SQL ordering and LIMIT retain the greatest rows."""
        schema = ducklake_view.namespace.schema
        cursor = await ducklake_view.connection.execute(
            f'SELECT cpf FROM "{schema}".people ORDER BY cpf DESC LIMIT 2'.encode()
        )
        assert await cursor.fetchall() == [(29,), (28,)]

    async def test_foreign_table_filters_before_the_local_limit(
        self, ducklake_view: Postgres
    ) -> None:
        """SQL predicates select rows before the local LIMIT."""
        schema = ducklake_view.namespace.schema
        cursor = await ducklake_view.connection.execute(
            f'SELECT cpf FROM "{schema}".people WHERE cpf >= 25 ORDER BY cpf LIMIT 3'.encode()
        )
        assert await cursor.fetchall() == [(25,), (26,), (27,)]

    async def test_foreign_table_creates_no_duckdb_view(
        self, ducklake_view: Postgres
    ) -> None:
        """A table read never creates a view for another request to reuse."""

        await scalar(
            ducklake_view,
            f'SELECT count(*) FROM "{ducklake_view.namespace.schema}".people',
        )

        views = await scalar(ducklake_view, CHECK_VIEWS)

        assert views == 0

    @pytest.mark.parametrize(
        ("start", "end", "expected"),
        [
            pytest.param(2, None, [(2, "insert", 10)], id="since-snapshot-to-latest"),
            pytest.param(
                1, 2, [(1, "insert", 10), (2, "insert", 10)], id="snapshot-range"
            ),
        ],
    )
    async def test_change_feed_returns_the_changed_rows(
        self,
        ducklake_view: Postgres,
        start: int,
        end: int | None,
        expected: list[tuple[int, str, int]],
    ) -> None:
        """Returns the changed rows, to a token whose role holds read_ducklake."""
        await act_as_token(ducklake_view, "dp_admin", ducklake_view.namespace.schema)
        await set_request_headers(
            ducklake_view, {"x-data-proxy-schema": ducklake_view.namespace.schema}
        )
        rows = await fetch_all(
            ducklake_view,
            "postgres/select_changes",
            mapping={"schema": ducklake_view.namespace.identifier},
            params={"start_snapshot": start, "end_snapshot": end},
        )

        assert rows == expected

    async def test_change_feed_returns_no_row_for_a_table_without_row_rules(
        self, ducklake_view: Postgres
    ) -> None:
        """A token that lists the schema, with no wildcard and no grant (*, *), reads no change."""
        await set_setting(ducklake_view, "app.claim_sub", "nobody")
        await ducklake_view.connection.execute(
            "DELETE FROM access.policies WHERE subject = %s", ("nobody",)
        )
        await act_as_token(ducklake_view, "dp_admin", ducklake_view.namespace.schema)

        await set_request_headers(
            ducklake_view, {"x-data-proxy-schema": ducklake_view.namespace.schema}
        )
        rows = await fetch_all(
            ducklake_view,
            "postgres/select_changes",
            mapping={"schema": ducklake_view.namespace.identifier},
            params={"start_snapshot": 1, "end_snapshot": 2},
        )

        assert rows == []

    async def test_change_feed_refuses_a_role_without_read_ducklake(
        self, ducklake_view: Postgres
    ) -> None:
        """The api role reads data but not the change feed of the catalog."""
        await act_as_token(ducklake_view, "dp_api", ducklake_view.namespace.schema)

        await set_request_headers(
            ducklake_view, {"x-data-proxy-schema": ducklake_view.namespace.schema}
        )
        with pytest.raises(psycopg.Error) as error:
            await fetch_all(
                ducklake_view,
                "postgres/select_changes",
                mapping={"schema": ducklake_view.namespace.identifier},
                params={"start_snapshot": 1, "end_snapshot": 2},
            )

        assert error.value.sqlstate == "42501"

    async def test_table_files_function_lists_the_data_files_of_a_table(
        self, ducklake_view: Postgres
    ) -> None:
        """Each file has a path in the data location of the schema, and a size."""
        schema = ducklake_view.namespace.schema

        await act_as_token(ducklake_view, "dp_admin", schema)
        files = await (
            await ducklake_view.connection.execute(
                "SELECT * FROM api.files(%s,%s)", (schema, "people")
            )
        ).fetchall()

        assert len(files) > 0
        assert all(
            str(path).endswith(".parquet")
            and str(path).startswith(data_path(schema) + "/")
            for path, _, _ in files
        )
        assert all(isinstance(size, int) and size > 0 for _, size, _ in files)

    async def test_file_listing_refuses_an_unknown_table(
        self, ducklake_view: Postgres
    ) -> None:
        await act_as_token(ducklake_view, "dp_admin", ducklake_view.namespace.schema)
        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            await ducklake_view.connection.execute(
                "SELECT * FROM api.files(%s,%s)",
                (ducklake_view.namespace.schema, "nothing"),
            )

    async def test_current_snapshot_function_snapshot_function_returns_the_latest_snapshot(
        self, ducklake_view: Postgres
    ) -> None:
        """Snapshot function returns the latest snapshot."""
        schema = ducklake_view.namespace.schema

        await set_request_headers(ducklake_view, {"x-data-proxy-schema": schema})
        assert await scalar(ducklake_view, "SELECT api.current_snapshot()") == 2

    async def test_serving_function_gives_the_backend_a_small_allocator_footprint(
        self, ducklake_view: Postgres
    ) -> None:
        """A backend that serves for an hour returns its freed memory, so a heavy answer does not stay in its heap."""
        schema = ducklake_view.namespace.schema

        await set_request_headers(ducklake_view, {"x-data-proxy-schema": schema})
        await scalar(ducklake_view, "SELECT api.current_snapshot()")

        cursor = await ducklake_view.connection.execute(
            b"""
            SELECT r['name']::text, r['value']::text
            FROM duckdb.query(
                'SELECT name, value FROM duckdb_settings() WHERE name IN (''allocator_background_threads'', ''allocator_flush_threshold'') ORDER BY 1'
            ) r
            """
        )
        assert await cursor.fetchall() == [
            ("allocator_background_threads", "true"),
            ("allocator_flush_threshold", "16MiB"),
        ]
