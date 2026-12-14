import itertools

import pytest
from psycopg.types.json import Jsonb

from tests.fixtures.console import as_token, refusal
from tests.fixtures.types import Postgres
from tests.helpers.core import scalar
from tests.helpers.rbac import act_as, revision, seed_grants


@pytest.mark.postgres
class TestRangeGrants:
    """Typed grants compare values, not their text representations."""

    @pytest.mark.parametrize(
        "grant",
        [
            {"type": "number"},
            {"type": "number", "lower": "10", "upper": "1"},
            {"type": "number", "lower": "1", "upper": "1", "bounds": "()"},
            {"type": "number", "lower": "NaN"},
            {"type": "number", "lower": "Infinity"},
            {"type": "date", "lower": "01/02/2026"},
            {"type": "timestamptz", "lower": "2026-01-01T00:00:00"},
            {"type": "text", "lower": "a"},
            {"type": "number", "lower": "1", "sql": "true"},
        ],
        ids=[
            "unbounded",
            "reversed",
            "empty",
            "nan",
            "infinity",
            "ambiguous-date",
            "missing-offset",
            "text",
            "unknown-field",
        ],
    )
    async def test_invalid_range_grants_fail_closed(
        self, console_api: Postgres, grant: object
    ) -> None:
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        assert (
            await refusal(
                console_api,
                "INSERT INTO access.policies (subject, scope, unit_type, \"range\") VALUES ('u', 'default', 'account', %s)",
                Jsonb(grant),
            )
            == "23514"
        )

    async def test_a_range_is_in_the_append_only_access_log(
        self, console_api: Postgres
    ) -> None:
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        grant = {"type": "number", "lower": "1", "upper": "1000", "bounds": "[)"}
        await console_api.connection.execute(
            "INSERT INTO access.policies (subject, scope, unit_type, \"range\") VALUES ('u', 'default', 'account', %s)",
            (Jsonb(grant),),
        )
        assert (
            await scalar(
                console_api, "SELECT \"range\" FROM access.audit WHERE subject = 'u'"
            )
            == grant
        )


INSUFFICIENT = "42501"


CHECK_VIOLATION = "23514"


NOT_NULL_VIOLATION = "23502"


UNIQUE_VIOLATION = "23505"


SCOPES = ["", "sales", "sales.orders", "sales.orders.items", "hr.staff"]


TOKENS: dict[str, tuple[str, list[str], str]] = {
    "admin": ("dp_admin", [], "sales"),
    "other-admin": ("dp_admin", [], "hr"),
    "project": ("dp_policy", ["*"], "sales"),
    "schema": ("dp_policy", ["orders"], "sales"),
    "no-permission": ("dp_api", ["orders"], "sales"),
}


REACH = {
    "admin": {"sales", "sales.orders", "sales.orders.items"},
    "other-admin": {"hr.staff"},
    "project": {"sales", "sales.orders", "sales.orders.items"},
    "schema": {"sales.orders", "sales.orders.items"},
    "no-permission": set(),
}


CASES = [
    pytest.param(
        token,
        scope,
        scope in REACH[token],
        id=f"{token}-at-{'all' if len(scope) == 0 else scope}",
    )
    for token, scope in itertools.product(TOKENS, SCOPES)
]


