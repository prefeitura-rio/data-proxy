from sync.views.mappings import scope_path
from tests.fixtures.types import Postgres
from tests.helpers.core import (
    execute_sql,
    set_setting,
)


async def insert_access_policy(
    pg: Postgres,
    subject: str,
    unit_type: str,
    unit_id: str,
    *,
    scope: str | None = None,
) -> None:
    """Insert one grant into access.policies, at the scope of the test schema unless the test gives another."""
    await execute_sql(
        pg,
        "postgres/insert_access_policy",
        params={
            "subject": subject,
            "scope": scope_path(pg.namespace.schema) if scope is None else scope,
            "unit_type": unit_type,
            "unit_id": unit_id,
        },
    )


async def grant_everything(pg: Postgres, subject: str = "u") -> None:
    """Act as the subject and give it the wildcard grant (*, *), which reads every row of the schema."""
    await set_setting(pg, "app.claim_sub", subject)
    await insert_access_policy(pg, subject, "*", "*")


async def act_as_token(
    pg: Postgres, role: str, schemas: str, *, project: str | None = None
) -> None:
    """Give the connection the permissions of one role and the schemas claim of a token.

    The settings last for the whole session, so they survive a commit. rbac.load()
    sets them for one transaction, as the pre-request function does for a request.
    """
    entries: list[str] = schemas.split(",") if schemas != "" else []
    project = (
        project
        if project is not None
        else next(
            (name.partition("__")[0] for name in entries if "__" in name), "default"
        )
    )
    short_entries = [name.removeprefix(f"{project}__") for name in entries]
    short = ",".join(short_entries)
    physical = ",".join(
        name if name == "*" else f"{project}__{name}" for name in short_entries
    )
    await pg.connection.execute(
        "SELECT set_config('rbac.project', %s, false), set_config('app.claim_project', %s, false)",
        (project, project),
    )
    await pg.connection.execute(
        """
        SELECT
            set_config(
                'rbac.permissions',
                coalesce((SELECT permissions::text FROM rbac.roles WHERE name = %s), ''),
                false
            ),
            set_config('rbac.schemas', %s::text[]::text, false),
            set_config('app.claim_role', %s, false),
            set_config('app.claim_schemas', %s, false)
        """,
        (role, physical.split(",") if len(physical) > 0 else [], role, short),
    )
