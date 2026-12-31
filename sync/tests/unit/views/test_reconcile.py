from typing import Final
from unittest.mock import AsyncMock

import pytest

import sync.views.reconcile as views_module
from sync.models import (
    FullTable,
    ProjectConfig,
    SchemaConfig,
    SyncConfig,
)

CONFIGURED_VIEWS: Final = frozenset({("default__app", "people")})


class TestReconciliationChange:
    """The changed flag decides whether PostgREST must reload."""

    @pytest.mark.asyncio
    @pytest.mark.parametrize(
        ("views", "changed"),
        [
            pytest.param(CONFIGURED_VIEWS, False, id="unchanged"),
            pytest.param(
                frozenset[tuple[str, str]](),
                True,
                id="view-added",
            ),
            pytest.param(
                CONFIGURED_VIEWS | {("default__app", "old")},
                True,
                id="view-removed",
            ),
        ],
    )
    async def test_reports_whether_the_view_set_changed(
        self,
        monkeypatch: pytest.MonkeyPatch,
        views: frozenset[tuple[str, str]],
        changed: bool,
    ) -> None:
        """Compare the configured objects with the objects in the database."""
        monkeypatch.setattr(
            views_module,
            "published_tables",
            AsyncMock(return_value={key: None for key in views}),
        )
        context = views_module.ReconciliationContext(
            pg_conn=AsyncMock(),
            config=SyncConfig(
                projects={
                    "default": ProjectConfig(
                        schemas={
                            "app": SchemaConfig(
                                connection="test", tables=[FullTable(name="p.d.people")]
                            )
                        }
                    )
                }
            ),
            schema_names=["default__app"],
        )

        await context.detect()

        assert context.postgrest_reload_required is changed

    @pytest.mark.asyncio
    async def test_skips_unplanned_schemas(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Reconcile only schemas that have a sync plan."""
        reconcile = AsyncMock(return_value=False)
        monkeypatch.setattr(views_module, "reconcile_schema", reconcile)
        context = views_module.ReconciliationContext(
            pg_conn=AsyncMock(),
            config=SyncConfig(
                projects={
                    "default": ProjectConfig(
                        schemas={
                            "one": SchemaConfig(
                                connection="test", tables=[FullTable(name="p.d.one")]
                            ),
                            "two": SchemaConfig(
                                connection="test", tables=[FullTable(name="p.d.two")]
                            ),
                        }
                    )
                }
            ),
            schema_names=["default__one"],
        )

        await context.reconcile()

        assert [call.args[1] for call in reconcile.await_args_list] == ["default__one"]
        assert context.postgrest_reload_required is False

    @pytest.mark.asyncio
    async def test_marks_recreated_objects_as_a_schema_change(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Reload PostgREST after table functions and views are recreated."""
        monkeypatch.setattr(
            views_module, "reconcile_schema", AsyncMock(return_value=True)
        )
        context = views_module.ReconciliationContext(
            pg_conn=AsyncMock(),
            config=SyncConfig(
                projects={
                    "default": ProjectConfig(
                        schemas={
                            "app": SchemaConfig(
                                connection="test", tables=[FullTable(name="p.d.people")]
                            )
                        }
                    )
                }
            ),
            schema_names=["default__app"],
        )

        await context.reconcile()

        assert context.postgrest_reload_required is True