@pytest.mark.postgres
class TestPolicyRows:
    """A token acts on a grant when it has the permission of the action and reaches the scope of the grant."""

    @pytest.mark.parametrize(("token", "scope", "reaches"), CASES)
    async def test_a_token_reads_the_grants_of_its_reach(
        self, console_api: Postgres, token: str, scope: str, reaches: bool
    ) -> None:
        """Hide a grant outside the reach, and every grant from a token without read_policy."""
        await seed_grants(console_api, SCOPES)
        await act_as(console_api, *TOKENS[token])

        seen = await scalar(
            console_api,
            "SELECT count(*) FROM access.policies WHERE scope = %s::ltree",
            scope,
        )

        assert seen == (1 if reaches else 0)

    @pytest.mark.parametrize(("token", "scope", "reaches"), CASES)
    async def test_a_token_adds_a_grant_in_its_reach(
        self, console_api: Postgres, token: str, scope: str, reaches: bool
    ) -> None:
        """Refuse the insert of a grant that the token could not read back."""
        await act_as(console_api, *TOKENS[token])

        state = await refusal(
            console_api,
            "INSERT INTO access.policies VALUES ('bia', %s::ltree, 'cpf', '2')",
            scope,
        )

        assert state == (None if reaches else INSUFFICIENT)

    @pytest.mark.parametrize(("token", "scope", "reaches"), CASES)
    async def test_a_token_changes_a_grant_in_its_reach(
        self, console_api: Postgres, token: str, scope: str, reaches: bool
    ) -> None:
        """A hidden grant stays as it is, and the update does not say that it exists."""
        await seed_grants(console_api, SCOPES)
        await act_as(console_api, *TOKENS[token])

        cursor = await console_api.connection.execute(
            b"UPDATE access.policies SET unit_id = '9' WHERE scope = %s::ltree",
            (scope,),
        )

        assert cursor.rowcount == (1 if reaches else 0)

    @pytest.mark.parametrize(("token", "scope", "reaches"), CASES)
    async def test_a_token_deletes_a_grant_in_its_reach(
        self, console_api: Postgres, token: str, scope: str, reaches: bool
    ) -> None:
        """A hidden grant stays as it is."""
        await seed_grants(console_api, SCOPES)
        await act_as(console_api, *TOKENS[token])

        cursor = await console_api.connection.execute(
            b"DELETE FROM access.policies WHERE scope = %s::ltree", (scope,)
        )

        assert cursor.rowcount == (1 if reaches else 0)

    async def test_an_update_cannot_move_a_grant_out_of_the_reach(
        self, console_api: Postgres
    ) -> None:
        """The new row must pass the same check as an insert."""
        await seed_grants(console_api, SCOPES)
        await act_as(console_api, *TOKENS["schema"])

        state = await refusal(
            console_api,
            "UPDATE access.policies SET scope = 'hr.staff' WHERE scope = 'sales.orders'",
        )

        assert state == INSUFFICIENT


@pytest.mark.postgres
class TestPolicyColumns:
    """The columns refuse what no grant can mean."""

    @pytest.mark.parametrize(
        ("statement", "state"),
        [
            pytest.param(
                "INSERT INTO access.policies VALUES ('a', 'p.s.t', 'cpf', '1')",
                None,
                id="a-table-scope",
            ),
            pytest.param(
                "INSERT INTO access.policies VALUES ('a', 'p.s.t.u', 'cpf', '1')",
                CHECK_VIOLATION,
                id="a-scope-of-four-labels",
            ),
            pytest.param(
                "INSERT INTO access.policies VALUES ('a', 'p', NULL, '1')",
                NOT_NULL_VIOLATION,
                id="no-unit-type",
            ),
            pytest.param(
                "INSERT INTO access.policies VALUES ('a', 'p', 'cpf', NULL)",
                CHECK_VIOLATION,
                id="no-unit-id",
            ),
            pytest.param(
                "INSERT INTO access.policies VALUES ('', 'p', 'cpf', '1')",
                CHECK_VIOLATION,
                id="an-empty-subject",
            ),
        ],
    )
    async def test_a_grant_has_a_scope_of_up_to_three_labels_and_a_unit(
        self, console_api: Postgres, statement: str, state: str | None
    ) -> None:
        """Keep the scopes to `*`, `P`, `P.S` and `P.S.T`, and the unit whole."""
        assert await refusal(console_api, statement) == state

    async def test_the_same_grant_is_added_once(self, console_api: Postgres) -> None:
        """A grant of one subject, scope and unit is one row."""
        await seed_grants(console_api, SCOPES)

        state = await refusal(
            console_api,
            "INSERT INTO access.policies VALUES ('ana', 'sales', 'cpf', '1')",
        )

        assert state == UNIQUE_VIOLATION


