import itertools
import json
from collections.abc import Mapping
from typing import Final

import psycopg
from psycopg.rows import TupleRow
from psycopg.sql import SQL, Identifier, Literal
from pydantic import BaseModel, Field

from sync.types import (
    TemplateValue,
)
from tests.constants import (
    RBAC_RULES,
    REQUEST_ROLES,
    SIGNER,
)
from tests.fixtures.console import as_token
from tests.fixtures.types import Postgres
from tests.helpers.core import scalar


class RbacRole(BaseModel):
    """One role of the rules file."""

    name: str
    description: str
    inherits: list[str] = Field(default_factory=list)
    permissions: list[str]


class RbacRules(BaseModel):
    """The rules file that the load_rbac template turns into SQL."""

    permissions: dict[str, dict[str, str]]
    roles: list[RbacRole]

    @property
    def features(self) -> list[str]:
        """Return every permission name, the action and the object joined by an underscore."""
        return sorted(
            f"{action}_{subject}"
            for subject, actions in self.permissions.items()
            for action in actions
            if action != "description"
        )

    def effective(self, role: str) -> set[str]:
        """Return the permissions of a role and of every role that it inherits."""
        by_name = {candidate.name: candidate for candidate in self.roles}
        pending, seen, found = [role], set[str](), set[str]()
        while len(pending) > 0:
            name = pending.pop()
            if name in seen or name not in by_name:
                continue
            seen.add(name)
            found.update(by_name[name].permissions)
            pending.extend(by_name[name].inherits)

        return found

    def changed(self, role: str, **update: list[str]) -> RbacRules:
        """Return a copy in which one role has other values."""
        return self.model_copy(
            update={
                "roles": [
                    candidate.model_copy(update=update)
                    if candidate.name == role
                    else candidate
                    for candidate in self.roles
                ]
            }
        )

    def context(self) -> Mapping[str, TemplateValue]:
        """Return the rules as the template context."""
        return {
            "permissions": {
                subject: dict(actions) for subject, actions in self.permissions.items()
            },
            "roles": [
                {
                    "name": role.name,
                    "description": role.description,
                    "inherits": list(role.inherits),
                    "permissions": list(role.permissions),
                }
                for role in self.roles
            ],
        }


RBAC: Final = RbacRules.model_validate_json(RBAC_RULES.read_text())


SOURCE_HASH: Final = "0f" * 32


async def install_rbac(
    pg: Postgres, rules: RbacRules = RBAC, source_hash: str = SOURCE_HASH
) -> None:
    """Render load_rbac with a rules file and run it in the test transaction."""
    await pg.connection.execute(
        SQL("SELECT rbac.apply({rules}::jsonb, {source_hash}, {anonymous_role})")
        .format(
            rules=Literal(json.dumps(rules.context())),
            anonymous_role=Literal("anon"),
            source_hash=Literal(source_hash),
        )
        .as_string(None)
        .encode()
    )


async def stored_roles(pg: Postgres) -> list[tuple[str, list[str]]]:
    """Return the rows of rbac.roles."""
    cursor = await pg.connection.execute(
        b"SELECT name, permissions FROM rbac.roles ORDER BY name"
    )
    return [(name, permissions) for name, permissions in await cursor.fetchall()]


async def empty_queues(pg: Postgres, dbos_schema: str) -> None:
    """Delete the queued workflows in the test transaction. A committed write of an earlier test queued some, and a trigger queues a workflow only when none waits."""
    await pg.connection.execute(
        SQL("DELETE FROM {}.workflow_status").format(Identifier(dbos_schema))
    )


async def queued_workflows(pg: Postgres, dbos_schema: str) -> list[str]:
    """Return the names of the workflows that wait in the DBOS queues."""
    cursor = await pg.connection.execute(
        SQL(
            """
            SELECT name FROM {}.workflow_status
            WHERE status = 'ENQUEUED' AND name IN ('reload_proxy', 'provision_schemas', 'cleanup_tables', 'reconcile_schedules')
            """
        ).format(Identifier(dbos_schema))
    )
    return sorted(itertools.starmap(str, await cursor.fetchall()))


async def revision(pg: Postgres) -> int:
    """Return the revision of the rules and of the access policy."""
    value = await scalar(pg, "SELECT value FROM rbac.revision")
    assert isinstance(value, int)
    return value


SERVING: Final = "auth_v"


async def make_serving_login(pg: Postgres) -> None:
    """Create a serving login that is a member of every role of the rules and of the anonymous role."""
    await pg.connection.execute(
        SQL("CREATE ROLE {} LOGIN NOINHERIT").format(Identifier(SERVING))
    )
    for role in (*(role.name for role in RBAC.roles), "anon"):
        await pg.connection.execute(
            SQL("GRANT {} TO {}").format(Identifier(role), Identifier(SERVING))
        )


