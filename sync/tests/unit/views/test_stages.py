from unittest.mock import AsyncMock, MagicMock

import pytest
from pydantic import ValidationError

import sync.views.mappings as utils
from sync.models import (
    FullTable,
    PartitionedTable,
    ProjectConfig,
    SchemaConfig,
    SyncConfig,
)
from sync.views import stages
from tests.fixtures.types import NoFallbackSource, RecordedConnection
from tests.helpers.core import exactly


class TestCreateTableViews:
    """Table view creation edge cases."""

    @pytest.mark.asyncio
    async def test_rejects_tables_without_discovered_columns(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Reject a table when DuckDB returns no source columns."""
        monkeypatch.setattr(
            stages,
            "column_types_from_duckdb",
            AsyncMock(return_value=[]),
        )

        with pytest.raises(
            RuntimeError, match=exactly("DuckDB returned no columns for table .people")
        ):
            await stages.create_table_views(
                AsyncMock(),
                "default__app",
                FullTable(name="p.d.people"),
                [],
                None,
            )

    @pytest.mark.asyncio
    async def test_does_not_drop_protected_views(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Keep protected PostgreSQL views during reconciliation cleanup."""
        executor = AsyncMock()
        monkeypatch.setattr(stages, "Executor", executor)

        await stages.drop_removed_views(
            AsyncMock(), {("default__app", "access_policy")}
        )

        executor.assert_not_called()


class TestMissingPublication:
    async def test_publishes_missing_tables_even_without_a_source_update(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """A partial sync still creates a missing configured foreign table."""
        columns = AsyncMock(return_value=[("cpf", "BIGINT")])
        create = AsyncMock()
        monkeypatch.setattr(stages, "column_types_from_duckdb", columns)
        monkeypatch.setattr(stages, "create_table_views", create)
        config = SyncConfig(
            projects={
                "default": ProjectConfig(
                    schemas={
                        "app": SchemaConfig(
                            connection="test", tables=[FullTable(name="p.d.people")]
                        )
                    }
                )
            }
        )
        changed = await stages.reconcile_schema(
            AsyncMock(),
            "default__app",
            config,
            {},
            set(),
        )
        assert changed is True
        create.assert_awaited_once()


class TestSharedRpcPublication:
    async def test_does_not_render_schema_read_rpcs(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Shared RPCs come from migrations, never from a sync reconciliation."""
        executor = AsyncMock()
        factory = MagicMock()
        factory.__getitem__.return_value.return_value = executor
        monkeypatch.setattr(stages, "Executor", factory)
        config = SyncConfig(
            projects={
                "default": ProjectConfig(
                    schemas={"app": SchemaConfig(connection="test", tables=[])}
                )
            }
        )
        await stages.reconcile_schema(AsyncMock(), "default__app", config, {}, None)
        executor.execute.assert_not_called()


class TestColumnTypesFromDuckdb:
    """The description of a source comes back as the name and the type of each column."""

    @pytest.fixture
    def source(self, monkeypatch: pytest.MonkeyPatch) -> None:
        """Replace the registry with a source that needs no extension."""

        def configure(*_: object) -> NoFallbackSource:
            return NoFallbackSource()

        monkeypatch.setattr(utils.sources, "configure", configure)

    @pytest.mark.usefixtures("source")
    async def test_keeps_the_name_and_the_type_of_each_row_of_a_describe(self) -> None:
        """DuckDB describes a column with six fields, and the function reads the first two."""
        connection = RecordedConnection(
            rows=[
                ("id", "BIGINT", "YES", None, None, None),
                ("name", "VARCHAR", "YES", None, None, None),
            ]
        )

        columns = await utils.column_types_from_duckdb(
            connection,  # type: ignore[arg-type]
            FullTable(name="p.d.people"),
        )

        assert columns == [("id", "BIGINT"), ("name", "VARCHAR")]

    @pytest.mark.usefixtures("source")
    async def test_refuses_a_describe_with_fewer_fields(self) -> None:
        """A row of two fields is not what DuckDB describes, so the run stops with the field count."""
        connection = RecordedConnection(rows=[("id", "BIGINT")])

        with pytest.raises(ValidationError, match="missing"):
            await utils.column_types_from_duckdb(
                connection,  # type: ignore[arg-type]
                FullTable(name="p.d.people"),
            )


class TestTableMetadata:
    @pytest.mark.asyncio
    async def test_drops_the_row_of_meta_with_the_view(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Delete the facts of a table with its view, so no generic function reads a table that is gone."""
        connection = AsyncMock()
        await stages.drop_view_objects(connection, "default__app", "people")
        connection.execute.assert_awaited_once_with(
            "SELECT data_proxy.unpublish(%s, %s)", params=("default__app", "people")
        )

    @pytest.mark.asyncio
    async def test_publishes_metadata_with_the_table(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Publish metadata and the foreign table through one SQL call."""
        executor = AsyncMock()
        monkeypatch.setattr(stages, "Executor", MagicMock(return_value=executor))
        await stages.create_table_views(
            AsyncMock(),
            "default__app",
            FullTable(name="p.d.people"),
            [("qty", "BIGINT")],
            "sub",
        )
        assert [call.args[0] for call in executor.execute.await_args_list] == [
            "postgres/publish"
        ]
        mapping: dict[str, str] = executor.execute.await_args.kwargs["params"]
        definition = mapping["definition"]
        assert '"source": "p.d.people"' in definition
        assert '"claim": "app.claim_sub"' in definition

    def test_puts_the_row_of_meta_in_the_serving_signature(self) -> None:
        """Change the signature when a column or a rule changes, so the next reconcile writes the row again."""
        table = FullTable(name="p.d.people", resolved_connection="test")

        before = utils.serving_definition_signature(
            "default__app", table, [("qty", "BIGINT")], "sub"
        )
        after = utils.serving_definition_signature(
            "default__app", table, [("qty", "DOUBLE")], "sub"
        )

        assert before != after


class TestViewDefinition:
    def test_desires_one_view_per_table(self) -> None:
        """Serve every configured table through one foreign table."""
        config = SyncConfig(
            projects={
                "default": ProjectConfig(
                    schemas={
                        "app": SchemaConfig(
                            connection="test",
                            tables=[
                                PartitionedTable(name="p.d.people"),
                                FullTable(name="p.d.private"),
                            ],
                        )
                    }
                )
            }
        )

        assert stages.desired_views(config) == {
            ("default__app", "people"),
            ("default__app", "private"),
        }

    def test_keeps_the_same_signature_for_equal_serving_definitions(self) -> None:
        """Do not recreate a view when generated serving SQL is unchanged."""
        table = FullTable(name="p.d.people", resolved_connection="test")

        first = utils.serving_definition_signature(
            "default__app", table, [("id", "BIGINT")], "sub"
        )
        second = utils.serving_definition_signature(
            "default__app", table, [("id", "BIGINT")], "sub"
        )

        assert first == second


async def test_retains_failed_publication_while_reconciling_its_neighbor(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    columns = AsyncMock(return_value=[("id", "VARCHAR")])
    create = AsyncMock()
    monkeypatch.setattr(stages, "column_types_from_duckdb", columns)
    monkeypatch.setattr(stages, "create_table_views", create)
    config = SyncConfig(
        projects={
            "default": ProjectConfig(
                schemas={
                    "app": SchemaConfig(
                        connection="test",
                        tables=[
                            FullTable(name="p.d.missing"),
                            FullTable(name="p.d.healthy"),
                        ],
                    )
                }
            )
        }
    )

    changed = await stages.reconcile_schema(
        AsyncMock(),
        "default__app",
        config,
        {("default__app", "missing"): "previous"},
        None,
        {"p.d.missing"},
    )

    assert changed is True
    columns.assert_awaited_once()
    assert columns.await_args is not None
    assert columns.await_args.args[1].name == "p.d.healthy"
    create.assert_awaited_once()