@pytest.mark.postgres
class TestPolicyLog:
    """The log has one row for each change, and only the prune function removes rows."""

    async def test_every_change_is_logged_with_the_old_row_of_an_update_and_a_delete(
        self, console_api: Postgres
    ) -> None:
        """Write the new row of an insert and the old row of an update and a delete."""
        await console_api.connection.execute(
            b"INSERT INTO access.policies VALUES ('ana', 'sales.orders', 'unit', 'u1')"
        )
        await console_api.connection.execute(
            b"UPDATE access.policies SET unit_id = 'u2'"
        )
        await console_api.connection.execute(b"DELETE FROM access.policies")

        cursor = await console_api.connection.execute(
            b"SELECT subject, scope::text, unit_type, unit_id, action FROM access.audit ORDER BY changed_at, action"
        )

        assert sorted(await cursor.fetchall()) == [
            ("ana", "sales.orders", "unit", "u1", "insert"),
            ("ana", "sales.orders", "unit", "u1", "update"),
            ("ana", "sales.orders", "unit", "u2", "delete"),
        ]

    @pytest.mark.parametrize(("token", "scope", "reaches"), CASES)
    async def test_a_token_reads_the_log_of_its_reach(
        self, console_api: Postgres, token: str, scope: str, reaches: bool
    ) -> None:
        """Show a log row to a token with read_policy that reaches its scope."""
        await seed_grants(console_api, SCOPES)
        await act_as(console_api, *TOKENS[token])

        seen = await scalar(
            console_api,
            "SELECT count(*) FROM access.audit WHERE scope = %s::ltree",
            scope,
        )

        assert seen == (1 if reaches else 0)

    async def test_the_log_refuses_an_update_and_a_delete(
        self, console_api: Postgres
    ) -> None:
        """A log that an editor can change proves nothing."""
        await seed_grants(console_api, SCOPES)

        assert (
            await refusal(console_api, "UPDATE access.audit SET subject = 'eve'")
            == INSUFFICIENT
        )
        assert await refusal(console_api, "DELETE FROM access.audit") == INSUFFICIENT

    async def test_a_token_with_no_grant_on_the_log_writes_none(
        self, console_api: Postgres
    ) -> None:
        """The database role of the requests reads the log and writes nothing in it."""
        await act_as(console_api, *TOKENS["admin"])

        state = await refusal(
            console_api,
            "INSERT INTO access.audit VALUES ('eve', 'sales', 'cpf', '1', 'insert', now())",
        )

        assert state == INSUFFICIENT

    async def test_prune_log_removes_the_rows_older_than_the_retention_only(
        self, console_api: Postgres
    ) -> None:
        """Keep the recent rows, and stop only when the procedure runs."""
        await console_api.connection.execute(
            b"INSERT INTO access.audit VALUES ('old', 'sales', 'cpf', '1', 'insert', now() - '100 days'::interval),"
            b" ('new', 'sales', 'cpf', '1', 'insert', now() - '1 day'::interval)"
        )

        await console_api.connection.execute(b"CALL access.prune_log('90 days')")

        cursor = await console_api.connection.execute(
            b"SELECT subject FROM access.audit"
        )
        assert await cursor.fetchall() == [("new",)]


@pytest.mark.postgres
class TestPolicyCommit:
    """A write to the policy moves the revision once and waits for the standbys."""

    async def test_each_write_statement_moves_the_revision_once(
        self, console_api: Postgres
    ) -> None:
        """The proxy learns of a change from the revision, so a statement of many rows moves it by one."""
        revisions = [await revision(console_api)]

        for statement in (
            "INSERT INTO access.policies VALUES ('ana', 'sales', 'unit', 'u1'), ('bia', 'sales', 'unit', 'u2')",
            "UPDATE access.policies SET unit_id = 'u3'",
            "DELETE FROM access.policies",
        ):
            await console_api.connection.execute(statement.encode())
            revisions.append(await revision(console_api))

        assert [after - before for before, after in itertools.pairwise(revisions)] == [
            1,
            1,
            1,
        ]

    async def test_a_write_waits_for_the_standbys_in_its_own_transaction(
        self, console_api: Postgres
    ) -> None:
        """Raise synchronous_commit for the transaction of the write and no other."""
        before = await scalar(
            console_api, "SELECT current_setting('synchronous_commit')"
        )
        await console_api.connection.execute(
            b"INSERT INTO access.policies VALUES ('ana', 'sales', 'unit', 'u1')"
        )
        during = await scalar(
            console_api, "SELECT current_setting('synchronous_commit')"
        )
        await console_api.connection.rollback()
        after = await scalar(
            console_api, "SELECT current_setting('synchronous_commit')"
        )

        assert (before, during, after) == ("on", "remote_apply", "on")


