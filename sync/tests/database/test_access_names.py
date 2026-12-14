"""The access schema names its objects by what they are: policies, audit, reaches, covers and validate_range."""

import json
from typing import Final

import pytest
from psycopg.types.json import Jsonb

from tests.fixtures.console import as_token, refusal
from tests.fixtures.types import Postgres
from tests.helpers.core import scalar

pytestmark = pytest.mark.postgres

CHECK_VIOLATION: Final = "23514"
INSUFFICIENT: Final = "42501"


class TestNames:
    """One rename, with a view for the path that the provider calls."""

    async def test_the_tables_and_functions_have_their_new_names(
        self, console_api: Postgres
    ) -> None:
        """The old names are gone, except the view that the provider reads."""
        found = await (
            await console_api.connection.execute(
                "SELECT n.nspname || '.' || c.relname || ':' || c.relkind::text FROM pg_class c "
                "JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = 'access' AND c.relkind IN ('r', 'v') ORDER BY 1"
            )
        ).fetchall()
        functions = await (
            await console_api.connection.execute(
                "SELECT n.nspname || '.' || p.proname FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace "
                "WHERE p.proname IN ('in_reach', 'reaches', 'covers', 'checked_range', 'validate_range') "
                "AND n.nspname IN ('access', 'data_proxy') ORDER BY 1"
            )
        ).fetchall()

        assert [row[0] for row in found] == [
            "access.audit:r",
            "access.policies:r",
            "access.policy:v",
        ]
        assert [row[0] for row in functions] == [
            "access.covers",
            "access.reaches",
            "access.validate_range",
        ]


class TestPolicyView:
    """access.policy is a view over access.policies, with the rights of the caller."""

    async def test_a_token_adds_reads_and_deletes_a_grant_through_the_view(
        self, console_api: Postgres
    ) -> None:
        """The provider sends INSERT, SELECT and DELETE to access.policy. The row policies of the table decide."""
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        inserted = await (
            await console_api.connection.execute(
                "INSERT INTO access.policy (subject, scope, unit_type, unit_id) "
                "VALUES ('via-view', 'default', 'unit', '1') RETURNING subject, scope::text, unit_id"
            )
        ).fetchall()
        read = await (
            await console_api.connection.execute(
                "SELECT subject FROM access.policy WHERE subject = 'via-view'"
            )
        ).fetchall()
        in_table = await scalar(
            console_api,
            "SELECT count(*) FROM access.policies WHERE subject = 'via-view'",
        )
        await console_api.connection.execute(
            "DELETE FROM access.policy WHERE subject = 'via-view'"
        )
        gone = await scalar(
            console_api,
            "SELECT count(*) FROM access.policies WHERE subject = 'via-view'",
        )

        assert inserted == [("via-view", "default", "1")]
        assert read == [("via-view",)]
        assert in_table == 1
        assert gone == 0

    async def test_the_view_hides_the_grants_of_another_project(
        self, console_api: Postgres
    ) -> None:
        """security_invoker keeps the row policies: a token for one project reads no grant of another."""
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        await console_api.connection.execute("RESET ROLE")
        await console_api.connection.execute(
            "INSERT INTO access.policies (subject, scope, unit_type, unit_id) "
            "VALUES ('mine', 'default', 'unit', '1'), ('theirs', 'other', 'unit', '1')"
        )
        await as_token(
            console_api, "dp_admin", ["*"], project="default", database_role=True
        )

        rows = await (
            await console_api.connection.execute(
                "SELECT subject FROM access.policy WHERE subject IN ('mine', 'theirs') ORDER BY 1"
            )
        ).fetchall()

        assert rows == [("mine",)]

    async def test_a_token_without_a_permission_writes_nothing_through_the_view(
        self, console_api: Postgres
    ) -> None:
        """A reader that holds no create_policy is refused through the view as it is through the table."""
        await as_token(console_api, "dp_api", ["*"], database_role=True)

        assert (
            await refusal(
                console_api,
                "INSERT INTO access.policy (subject, scope, unit_type, unit_id) VALUES ('x', 'default', 'unit', '1')",
            )
            is not None
        )


