import pytest

from tests.fixtures.types import Postgres

SCHEMAS = "ARRAY['console', 'config', 'data_proxy', 'rbac', 'access']"

UNCOMMENTED = {
    "schemas": f"""
        SELECT n.nspname
        FROM pg_namespace AS n
        WHERE n.nspname = ANY({SCHEMAS})
            AND obj_description(n.oid, 'pg_namespace') IS NULL
    """,
    "relations": f"""
        SELECT n.nspname || '.' || c.relname
        FROM pg_class AS c
        INNER JOIN pg_namespace AS n ON c.relnamespace = n.oid
        WHERE n.nspname = ANY({SCHEMAS})
            AND c.relkind IN ('r', 'p', 'v', 'f')
            AND obj_description(c.oid, 'pg_class') IS NULL
    """,
    "functions": f"""
        SELECT n.nspname || '.' || p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')'
        FROM pg_proc AS p
        INNER JOIN pg_namespace AS n ON p.pronamespace = n.oid
        WHERE n.nspname = ANY({SCHEMAS})
            AND obj_description(p.oid, 'pg_proc') IS NULL
            AND NOT EXISTS (
                SELECT FROM pg_depend AS d
                WHERE d.objid = p.oid AND d.deptype = 'e'
            )
    """,
}


@pytest.mark.postgres
class TestObjectComments:
    """Each object that the migrations create has a comment, so `\\d+` and PostgREST describe it."""

    @pytest.mark.parametrize("kind", UNCOMMENTED)
    async def test_every_object_of_the_application_schemas_has_a_comment(
        self, isolated_postgres: Postgres, kind: str
    ) -> None:
        """List the objects of one kind that have no comment, and expect none."""
        cursor = await isolated_postgres.connection.execute(UNCOMMENTED[kind].encode())
        missing = sorted(row[0] for row in await cursor.fetchall())
        assert missing == [], "no comment:\n" + "\n".join(missing)