async def add_history_row(pg: Postgres) -> None:
    """Write one row of the configuration history, as the trigger record_change does."""
    await pg.connection.execute(
        "INSERT INTO config.schemas (name, project, short_name) VALUES ('default__hist', 'default', 'hist')"
    )


@pytest.mark.postgres
class TestAppendOnlyTables:
    """The configuration history and the access log only grow, also for the owner."""

    @pytest.mark.parametrize(
        "statement",
        [
            pytest.param("UPDATE config.audit SET changed_by = 'eve'", id="update"),
            pytest.param("DELETE FROM config.audit", id="delete"),
            pytest.param("TRUNCATE config.audit", id="truncate"),
        ],
    )
    async def test_the_history_of_the_configuration_only_grows(
        self, console_api: Postgres, statement: str
    ) -> None:
        """A history that an editor or the owner can change proves nothing, as for the access log."""
        await add_history_row(console_api)

        assert await refusal(console_api, statement) == INSUFFICIENT

    async def test_the_history_keeps_the_row_that_a_change_wrote(
        self, console_api: Postgres
    ) -> None:
        """The refusal leaves the insert of the trigger alone."""
        await add_history_row(console_api)

        assert (
            await scalar(
                console_api,
                "SELECT count(*) FROM config.audit WHERE key = 'default__hist'",
            )
            == 1
        )

    async def test_a_token_without_read_config_sees_no_project_audit(
        self, console_api: Postgres
    ) -> None:
        """A project claim does not grant permission to read the audit."""
        await console_api.connection.execute(
            "INSERT INTO config.projects (name) VALUES ('auditproject')"
        )
        await act_as(console_api, "dp_api", [], "auditproject")

        assert await scalar(console_api, "SELECT count(*) FROM config.audit") == 0

    @pytest.mark.parametrize("table", ["config.audit", "access.audit"])
    @pytest.mark.parametrize("privilege", ["UPDATE", "DELETE", "TRUNCATE"])
    @pytest.mark.parametrize(
        "role", ["dp_api", "dp_policy", "dp_console", "dp_admin", "dp_operator"]
    )
    async def test_no_request_role_holds_a_write_privilege_on_the_history(
        self, console_api: Postgres, role: str, privilege: str, table: str
    ) -> None:
        """The triggers stop the owner, who is a superuser and ignores privileges. The request roles stop at the privilege."""
        assert (
            await scalar(
                console_api,
                "SELECT has_table_privilege(%s, %s, %s)",
                role,
                table,
                privilege,
            )
            is False
        )

    async def test_the_retention_job_of_the_owner_still_prunes_the_access_log(
        self, console_api: Postgres
    ) -> None:
        """The owner path is the procedure access.prune_log, which lifts the trigger for one transaction."""
        await console_api.connection.execute(
            b"INSERT INTO access.audit VALUES ('old', 'sales', 'unit', 'u1', 'insert', now() - interval '100 days')"
        )

        await console_api.connection.execute(b"CALL access.prune_log('90 days')")

        assert (
            await scalar(
                console_api, "SELECT count(*) FROM access.audit WHERE subject = 'old'"
            )
            == 0
        )

    async def test_the_access_log_refuses_a_truncate(
        self, console_api: Postgres
    ) -> None:
        """A row trigger does not see TRUNCATE, so the log needs its own guard."""
        await seed_grants(console_api, SCOPES)

        assert await refusal(console_api, "TRUNCATE access.audit") == INSUFFICIENT


pytestmark = pytest.mark.postgres