class TestCanonicalRange:
    """One range has one spelling, so policy_range_key sees a duplicate."""

    @pytest.mark.parametrize(
        ("given", "stored"),
        [
            pytest.param(
                {"lower": "10.0", "upper": "20"},
                {"lower": "10", "upper": "20"},
                id="trailing-zero",
            ),
            pytest.param(
                {"lower": "+10", "upper": "20"},
                {"lower": "10", "upper": "20"},
                id="plus-sign",
            ),
            pytest.param(
                {"lower": "1e1", "upper": "2E1"},
                {"lower": "10", "upper": "20"},
                id="exponent",
            ),
            pytest.param(
                {"lower": "0010", "upper": "20.50"},
                {"lower": "10", "upper": "20.5"},
                id="leading-zeros",
            ),
            pytest.param(
                {"lower": "-0.0", "upper": "5"},
                {"lower": "0", "upper": "5"},
                id="negative-zero",
            ),
            pytest.param(
                {"lower": "1.50", "upper": None}, {"lower": "1.5"}, id="open-upper"
            ),
        ],
    )
    async def test_a_number_is_stored_in_its_shortest_form(
        self,
        console_api: Postgres,
        given: dict[str, str | None],
        stored: dict[str, str],
    ) -> None:
        """validate_range returns trim_scale of each endpoint, so 10, 10.0, +10 and 1e1 are the same text."""
        grant = {"type": "number", "bounds": "[]", **given}

        result = await scalar(
            console_api,
            "SELECT access.validate_range(%s::jsonb)::text",
            json.dumps(grant),
        )

        assert json.loads(str(result)) == {"type": "number", "bounds": "[]", **stored}

    async def test_two_spellings_of_one_range_are_one_row(
        self, console_api: Postgres
    ) -> None:
        """The unique index sees a duplicate after the trigger stores the canonical form."""
        await console_api.connection.execute(
            "INSERT INTO access.policies (subject, scope, unit_type, range) VALUES ('dup', 'default', 'account', %s)",
            (Jsonb({"type": "number", "lower": "10", "upper": "20", "bounds": "[]"}),),
        )

        code = await refusal(
            console_api,
            "INSERT INTO access.policies (subject, scope, unit_type, range) VALUES ('dup', 'default', 'account', %s)",
            Jsonb({"type": "number", "lower": "10.0", "upper": "2e1", "bounds": "[]"}),
        )

        assert code == "23505"

    async def test_a_temporal_range_keeps_its_one_spelling(
        self, console_api: Postgres
    ) -> None:
        """Dates and timestamps already have one spelling, so the function leaves them alone."""
        grant = {
            "type": "date",
            "lower": "2026-01-01",
            "upper": "2026-02-01",
            "bounds": "[)",
        }

        result = await scalar(
            console_api,
            "SELECT access.validate_range(%s::jsonb)::text",
            json.dumps(grant),
        )

        assert json.loads(str(result)) == grant

    async def test_a_stored_range_is_its_own_canonical_form(
        self, console_api: Postgres
    ) -> None:
        """The CHECK compares the column with validate_range of the column, so the function is idempotent."""
        grant = {"type": "number", "lower": "1.5", "upper": "10", "bounds": "[)"}

        once = await scalar(
            console_api,
            "SELECT access.validate_range(%s::jsonb)::text",
            json.dumps(grant),
        )
        twice = await scalar(
            console_api,
            "SELECT access.validate_range(access.validate_range(%s::jsonb))::text",
            json.dumps(grant),
        )

        assert json.loads(str(once)) == json.loads(str(twice)) == grant


class TestGrants:
    """Section 14.7: users hold EXECUTE only where a row policy calls the function, or where we decided so."""

    async def test_a_request_role_runs_reaches_and_not_covers(
        self, console_api: Postgres
    ) -> None:
        """reaches is in every row policy. No policy calls covers, and PostgREST serves access, so covers stays closed."""
        reaches = await scalar(
            console_api,
            "SELECT has_function_privilege('dp_api', 'access.reaches(ltree)', 'EXECUTE')",
        )
        covers = await scalar(
            console_api,
            "SELECT has_function_privilege('dp_api', 'access.covers(ltree,text)', 'EXECUTE')",
        )

        assert (reaches, covers) == (True, False)

    async def test_validate_range_is_closed_to_public_and_open_to_the_request_role(
        self, console_api: Postgres
    ) -> None:
        """A CHECK constraint runs its function as the caller, so dp_api needs EXECUTE. PUBLIC and anon do not."""
        rows = await (
            await console_api.connection.execute(
                "SELECT r.rolname FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) a "
                "LEFT JOIN pg_roles r ON r.oid = a.grantee WHERE p.oid = 'access.validate_range(jsonb)'::regprocedure "
                "AND a.grantee <> p.proowner ORDER BY 1"
            )
        ).fetchall()

        assert rows == [("dp_api",)]

    async def test_a_request_role_still_writes_a_range_grant(
        self, console_api: Postgres
    ) -> None:
        """The CHECK and the trigger store the canonical form for a token that holds create_policy."""
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        await console_api.connection.execute(
            "INSERT INTO access.policies (subject, scope, unit_type, range) VALUES ('rw', 'default', 'account', %s)",
            (Jsonb({"type": "number", "lower": "1.0", "bounds": "[]"}),),
        )

        stored = await scalar(
            console_api,
            "SELECT range ->> 'lower' FROM access.policies WHERE subject = 'rw'",
        )
        assert stored == "1"

    async def test_an_invalid_range_still_fails_closed(
        self, console_api: Postgres
    ) -> None:
        """The new function keeps every rule of the old one."""
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        assert (
            await refusal(
                console_api,
                "INSERT INTO access.policies (subject, scope, unit_type, range) VALUES ('bad', 'default', 'account', %s)",
                Jsonb({"type": "number", "lower": "NaN"}),
            )
            == CHECK_VIOLATION
        )