async def verify_rbac(pg: Postgres, extra_roles: tuple[str, ...] = ()) -> None:
    """Render verify_rbac for the roles of the rules, and run it in the test transaction."""
    await pg.connection.execute(
        SQL(
            "SELECT rbac.verify(ARRAY[{roles}]::text[], {anonymous_role}, {serving_role})"
        )
        .format(
            roles=SQL(", ").join(
                (
                    Literal(role)
                    for role in (*(role.name for role in RBAC.roles), *extra_roles)
                )
            ),
            anonymous_role=Literal("anon"),
            serving_role=Literal(SERVING),
        )
        .as_string(None)
        .encode()
    )


async def create_request_roles(pg: Postgres) -> None:
    """Create the bootstrap roles that the cluster creates, then install the test roles, in the test transaction."""
    await pg.connection.execute(
        SQL(
            "CREATE ROLE dp_t_api NOLOGIN; CREATE ROLE anon_t NOLOGIN; "
            "CREATE ROLE {serving} LOGIN NOINHERIT; CREATE ROLE {signer} LOGIN NOINHERIT"
        )
        .format(serving=Identifier("auth_t"), signer=Identifier(SIGNER))
        .as_string(None)
        .encode()
    )
    rules: dict[str, object] = {
        "permissions": {},
        "roles": [{"name": role} for role in REQUEST_ROLES],
    }
    await pg.connection.execute(
        SQL(
            "SELECT rbac.install({rules}::jsonb, {source_hash}, {anonymous_role}, {baseline_role}, {serving_role})"
        )
        .format(
            rules=Literal(json.dumps(rules)),
            source_hash=Literal(SOURCE_HASH),
            anonymous_role=Literal("anon_t"),
            baseline_role=Literal("dp_t_api"),
            serving_role=Literal("auth_t"),
        )
        .as_string(None)
        .encode()
    )


async def create_schema_reader(
    pg: Postgres, name: str, template: str = "create_schema_reader"
) -> None:
    """Render one reader template for a schema of the test catalog and run it in the test transaction."""
    if template == "create_schema_reader":
        await pg.connection.execute(
            "SELECT provision.create_reader(%s, %s, %s)", (name, SIGNER, "test")
        )
    else:
        await pg.connection.execute("SELECT provision.drop_schema(%s)", (name,))


def install_rbac_sync(
    connection: psycopg.Connection[TupleRow], rules: RbacRules
) -> None:
    """Install a rules file in the open transaction of a property test."""
    connection.execute(
        SQL("SELECT rbac.apply({rules}::jsonb, {source_hash}, {anonymous_role})")
        .format(
            rules=Literal(json.dumps(rules.context())),
            anonymous_role=Literal("anon"),
            source_hash=Literal(SOURCE_HASH),
        )
        .as_string(None)
        .encode()
    )


def stored_roles_sync(
    connection: psycopg.Connection[TupleRow],
) -> list[tuple[str, list[str]]]:
    """Return the rows of rbac.roles."""
    rows = connection.execute(
        b"SELECT name, permissions FROM rbac.roles ORDER BY name"
    ).fetchall()

    return [(str(name), list(permissions)) for name, permissions in rows]


async def relations_with(
    pg: Postgres, privilege: str, *, any_column: bool, schema: str = "config"
) -> set[str]:
    """Return the tables of a schema on which the role of the tokens holds a privilege, on a column or on the table."""
    check = "has_any_column_privilege" if any_column else "has_table_privilege"
    cursor = await pg.connection.execute(
        f"""
        SELECT c.relname
        FROM pg_class AS c
        INNER JOIN pg_namespace AS n ON c.relnamespace = n.oid
        WHERE n.nspname = %s AND c.relkind IN ('r', 'p')
            AND {check}('dp_api', c.oid, %s)
        """.encode(),
        (schema, privilege),
    )

    return {name for (name,) in await cursor.fetchall()}


async def seed_grants(pg: Postgres, scopes: list[str]) -> None:
    """Give the subject ana one grant of the unit cpf 1 at each scope, as the owner of the table."""
    for scope in scopes:
        await pg.connection.execute(
            "INSERT INTO access.policies VALUES ('ana', %s::ltree, 'cpf', '1')",
            (scope,),
        )


async def act_as(pg: Postgres, role: str, schemas: list[str], project: str) -> None:
    """Act as a token with the database role of the requests, so that the row policies apply."""
    await as_token(pg, role, schemas, project=project, database_role=True)
