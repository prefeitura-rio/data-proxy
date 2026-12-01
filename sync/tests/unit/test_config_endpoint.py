import json

import pytest
from psycopg.types.json import Jsonb

from tests.fixtures.console import add_schema, as_token, refusal, seed
from tests.fixtures.types import Postgres
from tests.helpers.console import Document, hr_schema
from tests.helpers.core import scalar


@pytest.mark.postgres
class TestConfigEndpoint:
    """One RPC serves scoped exports, restricted proxy settings and transactional imports."""

    async def test_full_export_includes_empty_projects(
        self, console_api: Postgres
    ) -> None:
        """The default document keeps projects even when they have no schemas."""
        await console_api.connection.execute(
            "INSERT INTO config.projects (name) VALUES ('empty')"
        )
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        document = await scalar(console_api, "SELECT config.config()")
        assert document == {
            "projects": {"default": {"schemas": {}}, "empty": {"schemas": {}}}
        }

    async def test_full_export_and_filters_keep_the_token_scope(
        self, console_api: Postgres
    ) -> None:
        """A query narrows the visible schemas and never widens the token claim."""
        await seed(console_api)
        await as_token(console_api, "dp_console", ["default__hr"], database_role=True)
        document = await scalar(
            console_api,
            "SELECT config.config(query => %s)",
            json.dumps({"project": "default", "schema": "hr"}),
        )
        assert document == {"projects": {"default": {"schemas": {"hr": hr_schema()}}}}
        assert await scalar(
            console_api,
            "SELECT config.config(query => %s)",
            json.dumps({"schema": "sales"}),
        ) == {"projects": {}}

    async def test_anonymous_requests_need_the_explicit_proxy_view(
        self, console_api: Postgres
    ) -> None:
        """Anonymous access returns no source settings, rules or full export."""
        await add_schema(console_api, "default__sales", claim="cpf")
        await console_api.connection.execute("SET LOCAL ROLE anon")
        assert await refusal(console_api, "SELECT config.config()") == "42501"
        assert (
            await refusal(
                console_api,
                "SELECT config.config(query => %s)",
                Jsonb({"view": "full"}),
            )
            == "42501"
        )
        document = await scalar(
            console_api,
            "SELECT config.config(query => %s)",
            json.dumps({"view": "proxy"}),
        )
        assert isinstance(document, dict)
        assert set(document) <= {"schemas", "revision", "scopes"}
        assert document["schemas"] == {"default__sales": {"tables": []}}

    @pytest.mark.parametrize(
        "query",
        [
            None,
            [],
            {"view": "other"},
            {"view": 1},
            {"project": []},
            {"schema": None},
            {"sql": "SELECT 1"},
            {"view": "proxy", "schema": "hr"},
        ],
    )
    async def test_invalid_queries_fail(
        self, console_api: Postgres, query: object
    ) -> None:
        """Malformed and unknown filters cannot silently alter the selected projection."""
        assert (
            await refusal(
                console_api, "SELECT config.config(query => %s)", Jsonb(query)
            )
            == "22023"
        )

    async def test_import_and_export_round_trip(self, console_api: Postgres) -> None:
        """An empty project survives a JSON import and export."""
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        document: Document = {"projects": {"empty": {"schemas": {}}}}
        await console_api.connection.execute(
            "SELECT config.config(document => %s)", (Jsonb(document),)
        )
        result = await scalar(console_api, "SELECT config.config()")
        assert result == {
            "projects": {"default": {"schemas": {}}, "empty": {"schemas": {}}}
        }

    async def test_import_refuses_queries_and_proxy_metadata(
        self, console_api: Postgres
    ) -> None:
        """Only configuration enters the import path, never client-provided cache metadata."""
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        assert (
            await refusal(
                console_api,
                "SELECT config.config(document => %s, query => %s)",
                Jsonb({"projects": {}}),
                json.dumps({"view": "proxy"}),
            )
            == "42883"
        )
        assert (
            await refusal(
                console_api,
                "SELECT config.config(document => %s)",
                Jsonb({"revision": 99, "schemas": {}}),
            )
            == "22023"
        )

    async def test_old_rpc_names_do_not_exist(self, console_api: Postgres) -> None:
        """Only the consolidated RPC remains in the served schema."""
        for signature in [
            "config.sync_config()",
            "config.export_config()",
            "config.import_config(jsonb)",
        ]:
            assert (
                await scalar(console_api, "SELECT to_regprocedure(%s)", signature)
                is None
            )
