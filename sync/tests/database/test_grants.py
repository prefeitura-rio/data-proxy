import pytest

from tests.fixtures.types import Postgres
from tests.helpers.core import scalar
from tests.helpers.rbac import relations_with

CONSOLE_WRITES = {"projects", "schemas", "tables"}


@pytest.mark.postgres
class TestGrantsOfTheMigrations:
    """The grants of the migrations give each request role its rights, and no more."""

    async def test_the_role_of_the_tokens_reads_the_console_and_writes_only_its_configuration(
        self, rbac: Postgres, dbos_schema: str
    ) -> None:
        """Every token has this role, so it reads the console and changes the configuration tables, and no other table."""
        cursor = await rbac.connection.execute(
            b"""
            SELECT count(*) FROM pg_class AS c
            INNER JOIN pg_namespace AS n ON c.relnamespace = n.oid
            WHERE n.nspname IN ('console', 'config') AND c.relkind IN ('r', 'p', 'v')
                AND c.relname <> 'rls'
                AND NOT has_table_privilege('dp_api', c.oid, 'SELECT')
            """
        )
        assert await cursor.fetchone() == (0,)
        assert (
            await scalar(
                rbac, "SELECT has_schema_privilege('dp_api', 'console', 'USAGE')"
            )
            is True
        )
        assert (
            await scalar(
                rbac, "SELECT has_schema_privilege('dp_api', 'config', 'USAGE')"
            )
            is True
        )
        assert (
            await scalar(
                rbac, "SELECT has_table_privilege('dp_api', 'config.rls', 'SELECT')"
            )
            is False
        )
        assert await relations_with(rbac, "INSERT", any_column=True) == CONSOLE_WRITES
        assert await relations_with(rbac, "DELETE", any_column=False) == CONSOLE_WRITES
        assert await relations_with(
            rbac, "UPDATE", any_column=True
        ) == CONSOLE_WRITES - {"projects"}

    async def test_the_role_of_the_tokens_runs_the_function_that_filters_the_workflows(
        self, rbac: Postgres
    ) -> None:
        """The console views call syncs.sees with the rights of the caller."""
        assert (
            await scalar(
                rbac,
                "SELECT has_function_privilege('dp_api', 'syncs.sees(text, text)', 'EXECUTE')",
            )
            is True
        )

    async def test_the_old_pre_request_name_wraps_the_new_one(
        self, rbac: Postgres
    ) -> None:
        """A running PostgREST keeps its old setting for one release, so the old name still runs for the request roles."""
        for role in ("anon", "dp_api"):
            assert (
                await scalar(
                    rbac,
                    "SELECT has_function_privilege(%s, 'data_proxy.pre_request()', 'EXECUTE')",
                    role,
                )
                is True
            )
        assert (
            await scalar(
                rbac,
                "SELECT prosrc FROM pg_proc WHERE oid = 'data_proxy.pre_request()'::regprocedure",
            )
            == " SELECT postgrest.pre_request() "
        )

    @pytest.mark.parametrize("role", ["anon", "dp_api"])
    async def test_every_request_role_runs_the_pre_request_function(
        self, rbac: Postgres, role: str
    ) -> None:
        """PostgREST calls the function before each request, also one that has no token."""
        assert (
            await scalar(
                rbac,
                "SELECT has_function_privilege(%s, 'postgrest.pre_request()', 'EXECUTE')",
                role,
            )
            is True
        )

    @pytest.mark.parametrize(
        "function",
        [
            "postgrest.reload()",
            "data_proxy.reload_postgrest()",
            "data_proxy.wait_for_standbys(interval)",
        ],
    )
    async def test_the_reload_functions_of_both_schemas_are_closed(
        self, rbac: Postgres, function: str
    ) -> None:
        """Only the jobs and the sync reload PostgREST, so the public role and the request roles can't."""
        for role in ("anon", "dp_api", "public"):
            assert (
                await scalar(
                    rbac,
                    "SELECT has_function_privilege(%s, %s, 'EXECUTE')",
                    role,
                    function,
                )
                is False
            )

    @pytest.mark.parametrize("schema", ["config", "console", "syncs", "api"])
    async def test_a_table_and_a_function_of_a_later_migration_reach_the_role_of_the_tokens(
        self, rbac: Postgres, schema: str
    ) -> None:
        """A migration that adds an object to a served schema needs no grant of its own, because of the default privileges."""
        await rbac.connection.execute(
            f"CREATE TABLE {schema}.later (id integer); "
            f"CREATE FUNCTION {schema}.later_fn() RETURNS integer LANGUAGE sql AS 'SELECT 1'".encode()
        )

        assert (
            await scalar(
                rbac,
                "SELECT has_table_privilege('dp_api', %s, 'SELECT')",
                f"{schema}.later",
            )
            is True
        )
        assert (
            await scalar(
                rbac,
                "SELECT EXISTS (SELECT FROM pg_proc p, aclexplode(p.proacl) a "
                "WHERE p.oid = %s::regprocedure AND a.grantee = 'dp_api'::regrole)",
                f"{schema}.later_fn()",
            )
            is True
        )


pytestmark = pytest.mark.postgres
