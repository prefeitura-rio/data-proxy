import asyncio
import json
from pathlib import Path
from typing import ClassVar, LiteralString

import psycopg
import pytest
from psycopg import AsyncConnection
from psycopg.sql import SQL, Identifier, Literal
from psycopg.types.json import Jsonb
from pydantic import JsonValue

from sync.models import PartitionedTable, SyncConfig
from sync.state import read_sync_config
from tests.constants import PROXY_CONSOLE_CONFIG
from tests.fixtures.console import (
    add_policy_schema,
    add_schema,
    add_table,
    as_token,
    refusal,
    seed,
)
from tests.fixtures.types import Postgres
from tests.helpers.console import (
    ADD_PROJECT,
    ADD_SCHEMA,
    RULES,
    Document,
    add_projects,
    add_schemas,
    export,
    exported,
    hr_schema,
    load_claims,
    member,
    preview,
    projects_document,
)
from tests.helpers.core import (
    names,
    scalar,
    set_request_headers,
    set_setting,
)
from tests.helpers.rbac import (
    RBAC,
    SOURCE_HASH,
    empty_queues,
    queued_workflows,
)

CHECK_VIOLATION = "23514"


FOREIGN_KEY_VIOLATION = "23503"


UNIQUE_VIOLATION = "23505"


RESTRICT_VIOLATION = "23001"


INSUFFICIENT = "42501"


class TestNamedConnections:
    async def test_owner_provisions_names_and_types_only(
        self, isolated_postgres: Postgres
    ) -> None:
        """Keep credentials and adapter settings outside the public registry."""
        pg = isolated_postgres
        await pg.connection.execute(
            "SELECT config.provision_connections(%s)",
            (
                Jsonb(
                    {
                        "primary": {
                            "type": "bigquery",
                            "settings": {},
                            "credentialsDirectory": "/sources/primary",
                        }
                    }
                ),
            ),
        )
        cursor = await pg.connection.execute(
            "SELECT to_jsonb(c) FROM config.connections AS c"
        )
        assert await cursor.fetchall() == [({"name": "primary", "type": "bigquery"},)]

    @pytest.mark.parametrize(
        "document",
        [
            pytest.param([], id="not-an-object"),
            pytest.param({"": {"type": "bigquery"}}, id="empty-name"),
            pytest.param({"test": dict[str, str]()}, id="missing-type"),
            pytest.param({"test": {"type": ""}}, id="empty-type"),
            pytest.param(
                {"test": {"type": "bigquery", "settings": []}}, id="invalid-settings"
            ),
            pytest.param(
                {"test": {"type": "bigquery", "credentialsDirectory": ""}},
                id="empty-directory",
            ),
            pytest.param(
                {"test": {"type": "bigquery", "unknown": True}}, id="unknown-field"
            ),
        ],
    )
    async def test_rejects_invalid_deployment_documents(
        self, isolated_postgres: Postgres, document: object
    ) -> None:
        """Reject malformed provisioning input at the database boundary."""
        assert (
            await refusal(
                isolated_postgres,
                "SELECT config.provision_connections(%s)",
                Jsonb(document),
            )
            == "22023"
        )

    @pytest.mark.parametrize(
        ("body", "sqlstate"),
        [
            pytest.param({}, "22023", id="missing-connection"),
            pytest.param({"connection": ""}, "22023", id="empty-connection"),
            pytest.param({"connection": "unknown"}, "23503", id="unknown-connection"),
            pytest.param(
                {"source": {"type": "bigquery"}}, "22023", id="old-source-document"
            ),
            pytest.param(
                {"connection": "test", "source": {"type": "bigquery"}},
                "22023",
                id="source-alias",
            ),
            pytest.param(
                {"connection": "test", "settings": {}}, "22023", id="old-settings"
            ),
        ],
    )
    async def test_public_import_requires_a_known_connection(
        self, console_api: Postgres, body: dict[str, JsonValue], sqlstate: str
    ) -> None:
        """Reject legacy fields and unknown names without a partial import."""
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        document = {"projects": {"default": {"schemas": {"named": body}}}}
        assert (
            await refusal(
                console_api, "SELECT config.current(document => %s)", Jsonb(document)
            )
            == sqlstate
        )
        assert await scalar(console_api, "SELECT count(*) FROM config.schemas") == 0

    async def test_registry_is_read_only_for_request_roles(
        self, isolated_postgres: Postgres
    ) -> None:
        """Give request roles registry reads without provisioning or mutation rights."""
        pg = isolated_postgres
        assert (
            await scalar(
                pg,
                "SELECT has_table_privilege('dp_api', 'config.connections', 'SELECT')",
            )
            is True
        )
        for privilege in ("INSERT", "UPDATE", "DELETE", "TRUNCATE"):
            assert (
                await scalar(
                    pg,
                    "SELECT has_table_privilege('dp_api', 'config.connections', %s)",
                    privilege,
                )
                is False
            )
        assert (
            await scalar(
                pg,
                "SELECT has_function_privilege('dp_api', 'config.provision_connections(jsonb)', 'EXECUTE')",
            )
            is False
        )

    async def test_referenced_connections_survive_failed_reprovisioning(
        self, isolated_postgres: Postgres
    ) -> None:
        """Reject removal or type changes without losing existing schemas."""
        pg = isolated_postgres
        await pg.connection.execute(
            'SELECT config.provision_connections(\'{"primary":{"type":"bigquery"}}\')'
        )
        await pg.connection.execute(
            "INSERT INTO config.schemas (project, short_name, connection) VALUES ('default', 'named', 'primary')"
        )
        documents: list[dict[str, JsonValue]] = [{}, {"primary": {"type": "postgres"}}]
        for document in documents:
            assert (
                await refusal(
                    pg, "SELECT config.provision_connections(%s)", Jsonb(document)
                )
                is not None
            )
        assert (
            await scalar(
                pg,
                "SELECT connection FROM config.schemas WHERE name = 'default__named'",
            )
            == "primary"
        )
        assert (
            await scalar(
                pg, "SELECT type FROM config.connections WHERE name = 'primary'"
            )
            == "bigquery"
        )

    @pytest.mark.parametrize(
        ("source", "expected"),
        [
            pytest.param("bq-prod", True, id="hyphen"),
            pytest.param("My-BQ.Connection", True, id="mixed-case-and-dot"),
            pytest.param("a.b", True, id="dot"),
            pytest.param("", False, id="empty"),
            pytest.param("a,b", False, id="comma"),
            pytest.param("a:b", False, id="colon"),
            pytest.param('a"b', False, id="quote"),
            pytest.param("two words", False, id="space"),
            pytest.param("a\tb", False, id="tab"),
            pytest.param("a\nb", False, id="newline"),
        ],
    )
    async def test_backend_source_preserves_connection_names(
        self, isolated_postgres: Postgres, source: str, expected: bool
    ) -> None:
        """Preserve opaque names that cannot change the backend-list grammar."""
        assert (
            await scalar(
                isolated_postgres,
                "SELECT data_proxy.valid_backends(%s)",
                json.dumps([{"backend": "duckdb", "source": source}]),
            )
            is expected
        )


class TestConnectionMigration:
    async def test_requires_an_explicit_mapping_and_preserves_rows_and_history(
        self, isolated_postgres: Postgres
    ) -> None:
        """Abort an unavailable conversion, then preserve the mapped schema and its audit history."""
        pg = isolated_postgres
        await pg.connection.execute(
            "ALTER TABLE config.schemas DROP COLUMN connection; "
            "DROP TABLE config.connections; "
            "DROP FUNCTION config.provision_connections(jsonb); "
            "ALTER TABLE config.schemas ADD COLUMN source text NOT NULL DEFAULT 'bigquery', ADD COLUMN settings jsonb; "
            "INSERT INTO config.schemas (project, short_name, claim, encrypted, settings) "
            "VALUES ('default', 'existing', 'cpf', true, NULL)"
        )
        history = await scalar(
            pg, "SELECT jsonb_agg(to_jsonb(a) ORDER BY id) FROM config.audit AS a"
        )
        versions = await scalar(
            pg, "SELECT jsonb_agg(to_jsonb(v) ORDER BY id) FROM goose_db_version AS v"
        )
        migration = (
            Path(__file__).parents[3] / "migrations/console/00045_rls_schema.sql"
        ).read_text()
        conversion = migration.split("-- Move row-rule operations", 1)[0]
        conversion = conversion.replace("${AUTH_USER_ROLE}", "dp_api").replace(
            "${AUTH_ANON_ROLE}", "anon"
        )

        with pytest.raises(
            psycopg.errors.InvalidParameterValue, match="requires matching"
        ):
            async with pg.connection.transaction():
                await pg.connection.execute(conversion.encode())
        assert (
            await scalar(
                pg, "SELECT source FROM config.schemas WHERE name = 'default__existing'"
            )
            == "bigquery"
        )

        await pg.connection.execute(
            "SELECT set_config('config.connections_document', %s, true)",
            (json.dumps({"primary": {"type": "bigquery", "settings": {}}}),),
        )
        await pg.connection.execute(
            "SELECT set_config('config.schema_connections', %s, true)",
            (json.dumps({"default__existing": "primary"}),),
        )
        await pg.connection.execute(conversion.encode())

        cursor = await pg.connection.execute(
            "SELECT name, connection, claim, encrypted FROM config.schemas"
        )
        assert await cursor.fetchall() == [
            ("default__existing", "primary", "cpf", True)
        ]
        assert (
            await scalar(
                pg,
                "SELECT jsonb_agg(to_jsonb(a) ORDER BY id) FROM config.audit AS a WHERE action = 'insert'",
            )
            == history
        )
        assert (
            await scalar(
                pg,
                "SELECT jsonb_agg(to_jsonb(v) ORDER BY id) FROM goose_db_version AS v",
            )
            == versions
        )


class TestUniqueKey:
    async def test_table_writes_reach_the_worker(self, console_api: Postgres) -> None:
        """Expose a key through the table API permissions and the worker configuration."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        await console_api.connection.execute(
            "INSERT INTO config.tables (name, schema, unique_key) "
            "VALUES ('p.d.keyed', 'default__sales', 'id')"
        )
        await console_api.connection.execute(
            "UPDATE config.tables SET unique_key = 'cpf' WHERE name = 'p.d.keyed'"
        )

        config = SyncConfig.model_validate(await export(console_api))
        table = next(table for table in config.tables if table.name == "p.d.keyed")

        assert table.unique_key == "cpf"

    async def test_export_and_import_preserve_the_key(
        self, console_api: Postgres
    ) -> None:
        """Restore the declared key from the database export."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        await console_api.connection.execute(
            "UPDATE config.tables SET unique_key = 'cpf' WHERE name = 'p.d.orders'"
        )
        document = await export(console_api)
        await console_api.connection.execute(
            "UPDATE config.tables SET unique_key = NULL WHERE name = 'p.d.orders'"
        )

        await console_api.connection.execute(
            "SELECT config.current(document => %s)", (Jsonb(document),)
        )

        assert (
            await scalar(
                console_api,
                "SELECT unique_key FROM config.tables WHERE name = 'p.d.orders'",
            )
            == "cpf"
        )
        assert await export(console_api) == document

    async def test_an_omitted_key_clears_the_previous_value(
        self, console_api: Postgres
    ) -> None:
        """Treat an absent optional key as no declared unique column."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        document = await export(console_api)
        await console_api.connection.execute(
            "UPDATE config.tables SET unique_key = 'cpf' WHERE name = 'p.d.orders'"
        )

        await console_api.connection.execute(
            "SELECT config.current(document => %s)", (Jsonb(document),)
        )

        assert (
            await scalar(
                console_api,
                "SELECT unique_key FROM config.tables WHERE name = 'p.d.orders'",
            )
            is None
        )
        assert await export(console_api) == document

    async def test_an_empty_key_is_rejected(self, console_api: Postgres) -> None:
        """Reject an empty column name at the database boundary."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        assert (
            await refusal(
                console_api,
                "UPDATE config.tables SET unique_key = '' WHERE name = 'p.d.orders'",
            )
            == CHECK_VIOLATION
        )


class TestProjectNames:
    """A schema has one name in the database: its project, two underscores and its short name, also in the project default."""

    @pytest.mark.parametrize(
        ("project", "short_name", "name"),
        [
            pytest.param(
                "sales", "orders", "sales__orders", id="a-project-adds-its-prefix"
            ),
            pytest.param(
                "default", "orders", "default__orders", id="default-has-a-prefix-too"
            ),
            pytest.param(
                "sales", "a_b", "sales__a_b", id="the-short-name-keeps-its-underscores"
            ),
        ],
    )
    async def test_the_name_comes_from_the_project_and_the_short_name(
        self, console_api: Postgres, project: str, short_name: str, name: str
    ) -> None:
        """Let the database build the name that the sync, the proxy and the roles use."""
        await add_projects(console_api, "sales")

        await add_schemas(console_api, (project, short_name))

        assert await names(console_api, "SELECT name FROM config.schemas") == [name]

    async def test_a_name_with_its_project_gives_the_short_name(
        self, console_api: Postgres
    ) -> None:
        """Let an insert that gives only the name work, when the name starts with its project."""
        await console_api.connection.execute(
            b"INSERT INTO config.schemas (connection, name) VALUES ('test', 'default__hr')"
        )

        cursor = await console_api.connection.execute(
            b"SELECT name, project, short_name FROM config.schemas"
        )

        assert await cursor.fetchall() == [("default__hr", "default", "hr")]

    @pytest.mark.parametrize(
        ("project", "state"),
        [
            pytest.param("sales2", None, id="letters-and-digits"),
            pytest.param("a_b", CHECK_VIOLATION, id="underscore"),
            pytest.param("Sales", CHECK_VIOLATION, id="upper-case"),
            pytest.param("1sales", CHECK_VIOLATION, id="starts-with-a-digit"),
            pytest.param("a" * 30, None, id="30-characters"),
            pytest.param("a" * 31, CHECK_VIOLATION, id="31-characters"),
            pytest.param("default", UNIQUE_VIOLATION, id="default-exists"),
        ],
    )
    async def test_a_project_name_has_letters_and_digits_only(
        self, console_api: Postgres, project: str, state: str | None
    ) -> None:
        """Keep the first underscore of a name the end of the project, so a name has one reading."""
        assert await refusal(console_api, ADD_PROJECT, project) == state

    @pytest.mark.parametrize(
        ("project", "short_name", "state"),
        [
            pytest.param("sales", "orders", None, id="a-valid-schema"),
            pytest.param(
                "missing", "orders", FOREIGN_KEY_VIOLATION, id="unknown-project"
            ),
            pytest.param("sales", "x" * 49, None, id="name-of-56-characters"),
            pytest.param(
                "sales", "x" * 50, CHECK_VIOLATION, id="name-of-57-characters"
            ),
            pytest.param(
                "sales", "Orders", CHECK_VIOLATION, id="upper-case-short-name"
            ),
        ],
    )
    async def test_the_schema_checks_follow_the_whole_name(
        self,
        console_api: Postgres,
        project: str,
        short_name: str,
        state: str | None,
    ) -> None:
        """Apply the rules of the schema name to the name that the project makes."""
        await add_projects(console_api, "sales")

        assert await refusal(console_api, ADD_SCHEMA, project, short_name) == state

    @pytest.mark.parametrize(
        ("domain", "value", "valid"),
        [
            pytest.param("project_name", "sales", True, id="project"),
            pytest.param("project_name", "a_b", False, id="project-underscore"),
            pytest.param("project_name", "a" * 31, False, id="project-too-long"),
            pytest.param("schema_name", "orders_2", True, id="schema"),
            pytest.param("schema_name", "A!", False, id="schema-bad-characters"),
            pytest.param(
                "schema_name", "_x", False, id="schema-starts-with-underscore"
            ),
            pytest.param("claim_name", "preferred_username", True, id="claim"),
            pytest.param("claim_name", "1x", False, id="claim-starts-with-a-digit"),
            pytest.param("claim_name", "a-b", False, id="claim-hyphen"),
        ],
    )
    async def test_each_name_rule_has_one_domain(
        self, console_api: Postgres, domain: str, value: str, valid: bool
    ) -> None:
        """The domain holds the rule that the CHECK constraints of the config tables test."""
        assert (
            await scalar(
                console_api,
                "SELECT pg_input_is_valid(%s, %s)",
                value,
                f"config.{domain}",
            )
            is valid
        )

    @pytest.mark.parametrize(
        ("statement", "params"),
        [
            pytest.param(
                "INSERT INTO config.projects (name) VALUES (%s)",
                ("Bad!",),
                id="project",
            ),
            pytest.param(
                "INSERT INTO config.schemas (connection, project, short_name) VALUES ('test', 'default', %s)",
                ("A!",),
                id="schema",
            ),
            pytest.param(
                "INSERT INTO config.schemas (connection, project, short_name, claim) VALUES ('test', 'default', 'ok', %s)",
                ("1x",),
                id="claim",
            ),
        ],
    )
    async def test_a_bad_name_raises_a_check_violation(
        self, console_api: Postgres, statement: str, params: tuple[str, ...]
    ) -> None:
        """A name that the domain refuses stops at the table, with the state of a check violation."""
        with pytest.raises(psycopg.errors.CheckViolation):
            async with console_api.connection.transaction():
                await console_api.connection.execute(statement.encode(), params)

    async def test_two_schemas_never_share_a_name(self, console_api: Postgres) -> None:
        """Refuse `a_b` of default and `b` of project a, because both would keep their files in the S3 folder `a_b`."""
        await add_projects(console_api, "a")
        await add_schemas(console_api, ("default", "a_b"))

        assert await refusal(console_api, ADD_SCHEMA, "a", "b") == UNIQUE_VIOLATION

    async def test_a_schema_cannot_change_its_project_or_its_short_name(
        self, console_api: Postgres
    ) -> None:
        """Make a rename the same as a delete and an add, because the physical schema follows the name."""
        await add_projects(console_api, "sales", "hr")
        await add_schemas(console_api, ("sales", "orders"))

        move = "UPDATE config.schemas SET project = 'hr' WHERE name = 'sales__orders'"
        rename = "UPDATE config.schemas SET short_name = 'sales' WHERE name = 'sales__orders'"
        same = "UPDATE config.schemas SET short_name = short_name WHERE name = 'sales__orders'"

        assert await refusal(console_api, move) == CHECK_VIOLATION
        assert await refusal(console_api, rename) == CHECK_VIOLATION
        assert await refusal(console_api, same) is None

    async def test_a_project_with_schemas_cannot_be_deleted(
        self, console_api: Postgres
    ) -> None:
        """Keep a delete of a project from reaching the data of its schemas."""
        await add_projects(console_api, "sales", "empty")
        await add_schemas(console_api, ("sales", "orders"))

        full = "DELETE FROM config.projects WHERE name = 'sales'"
        empty = "DELETE FROM config.projects WHERE name = 'empty'"

        assert await refusal(console_api, full) == RESTRICT_VIOLATION
        assert await refusal(console_api, empty) is None


@pytest.mark.usefixtures("claim_seed")
class TestProjectClaims:
    @pytest.mark.parametrize(
        ("schemas", "project", "expected"),
        [
            pytest.param(
                "orders,crm", "sales", "{sales__crm,sales__orders}", id="short-names"
            ),
            pytest.param(
                "orders:*", "sales", "{sales__orders:*}", id="schema-row-wildcard"
            ),
            pytest.param("*", "hr", "{*}", id="project-bound-wildcard"),
            pytest.param(
                "sample", "default", "{default__sample}", id="default-project"
            ),
            pytest.param("future", "missing", "{missing__future}", id="future-schema"),
            pytest.param("", "sales", "", id="project-alone-grants-no-schema"),
        ],
    )
    async def test_short_schema_names_are_qualified_with_one_project(
        self, console_api: Postgres, schemas: str, project: str, expected: str
    ) -> None:
        """The project sets the namespace, not an independent grant to all its schemas."""
        assert (
            await load_claims(console_api, schemas=schemas, project=project) == expected
        )

    async def test_a_wildcard_covers_future_schemas_only_in_its_project(
        self, console_api: Postgres
    ) -> None:
        """A wildcard remains bound to the project when configuration changes."""
        await load_claims(console_api, project="hr", schemas="*")
        await add_schemas(console_api, ("hr", "payroll"))
        assert await scalar(console_api, "SELECT rbac.reaches('hr__payroll')") is True
        assert (
            await scalar(console_api, "SELECT rbac.reaches('sales__orders')") is False
        )

    @pytest.mark.parametrize(
        ("project", "schemas", "reads"),
        [
            pytest.param(
                "sales",
                ["crm", "orders"],
                ["sales__crm", "sales__orders"],
                id="listed-schemas",
            ),
            pytest.param("hr", ["staff"], ["hr__staff"], id="another-bound-project"),
            pytest.param(
                "sales",
                ["*"],
                ["sales__crm", "sales__orders"],
                id="wildcard-stays-in-project",
            ),
            pytest.param("sales", [], [], id="no-schema-grant"),
        ],
    )
    async def test_a_project_token_reads_only_its_schemas(
        self, console_api: Postgres, project: str, schemas: list[str], reads: list[str]
    ) -> None:
        await as_token(
            console_api, "dp_console", schemas, project=project, database_role=True
        )
        assert (
            await names(console_api, "SELECT name FROM config.schemas ORDER BY name")
            == reads
        )

    @pytest.mark.parametrize(
        ("role", "schemas", "target", "state"),
        [
            pytest.param(
                "dp_console", ["ledger"], "sales", None, id="listed-future-schema"
            ),
            pytest.param(
                "dp_console", ["ledger"], "hr", INSUFFICIENT, id="another-project"
            ),
            pytest.param("dp_console", ["*"], "sales", None, id="wildcard-in-project"),
            pytest.param("dp_console", [], "sales", INSUFFICIENT, id="no-schema-grant"),
            pytest.param(
                "dp_api", ["ledger"], "sales", INSUFFICIENT, id="no-create-permission"
            ),
            pytest.param("dp_admin", [], "sales", None, id="admin-in-project"),
            pytest.param(
                "dp_admin", [], "hr", INSUFFICIENT, id="admin-cannot-cross-project"
            ),
        ],
    )
    async def test_schema_creation_stays_in_the_bound_project(
        self,
        console_api: Postgres,
        role: str,
        schemas: list[str],
        target: str,
        state: str | None,
    ) -> None:
        await as_token(console_api, role, schemas, project="sales", database_role=True)
        assert await refusal(console_api, ADD_SCHEMA, target, "ledger") == state


@pytest.mark.usefixtures("rows_seed")
class TestProjectRows:
    @pytest.mark.parametrize(
        ("project", "schemas", "reads"),
        [
            pytest.param("sales", ["*"], ["sales"], id="whole-bound-project"),
            pytest.param("hr", ["staff"], ["hr"], id="one-schema"),
            pytest.param(
                "sales", [], ["sales"], id="bound-project-metadata-without-schemas"
            ),
        ],
    )
    async def test_projects_are_visible_only_within_the_token_project(
        self, console_api: Postgres, project: str, schemas: list[str], reads: list[str]
    ) -> None:
        await as_token(
            console_api, "dp_console", schemas, project=project, database_role=True
        )
        assert (
            await names(console_api, "SELECT name FROM config.projects ORDER BY name")
            == reads
        )

    @pytest.mark.parametrize(
        ("role", "project", "schemas", "state"),
        [
            pytest.param("dp_console", "new", ["*"], None, id="own-future-project"),
            pytest.param(
                "dp_console", "other", ["*"], INSUFFICIENT, id="another-project"
            ),
            pytest.param(
                "dp_api", "new", ["*"], INSUFFICIENT, id="no-create-permission"
            ),
            pytest.param("dp_admin", "new", [], None, id="administrator-in-project"),
            pytest.param(
                "dp_admin",
                "other",
                [],
                INSUFFICIENT,
                id="administrator-cannot-cross-project",
            ),
        ],
    )
    async def test_project_creation_cannot_escape_token_binding(
        self,
        console_api: Postgres,
        role: str,
        project: str,
        schemas: list[str],
        state: str | None,
    ) -> None:
        await as_token(console_api, role, schemas, project=project, database_role=True)
        assert await refusal(console_api, ADD_PROJECT, "new") == state

    async def test_schema_wildcard_does_not_create_another_project(
        self, console_api: Postgres
    ) -> None:
        await as_token(
            console_api, "dp_console", ["*"], project="sales", database_role=True
        )
        assert await refusal(console_api, ADD_PROJECT, "new") == INSUFFICIENT

    @pytest.mark.parametrize(
        ("role", "project", "deleted"),
        [
            pytest.param("dp_console", "empty", 1, id="own-project"),
            pytest.param("dp_console", "hr", 0, id="another-project"),
            pytest.param("dp_api", "empty", 0, id="no-delete-permission"),
            pytest.param("dp_admin", "hr", 0, id="admin-cannot-delete-another-project"),
        ],
    )
    async def test_project_deletion_stays_in_the_token_project(
        self, console_api: Postgres, role: str, project: str, deleted: int
    ) -> None:
        await as_token(console_api, role, ["*"], project=project, database_role=True)
        cursor = await console_api.connection.execute(
            b"DELETE FROM config.projects WHERE name = 'empty'"
        )
        assert cursor.rowcount == deleted


class TestDefaultProject:
    """No token deletes the project default, which the schemas of an old install belong to."""

    @pytest.mark.parametrize(
        ("project", "deleted"),
        [
            pytest.param("default", 0, id="default-stays"),
            pytest.param("empty", 1, id="another-empty-project-goes"),
        ],
    )
    async def test_a_global_token_deletes_no_default_project(
        self, console_api: Postgres, project: str, deleted: int
    ) -> None:
        """A row policy that hides the row removes nothing, also for the role with grant_all."""
        await add_projects(console_api, "empty")
        await as_token(console_api, "dp_admin", [], project=project, database_role=True)

        cursor = await console_api.connection.execute(
            b"DELETE FROM config.projects WHERE name = %s", (project,)
        )

        assert cursor.rowcount == deleted


class TestCatalog:
    """The view config.catalog gives every project, schema and table one ltree path."""

    async def test_the_catalog_lists_each_schema_and_each_table_once(
        self, console_api: Postgres
    ) -> None:
        """A schema is a row with no table, and a table is a row with its schema and its project."""
        await add_projects(console_api, "sales")
        await add_schemas(console_api, ("sales", "orders"), ("default", "sample"))
        await add_table(console_api, "p.d.items", "sales__orders")

        cursor = await console_api.connection.execute(
            b"SELECT path::text, project, schema_name, table_name, physical_schema "
            b"FROM config.catalog ORDER BY path"
        )

        assert await cursor.fetchall() == [
            ("default.sample", "default", "sample", None, "default__sample"),
            ("sales.orders", "sales", "orders", None, "sales__orders"),
            ("sales.orders.items", "sales", "orders", "items", "sales__orders"),
        ]

    async def test_a_name_that_ltree_refuses_gets_no_path_and_does_not_break_the_view(
        self, console_api: Postgres
    ) -> None:
        """A table name with a dollar sign can't be an ltree label, and the rest of the view still reads."""
        await add_schemas(console_api, ("default", "sample"))
        await add_table(console_api, "p.d.odd$name", "default__sample")

        cursor = await console_api.connection.execute(
            b"SELECT table_name, path IS NULL FROM config.catalog ORDER BY table_name NULLS FIRST"
        )

        assert await cursor.fetchall() == [(None, False), ("odd$name", True)]

    @pytest.mark.parametrize(
        ("role", "schemas", "project", "seen"),
        [
            pytest.param(
                "dp_console", ["orders"], "sales", ["sales__orders"], id="listed-schema"
            ),
            pytest.param("dp_console", ["*"], "hr", ["hr__staff"], id="bound-project"),
            pytest.param("dp_api", ["orders"], "sales", [], id="no-read-config"),
            pytest.param("dp_console", [], "sales", [], id="no-schema-grant"),
            pytest.param(
                "dp_admin", [], "sales", ["sales__orders"], id="admin-stays-in-project"
            ),
        ],
    )
    async def test_a_token_reads_the_catalog_rows_of_its_scope_only(
        self,
        console_api: Postgres,
        role: str,
        schemas: list[str],
        project: str,
        seen: list[str],
    ) -> None:
        """Catalog visibility combines schema grants with the token's fixed project."""
        await add_projects(console_api, "sales", "hr")
        await add_schemas(console_api, ("sales", "orders"), ("hr", "staff"))
        await as_token(console_api, role, schemas, project=project, database_role=True)
        cursor = await console_api.connection.execute(
            b"SELECT DISTINCT physical_schema FROM config.catalog ORDER BY 1"
        )
        assert [row[0] for row in await cursor.fetchall()] == seen


class TestResourceRPCs:
    """The resource RPCs validate commands and preserve scope and import isolation."""

    @pytest.mark.parametrize("preview", [True, False], ids=["preview", "apply"])
    async def test_import_reports_project_changes(
        self, console_api: Postgres, preview: bool
    ) -> None:
        """Preview and apply report the same change, but only apply stores the project and audit."""
        await as_token(
            console_api, "dp_admin", ["*"], project="fresh", database_role=True
        )
        audit_before = await scalar(console_api, "SELECT count(*) FROM config.audit")
        assert isinstance(audit_before, int)
        workflows_before = await scalar(console_api, "SELECT count(*) FROM syncs.runs")
        result = await scalar(
            console_api,
            "SELECT config.current(document => %s::jsonb, preview => %s)",
            json.dumps({"projects": {"fresh": {"schemas": {}}}}),
            preview,
        )
        assert result == {
            "preview": preview,
            "changes": [
                {
                    "object": "projects",
                    "schema_name": "",
                    "key": "fresh",
                    "action": "insert",
                }
            ],
        }
        assert await scalar(
            console_api, "SELECT count(*) FROM config.projects WHERE name = 'fresh'"
        ) == int(not preview)
        assert await scalar(
            console_api, "SELECT count(*) FROM config.audit"
        ) == audit_before + int(not preview)
        assert (
            await scalar(console_api, "SELECT count(*) FROM syncs.runs")
            == workflows_before
        )

    async def test_rules_use_table_for_reads_and_writes(
        self, console_api: Postgres
    ) -> None:
        """A single rules resource replaces and reads the groups with the same table field."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        await console_api.connection.execute(
            'SELECT config.rules("table" => %s, groups => %s)',
            ("p.d.orders", Jsonb([])),
        )
        rows = await (
            await console_api.connection.execute("SELECT * FROM config.rules()")
        ).fetchall()
        assert all(row[0] != "p.d.orders" for row in rows)
        cursor = await console_api.connection.execute(
            "SELECT * FROM config.rules() LIMIT 0"
        )
        columns = cursor.description
        assert columns is not None
        assert [column.name for column in columns] == ["table", "groups"]

    async def test_preview_reports_only_its_own_changes_during_another_commit(
        self, isolated_postgres: Postgres
    ) -> None:
        """An advisory-lock handshake lets another editor commit between preview start and its first insert."""
        async with (
            await AsyncConnection.connect(isolated_postgres.dsn) as editor,
            await AsyncConnection.connect(isolated_postgres.dsn) as preview,
        ):
            await editor.execute(
                SQL(
                    "SELECT rbac.apply({rules}::jsonb, {source_hash}, {anonymous_role})"
                )
                .format(
                    rules=Literal(json.dumps(RBAC.context())),
                    anonymous_role=Literal("anon"),
                    source_hash=Literal(SOURCE_HASH),
                )
                .as_string(None)
                .encode()
            )
            await editor.execute(
                "CREATE FUNCTION public.wait_for_editor() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN IF NEW.name = 'target' THEN PERFORM pg_advisory_xact_lock(841295); END IF; RETURN NEW; END $$"
            )
            await editor.execute(
                "CREATE TRIGGER wait_for_editor BEFORE INSERT ON config.projects FOR EACH ROW EXECUTE FUNCTION public.wait_for_editor()"
            )
            await editor.commit()
            await preview.execute(
                "SELECT set_config('app.claim_role', 'dp_admin', false); SELECT rbac.load()"
            )
            await editor.execute("SELECT pg_advisory_xact_lock(841295)")
            importing = asyncio.create_task(
                preview.execute(
                    'SELECT config.current(document => \'{"projects":{"target":{"schemas":{}}}}\'::jsonb, preview => true)'
                )
            )
            try:
                async with asyncio.timeout(10):
                    while True:
                        waiting = await (
                            await editor.execute(
                                "SELECT EXISTS (SELECT FROM pg_locks WHERE pid = %s AND locktype = 'advisory' AND NOT granted)",
                                (preview.info.backend_pid,),
                            )
                        ).fetchone()
                        if waiting == (True,):
                            break
                        await asyncio.sleep(0.01)
                await editor.execute(
                    "INSERT INTO config.projects (name) VALUES ('other')"
                )
                await editor.commit()
                cursor = await asyncio.wait_for(importing, 10)
                row = await cursor.fetchone()
                assert row == (
                    {
                        "preview": True,
                        "changes": [
                            {
                                "object": "projects",
                                "schema_name": "",
                                "key": "target",
                                "action": "insert",
                            }
                        ],
                    },
                )
                await preview.commit()
                assert await (
                    await editor.execute(
                        "SELECT name FROM config.projects WHERE name IN ('target', 'other')"
                    )
                ).fetchall() == [("other",)]
                assert await (
                    await editor.execute(
                        "SELECT key FROM config.audit WHERE object = 'projects'"
                    )
                ).fetchall() == [("other",)]
            finally:
                await editor.rollback()
                importing.cancel()
                await asyncio.gather(importing, return_exceptions=True)

    @pytest.mark.parametrize("name", ["config", "schemas"])
    async def test_import_cannot_create_a_reserved_project(
        self, console_api: Postgres, name: str
    ) -> None:
        """A valid project token cannot create a reserved project outside its scope."""
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        assert (
            await refusal(
                console_api,
                "SELECT config.current(document => %s)",
                Jsonb({"projects": {name: {"schemas": {}}}}),
            )
            == "42501"
        )

    async def test_the_schema_of_the_tooling_is_not_a_project_name_even_for_the_owner(
        self, console_api: Postgres
    ) -> None:
        """The CHECK of the table refuses the name, so a direct insert fails too."""
        assert (
            await refusal(
                console_api,
                "INSERT INTO config.projects (name) VALUES ('schemas')",
            )
            == "23514"
        )


class TestRangeGrants:
    """Typed grants compare values, not their text representations."""

    async def test_range_bounds_change_the_cache_identity(
        self, console_api: Postgres
    ) -> None:
        await add_schema(console_api, "default__range", claim="preferred_username")
        for subject, upper in [("alice", "5"), ("bob", "10")]:
            await console_api.connection.execute(
                "INSERT INTO access.policies (subject, scope, attribute, interval) VALUES (%s, '', 'account', %s)",
                (subject, Jsonb({"type": "number", "lower": "1", "upper": upper})),
            )
        scopes = await scalar(console_api, "SELECT schemas.scopes()")
        assert isinstance(scopes, dict)
        assert scopes["alice"] != scopes["bob"]
        await console_api.connection.execute(
            "UPDATE access.policies SET interval = %s WHERE subject = 'alice'",
            (Jsonb({"type": "number", "lower": "1", "upper": "5", "bounds": "[)"}),),
        )
        changed = await scalar(console_api, "SELECT schemas.scopes()")
        assert isinstance(changed, dict)
        assert scopes["alice"] != changed["alice"]


UNDEFINED_FUNCTION = "42883"


class TestSyncConfig:
    """config.current() writes the configuration as the sync.json that the worker reads."""

    async def test_writes_each_schema_with_its_claim_its_source_and_its_tables(
        self, console_api: Postgres
    ) -> None:
        """Leave out every value that the table does not set."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        assert await export(console_api) == exported()

    async def test_marks_an_encrypted_schema_and_keeps_the_connection(
        self, console_api: Postgres
    ) -> None:
        """Write the ducklake block only for an encrypted schema."""
        await console_api.connection.execute(
            "INSERT INTO config.schemas (name, connection, encrypted) VALUES "
            "('default__vault', 'test', TRUE)"
        )
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        document = await export(console_api)

        assert document == {
            "projects": {
                "default": {
                    "schemas": {
                        "vault": {
                            "connection": "test",
                            "ducklake": {"encrypted": True},
                            "tables": [],
                        }
                    }
                }
            }
        }

    async def test_shows_only_the_schemas_of_the_token(
        self, console_api: Postgres
    ) -> None:
        """Apply the row policies, so a token exports its part of the configuration."""
        await seed(console_api)
        await as_token(console_api, "dp_console", ["default__hr"], database_role=True)

        assert await export(console_api) == {
            "projects": {"default": {"schemas": {"hr": hr_schema()}}}
        }


class TestImportPreview:
    """The config resource previews an import without changing its state."""

    async def test_an_exported_document_is_all_unchanged(
        self, console_api: Postgres
    ) -> None:
        """Import what the console exports and find no change."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        document = await export(console_api)

        rows = await preview(console_api, document)

        assert len(rows) > 0
        assert {action for *_, action in rows} == {"unchanged"}

    @pytest.mark.parametrize(
        ("document", "expected"),
        [
            pytest.param(
                exported(ttl=120),
                [("tables", "default__sales", "p.d.orders", "update")],
                id="cache-ttl-changes",
            ),
            pytest.param(
                exported(hr_claim="other"),
                [("schemas", "default__hr", "default__hr", "update")],
                id="claim-changes",
            ),
            pytest.param(
                exported(rules=RULES[:1]),
                [("rls", "default__sales", "p.d.orders.cnpj", "delete")],
                id="rule-goes-away",
            ),
            pytest.param(
                exported(rules=[*RULES, {"column": "email", "attribute": "mail"}]),
                [("rls", "default__sales", "p.d.orders.email", "insert")],
                id="rule-comes",
            ),
            pytest.param(
                exported(rules=[{"column": "cpf", "attribute": "tax_id"}, RULES[1]]),
                [("rls", "default__sales", "p.d.orders.cpf", "update")],
                id="rule-changes-its-attribute",
            ),
            pytest.param(
                exported(
                    more={
                        "new": {
                            "connection": "test",
                            "claim": "cpf",
                            "tables": [{"name": "p.d.fresh", "strategy": "full"}],
                        }
                    }
                ),
                [
                    ("schemas", "default__new", "default__new", "insert"),
                    ("tables", "default__new", "p.d.fresh", "insert"),
                ],
                id="schema-and-table-come",
            ),
        ],
    )
    async def test_lists_each_change_of_the_document(
        self,
        console_api: Postgres,
        document: Document,
        expected: list[tuple[str, str, str, str]],
    ) -> None:
        """Name the object, the schema, the key and the action of every row that differs."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        assert await export(console_api) == exported()

        rows = await preview(console_api, document)

        assert [row for row in rows if row[3] != "unchanged"] == expected

    async def test_changes_nothing(self, console_api: Postgres) -> None:
        """Roll the import back, with its history rows."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        before = await export(console_api)
        history = await scalar(console_api, "SELECT count(*) FROM config.audit")

        await preview(console_api, exported(ttl=5))

        assert await export(console_api) == before
        assert await scalar(console_api, "SELECT count(*) FROM config.audit") == history

    @pytest.mark.parametrize("preview_mode", [True, False], ids=["preview", "apply"])
    async def test_needs_the_import_permission(
        self, console_api: Postgres, preview_mode: bool
    ) -> None:
        """Refuse a token without the import permission."""
        await seed(console_api)
        await as_token(console_api, "dp_api", ["*"], database_role=True)

        state = await refusal(
            console_api,
            "SELECT config.current(document => %s, preview => %s)",
            Jsonb({"projects": {"default": {"schemas": {}}}}),
            preview_mode,
        )

        assert state == INSUFFICIENT


class TestImportConfig:
    """The config resource imports a document within the rights of the token."""

    async def test_an_import_writes_what_the_preview_said(
        self, console_api: Postgres
    ) -> None:
        """Apply the changes of a document to the tables."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        document = exported(ttl=120, rules=[{"column": "email", "attribute": "mail"}])
        planned = await preview(console_api, document)

        await console_api.connection.execute(
            b"SELECT config.current(document => %s)", (Jsonb(document),)
        )

        assert (
            await scalar(
                console_api,
                "SELECT cache_ttl FROM config.tables WHERE name = 'p.d.orders'",
            )
            == 120
        )
        assert await scalar(
            console_api,
            "SELECT groups FROM config.rules() WHERE \"table\" = 'p.d.orders'",
        ) == [{"conditions": [{"column": "email", "attribute": "mail"}]}]
        assert [row for row in planned if row[3] != "unchanged"] == [
            ("rls", "default__sales", "p.d.orders.cnpj", "delete"),
            ("rls", "default__sales", "p.d.orders.cpf", "delete"),
            ("rls", "default__sales", "p.d.orders.email", "insert"),
            ("tables", "default__sales", "p.d.orders", "update"),
        ]

    async def test_importing_an_export_changes_no_value(
        self, console_api: Postgres
    ) -> None:
        """Make the export and the import the two halves of one round trip."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        before = await export(console_api)

        await console_api.connection.execute(
            b"SELECT config.current(document => %s)", (Jsonb(before),)
        )

        assert await export(console_api) == before

    async def test_a_document_never_deletes_a_schema_or_a_table(
        self, console_api: Postgres
    ) -> None:
        """Keep what the document does not name, and replace only the rules of the tables that it names."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        await console_api.connection.execute(
            b"SELECT config.current(document => %s)",
            (
                Jsonb(
                    {
                        "projects": {
                            "default": {
                                "schemas": {
                                    "sales": {
                                        "connection": "test",
                                        "claim": "cpf",
                                        "tables": [],
                                    }
                                }
                            }
                        }
                    }
                ),
            ),
        )

        assert await scalar(console_api, "SELECT count(*) FROM config.schemas") == 2
        assert await scalar(console_api, "SELECT count(*) FROM config.tables") == 3
        assert (
            await scalar(
                console_api,
                "SELECT count(*) FROM config.rules() AS r, jsonb_array_elements(r.groups)",
            )
            == 2
        )

    async def test_refuses_a_schema_outside_the_claim_of_the_token(
        self, console_api: Postgres
    ) -> None:
        """Let the row policies of the tables stop an import that reaches beyond the schemas of the token."""
        await seed(console_api)
        await as_token(
            console_api, "dp_console", ["default__sales"], database_role=True
        )

        state = await refusal(
            console_api,
            "SELECT config.current(document => %s)",
            Jsonb(
                {
                    "projects": {
                        "default": {
                            "schemas": {
                                "hr": {
                                    "connection": "test",
                                    "claim": "cpf",
                                    "tables": [],
                                }
                            }
                        }
                    }
                }
            ),
        )

        assert state == INSUFFICIENT

    async def test_refuses_a_rule_on_a_schema_with_no_claim(
        self, console_api: Postgres
    ) -> None:
        """Say why: the schema needs a claim before its tables can have row rules."""
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        document = {
            "projects": {
                "default": {
                    "schemas": {
                        "open": {
                            "connection": "test",
                            "tables": [
                                {
                                    "name": "p.d.t",
                                    "rls": [{"column": "cpf", "attribute": "cpf"}],
                                }
                            ],
                        }
                    }
                }
            }
        }

        state = await refusal(
            console_api, "SELECT config.current(document => %s)", Jsonb(document)
        )

        assert state == CHECK_VIOLATION


class TestRuleGroups:
    """A rule is a condition, or a group that holds conditions that all must match. No number is visible."""

    WAYS: ClassVar[list[JsonValue]] = [
        {
            "conditions": [
                {"column": "region_id", "attribute": "region"},
                {"column": "unit_id", "attribute": "unit"},
            ]
        },
        {"conditions": [{"column": "area", "attribute": "area"}]},
    ]

    async def replace(
        self, pg: Postgres, groups: list[JsonValue], table: str = "p.d.orders"
    ) -> None:
        """Replace the rules of a table, as the console and Terraform do."""
        await pg.connection.execute(
            b"SELECT rls.replace(%s, %s)", (table, Jsonb(groups))
        )

    async def test_writes_every_rule_as_a_list_of_conditions(
        self, console_api: Postgres
    ) -> None:
        """Keep the shape that the user sent, and leave out every number."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        await self.replace(console_api, self.WAYS)

        assert await export(console_api) == exported(rules=self.WAYS)

    async def test_a_flat_condition_is_stored_as_a_rule_of_one_condition(
        self, console_api: Postgres
    ) -> None:
        """Let the live configuration files keep the flat shape: it reads as one condition."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        await self.replace(console_api, [{"column": "area", "attribute": "area"}])

        assert await scalar(
            console_api,
            "SELECT groups FROM config.rules() WHERE \"table\" = 'p.d.orders'",
        ) == [{"conditions": [{"column": "area", "attribute": "area"}]}]

    async def test_an_export_with_rules_of_one_condition_holds_no_group(
        self, console_api: Postgres
    ) -> None:
        """Let a table with plain rules have the same document as before."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        document = await export(console_api)

        assert document == exported()
        assert '"all"' not in json.dumps(document)
        assert "rule_group" not in json.dumps(document)

    async def test_importing_an_export_with_a_way_changes_no_value(
        self, console_api: Postgres
    ) -> None:
        """Make the export and the import the two halves of one round trip, groups included."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        await self.replace(console_api, self.WAYS)
        before = await export(console_api)

        await console_api.connection.execute(
            b"SELECT config.current(document => %s)", (Jsonb(before),)
        )

        assert await export(console_api) == before

    async def test_the_same_ways_give_the_same_document_every_time(
        self, console_api: Postgres
    ) -> None:
        """Number the groups by position, so a second save changes nothing and no table rebuilds."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        await self.replace(console_api, self.WAYS)
        first = await export(console_api)
        await self.replace(console_api, self.WAYS)
        await self.replace(console_api, self.WAYS)

        assert await export(console_api) == first

    async def test_the_order_of_the_ways_is_part_of_the_document(
        self, console_api: Postgres
    ) -> None:
        """Keep the order, so a change of the order is a change that the sync sees."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        await self.replace(console_api, self.WAYS)
        straight = await export(console_api)
        await self.replace(console_api, list(reversed(self.WAYS)))

        assert await export(console_api) != straight

    async def test_replace_swaps_all_the_rules_of_one_table_at_once(
        self, console_api: Postgres
    ) -> None:
        """Delete the old rules and write the new ones in one call."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        await self.replace(console_api, [{"column": "email", "attribute": "mail"}])

        assert await scalar(
            console_api,
            "SELECT groups FROM config.rules() WHERE \"table\" = 'p.d.orders'",
        ) == [{"conditions": [{"column": "email", "attribute": "mail"}]}]

    @pytest.mark.parametrize(
        ("groups", "state"),
        [
            pytest.param(
                [{"conditions": [{"column": "", "attribute": "x"}]}],
                CHECK_VIOLATION,
                id="empty-column",
            ),
            pytest.param(
                [
                    {"conditions": [{"column": "a", "attribute": "x"}]},
                    {"conditions": [{"column": "a", "attribute": "x"}]},
                ],
                "23505",
                id="the-same-rule-twice",
            ),
            pytest.param([{"conditions": []}], "22023", id="a-rule-with-no-condition"),
            pytest.param([{"attribute": "x"}], "22023", id="a-rule-with-no-conditions"),
            pytest.param(
                [{"conditions": "nope"}], "22023", id="a-rule-that-is-not-a-list"
            ),
        ],
    )
    async def test_replace_keeps_the_old_rules_when_one_new_rule_is_wrong(
        self,
        console_api: Postgres,
        groups: list[dict[str, object]],
        state: str,
    ) -> None:
        """Roll the delete back, so a bad list never leaves a table with fewer rules."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        before = await scalar(
            console_api,
            "SELECT groups FROM config.rules() WHERE \"table\" = 'p.d.orders'",
        )

        found = await refusal(
            console_api,
            "SELECT rls.replace(%s, %s)",
            "p.d.orders",
            Jsonb(groups),
        )

        assert found == state
        assert (
            await scalar(
                console_api,
                "SELECT groups FROM config.rules() WHERE \"table\" = 'p.d.orders'",
            )
            == before
        )

    async def test_replace_needs_the_create_and_delete_permissions(
        self, console_api: Postgres
    ) -> None:
        """Refuse a token that may only read the configuration."""
        await seed(console_api)
        await as_token(console_api, "dp_policy", ["sales"], database_role=True)

        state = await refusal(
            console_api,
            "SELECT rls.replace(%s, %s)",
            "p.d.orders",
            Jsonb([]),
        )

        assert state == INSUFFICIENT

    async def test_replace_refuses_a_table_outside_the_claim_of_the_token(
        self, console_api: Postgres
    ) -> None:
        """Repeat the row policy of the table, because the function writes past it."""
        await seed(console_api)
        await as_token(console_api, "dp_console", ["hr"], database_role=True)

        state = await refusal(
            console_api,
            "SELECT rls.replace(%s, %s)",
            "p.d.orders",
            Jsonb([{"column": "a", "attribute": "x"}]),
        )

        assert state == INSUFFICIENT

    async def test_the_history_shows_a_way_with_no_number(
        self, console_api: Postgres
    ) -> None:
        """Record a rule of a group by its table and its column, and keep the number out of the rows."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        await self.replace(console_api, self.WAYS)

        rows = await scalar(
            console_api,
            "SELECT array_agg(new_row::text) FROM config.audit WHERE object = 'rls' AND action = 'insert'",
        )
        keys = await scalar(
            console_api,
            "SELECT array_agg(key) FROM config.audit WHERE object = 'rls'",
        )

        assert isinstance(rows, list)
        assert isinstance(keys, list)
        assert len(rows) > 0
        assert all(
            isinstance(row, str) and "rule_group" not in row and "sort_order" not in row
            for row in rows
        )
        assert "p.d.orders.region_id" in keys


class TestRulesAreReachedOnlyThroughFunctions:
    """The group number is internal. The token role reads and writes the rules through functions, never through the table."""

    async def test_the_token_role_cannot_read_the_table_of_rules(
        self, console_api: Postgres
    ) -> None:
        """A flat read would show the conditions of a group as alternatives."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        state = await refusal(console_api, "SELECT * FROM config.rls")

        assert state == INSUFFICIENT

    async def test_the_token_role_cannot_write_the_table_of_rules(
        self, console_api: Postgres
    ) -> None:
        """Only rls.replace writes the rules, so a caller never passes a number."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        state = await refusal(
            console_api,
            "INSERT INTO config.rls (table_name, column_name, attribute) VALUES ('p.d.orders', 'a', 'x')",
        )

        assert state == INSUFFICIENT

    @pytest.mark.parametrize(
        "call",
        [
            pytest.param(
                "SELECT config.write('p.d.orders', '[]'::jsonb)",
                id="write-in-the-exposed-schema",
            ),
            pytest.param(
                "SELECT * FROM config.groups()", id="groups-in-the-exposed-schema"
            ),
        ],
    )
    async def test_the_helpers_are_not_in_the_schema_that_the_api_exposes(
        self, console_api: Postgres, call: str
    ) -> None:
        """PostgREST serves the schema config, so a helper there is a route that skips the checks."""
        await seed(console_api)
        await as_token(console_api, "dp_console", ["*"], database_role=True)

        state = await refusal(console_api, call)

        assert state == UNDEFINED_FUNCTION

    @pytest.mark.parametrize(
        "call",
        [
            pytest.param("SELECT rls.write('p.d.orders', '[]'::jsonb)", id="write"),
            pytest.param("SELECT * FROM rls.groups()", id="groups"),
        ],
    )
    async def test_the_public_has_no_right_on_the_helpers(
        self, console_api: Postgres, call: str
    ) -> None:
        """Only the functions that check the token may call the helpers, so a role outside them is refused."""
        await seed(console_api)
        await console_api.connection.execute(
            "CREATE ROLE stranger NOLOGIN; GRANT USAGE ON SCHEMA rls TO stranger; SET LOCAL ROLE stranger"
        )

        state = await refusal(console_api, call)

        assert state == INSUFFICIENT

    async def test_a_token_without_the_write_permissions_changes_no_rule(
        self, console_api: Postgres
    ) -> None:
        """rls.replace is the only way to write, and it refuses a token without create and delete."""
        await seed(console_api)
        await as_token(console_api, "dp_api", ["*"], database_role=True)

        state = await refusal(
            console_api,
            "SELECT rls.replace('p.d.orders', '[]'::jsonb)",
        )

        assert state == INSUFFICIENT

    async def test_the_owner_without_a_claim_reads_every_rule_in_sync_config(
        self, console_api: Postgres
    ) -> None:
        """The sync worker and the helm jobs read the configuration with no token, so they must still see the rules."""
        await seed(console_api)

        document = await export(console_api)

        projects = document["projects"]
        assert isinstance(projects, dict)
        project = projects["default"]
        assert isinstance(project, dict)
        schemas = project["schemas"]
        assert isinstance(schemas, dict)
        sales = schemas["sales"]
        assert isinstance(sales, dict)
        tables = sales["tables"]
        assert isinstance(tables, list)
        orders = next(
            table
            for table in tables
            if isinstance(table, dict) and table["name"] == "p.d.orders"
        )
        assert isinstance(orders, dict)
        assert orders["rls"] == [
            {"conditions": [{"column": "cpf", "attribute": "cpf"}]},
            {"conditions": [{"column": "cnpj", "attribute": "cnpj"}]},
        ]

    async def test_rules_gives_the_groups_of_a_table_with_no_number(
        self, console_api: Postgres
    ) -> None:
        """Read the rules as the console and Terraform do, and find no group key."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        await console_api.connection.execute(
            b"SELECT rls.replace(%s, %s)",
            (
                "p.d.orders",
                Jsonb(
                    [
                        {"conditions": [{"column": "area", "attribute": "area"}]},
                        {
                            "conditions": [
                                {"column": "region_id", "attribute": "region"},
                                {"column": "unit_id", "attribute": "unit"},
                            ]
                        },
                    ]
                ),
            ),
        )

        document = await scalar(
            console_api,
            'SELECT jsonb_agg(to_jsonb(r) ORDER BY "table") FROM config.rules() AS r WHERE "table" = \'p.d.orders\'',
        )

        assert document == [
            {
                "table": "p.d.orders",
                "groups": [
                    {"conditions": [{"column": "area", "attribute": "area"}]},
                    {
                        "conditions": [
                            {"column": "region_id", "attribute": "region"},
                            {"column": "unit_id", "attribute": "unit"},
                        ]
                    },
                ],
            }
        ]
        assert "rule_group" not in json.dumps(document)

    async def test_rules_shows_a_token_only_the_tables_of_its_schemas(
        self, console_api: Postgres
    ) -> None:
        """Repeat the row policy of the table, because the function reads past it."""
        await seed(console_api)
        await as_token(console_api, "dp_console", ["hr"], database_role=True)

        tables = await scalar(
            console_api, 'SELECT array_agg("table") FROM config.rules()'
        )

        assert tables in (None, [])

    async def test_rules_needs_the_permission_to_read_the_configuration(
        self, console_api: Postgres
    ) -> None:
        """A token that may not read the configuration gets nothing."""
        await seed(console_api)
        await as_token(console_api, "dp_api", ["sales"], database_role=True)

        state = await refusal(console_api, "SELECT * FROM config.rules()")

        assert state == INSUFFICIENT


class TestClaimChecksReadTheRulesPastTheRoleOfTheTokens:
    """The triggers that guard a claim read config.rls, which the role of the tokens cannot read."""

    async def test_a_token_changes_the_settings_of_a_schema_that_has_rules(
        self, console_api: Postgres
    ) -> None:
        """Mark a schema as encrypted. The trigger keep_claim reads the rules, and it must not need a right on the table."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        await console_api.connection.execute(
            b"UPDATE config.schemas SET encrypted = TRUE WHERE name = 'default__sales'"
        )

        assert (
            await scalar(
                console_api,
                "SELECT encrypted FROM config.schemas WHERE name = 'default__sales'",
            )
            is True
        )

    async def test_a_token_cannot_clear_the_claim_of_a_schema_that_has_rules(
        self, console_api: Postgres
    ) -> None:
        """Keep the old guard: a schema with a rule keeps its claim, with the reason in the message."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        state = await refusal(
            console_api,
            "UPDATE config.schemas SET claim = NULL WHERE name = 'default__sales'",
        )

        assert state == CHECK_VIOLATION

    async def test_a_token_adds_a_rule_to_a_table_of_a_schema_with_a_claim(
        self, console_api: Postgres
    ) -> None:
        """The trigger require_claim reads the schema and the table, and the new write path runs it too."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        await console_api.connection.execute(
            b"SELECT rls.replace(%s, %s)",
            ("p.d.staff", Jsonb([{"column": "cpf", "attribute": "cpf"}])),
        )

        assert await scalar(
            console_api,
            "SELECT groups FROM config.rules() WHERE \"table\" = 'p.d.staff'",
        ) == [{"conditions": [{"column": "cpf", "attribute": "cpf"}]}]

    async def test_a_rule_on_a_schema_with_no_claim_is_refused(
        self, console_api: Postgres
    ) -> None:
        """Say why: the schema needs a claim before its tables can have rules."""
        await seed(console_api)
        await add_schema(console_api, "default__open")
        await add_table(console_api, "p.d.open", "default__open")
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        state = await refusal(
            console_api,
            "SELECT rls.replace(%s, %s)",
            "p.d.open",
            Jsonb([{"column": "cpf", "attribute": "cpf"}]),
        )

        assert state == CHECK_VIOLATION


class TestProjectDocument:
    """Configuration documents group schemas by project."""

    async def test_the_projects_form_adds_the_projects_and_names_the_schemas_by_project(
        self, console_api: Postgres
    ) -> None:
        """Make `sales/orders` the schema `sales__orders`, and keep its table under that name."""
        await as_token(
            console_api, "dp_admin", ["*"], project="sales", database_role=True
        )

        await console_api.connection.execute(
            b"SELECT config.current(document => %s)",
            (Jsonb(projects_document(("sales", "orders"))),),
        )

        cursor = await console_api.connection.execute(
            b"SELECT project, short_name, name FROM config.schemas"
        )
        assert await cursor.fetchall() == [("sales", "orders", "sales__orders")]
        assert (
            await scalar(console_api, "SELECT schema FROM config.tables")
            == "sales__orders"
        )
        assert [
            row[0]
            for row in await (
                await console_api.connection.execute(
                    b"SELECT name FROM config.projects ORDER BY name"
                )
            ).fetchall()
        ] == ["sales"]

    @pytest.mark.parametrize(
        "document",
        [
            pytest.param({"schemas": {}}, id="flat-document"),
            pytest.param({"projects": {}, "schemas": {}}, id="mixed-document"),
        ],
    )
    async def test_requires_a_project_document(
        self, console_api: Postgres, document: dict[str, JsonValue]
    ) -> None:
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        assert (
            await refusal(
                console_api, "SELECT config.current(document => %s)", Jsonb(document)
            )
            == "22023"
        )

    async def test_the_export_by_project_imports_without_a_change(
        self, console_api: Postgres
    ) -> None:
        """Make `export_config` and `import_config` the two halves of one round trip, empty projects too."""
        await as_token(
            console_api, "dp_admin", ["*"], project="sales", database_role=True
        )
        await console_api.connection.execute(
            b"SELECT config.current(document => %s)",
            (Jsonb(projects_document(("sales", "orders"), ("sales", "crm"))),),
        )

        document = await export(console_api)
        rows = await preview(console_api, document)

        assert set(document) == {"projects"}
        assert document["projects"] == {
            "sales": {
                "schemas": {
                    "crm": member("sales", "crm"),
                    "orders": member("sales", "orders"),
                }
            },
        }
        assert {action for *_, action in rows} == {"unchanged"}

    async def test_the_project_export_loads_into_the_sync(
        self, console_api: Postgres
    ) -> None:
        """The worker reads the same project-grouped document that the console exports."""
        await as_token(
            console_api, "dp_admin", ["*"], project="sales", database_role=True
        )
        await console_api.connection.execute(
            b"SELECT config.current(document => %s)",
            (Jsonb(projects_document(("sales", "orders"))),),
        )

        schemas = SyncConfig.model_validate(await export(console_api)).schemas
        assert set(schemas) == {"sales__orders"}

    @pytest.mark.parametrize(
        ("project", "state"),
        [
            pytest.param("sales", None, id="a-schema-of-a-project-of-the-claim"),
            pytest.param("hr", INSUFFICIENT, id="a-schema-of-another-project"),
        ],
    )
    async def test_a_project_token_imports_a_schema_that_did_not_exist(
        self, console_api: Postgres, project: str, state: str | None
    ) -> None:
        """Let the row policies of the tables decide, with the project of the new schema and of its tables."""
        await console_api.connection.execute(
            b"INSERT INTO config.projects (name) VALUES ('sales'), ('hr')"
        )
        await as_token(
            console_api, "dp_console", ["ledger"], project="sales", database_role=True
        )

        assert (
            await refusal(
                console_api,
                "SELECT config.current(document => %s)",
                Jsonb(
                    {
                        "projects": {
                            project: {
                                "schemas": {
                                    "ledger": {
                                        "connection": "test",
                                        "claim": "cpf",
                                        "tables": [{"name": "p.d.ledger"}],
                                    }
                                }
                            }
                        }
                    }
                ),
            )
            == state
        )


class TestConfigHistory:
    """A change to the configuration writes a row that says who changed what."""

    async def test_records_an_insert_an_update_and_a_delete_with_the_user_name(
        self, console_api: Postgres
    ) -> None:
        """Keep the old and the new row of a change."""
        await as_token(console_api, "dp_admin", ["*"], user="lia", database_role=True)

        await console_api.connection.execute(
            "INSERT INTO config.schemas (connection, name, claim) VALUES ('test', 'default__sales', 'cpf')"
        )
        await console_api.connection.execute(
            "UPDATE config.schemas SET claim = 'tax' WHERE name = 'default__sales'"
        )
        await console_api.connection.execute(
            "DELETE FROM config.schemas WHERE name = 'default__sales'"
        )

        cursor = await console_api.connection.execute(
            b"SELECT action, object, key, changed_by, old_row ->> 'claim', new_row ->> 'claim' "
            b"FROM config.audit ORDER BY id"
        )
        assert await cursor.fetchall() == [
            ("insert", "schemas", "default__sales", "lia", None, "cpf"),
            ("update", "schemas", "default__sales", "lia", "cpf", "tax"),
            ("delete", "schemas", "default__sales", "lia", "tax", None),
        ]

    async def test_names_a_rule_by_its_table_and_its_column(
        self, console_api: Postgres
    ) -> None:
        """Give the key of a row rule as table.column, in the schema of the table."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        cursor = await console_api.connection.execute(
            b"SELECT schema_name, key FROM config.audit WHERE object = 'rls' ORDER BY key"
        )

        assert await cursor.fetchall() == [
            ("default__sales", "p.d.orders.cnpj"),
            ("default__sales", "p.d.orders.cpf"),
        ]

    async def test_shows_a_token_the_history_of_its_own_schemas(
        self, console_api: Postgres
    ) -> None:
        """Hide the changes of a schema that the token does not reach."""
        await seed(console_api)
        await as_token(console_api, "dp_console", ["default__hr"], database_role=True)

        cursor = await console_api.connection.execute(
            b"SELECT DISTINCT schema_name FROM config.audit"
        )

        assert await cursor.fetchall() == [("default__hr",)]

    async def test_a_token_that_may_not_read_the_configuration_sees_no_history(
        self, console_api: Postgres
    ) -> None:
        """Apply the permission and not only the schema."""
        await seed(console_api)
        await as_token(console_api, "dp_api", ["*"], database_role=True)

        assert await scalar(console_api, "SELECT count(*) FROM config.audit") == 0


class TestProxyConfig:
    """config.current(query => '{\"view\":\"proxy\"}'::jsonb) is the one document that the proxy reads."""

    async def test_lists_each_table_with_its_ttl_and_the_revision_of_the_rules(
        self, console_api: Postgres
    ) -> None:
        """Leave out the values that the proxy does not read, and the TTL of a table that has none."""
        await seed(console_api)
        revision = await scalar(console_api, "SELECT value FROM rbac.revision")

        config = await scalar(
            console_api, 'SELECT config.current(query => \'{"view":"proxy"}\'::jsonb)'
        )

        assert config == {
            "revision": revision,
            "schemas": {
                "default__hr": {"tables": [{"name": "p.d.staff"}]},
                "default__sales": {
                    "tables": [
                        {"name": "p.d.events"},
                        {"name": "p.d.orders", "cache_ttl": 60},
                    ],
                },
            },
        }

    async def test_is_the_document_that_the_proxy_reads(
        self, console_api: Postgres
    ) -> None:
        """Match the golden file that the specs of the proxy check against its schema."""
        await seed(console_api)
        await console_api.connection.execute("UPDATE rbac.revision SET value = 7")

        config = await scalar(
            console_api, 'SELECT config.current(query => \'{"view":"proxy"}\'::jsonb)'
        )

        assert config == json.loads(PROXY_CONSOLE_CONFIG.read_text())

    async def test_is_the_same_for_every_token(self, console_api: Postgres) -> None:
        """Give the proxy every schema, whatever the claim of the token that the call carries."""
        await seed(console_api)
        await as_token(console_api, "dp_api", ["default__hr"], database_role=True)

        config = await scalar(
            console_api, 'SELECT config.current(query => \'{"view":"proxy"}\'::jsonb)'
        )

        assert isinstance(config, dict)
        assert sorted(config["schemas"]) == ["default__hr", "default__sales"]

    async def test_lists_a_schema_with_no_table_as_an_empty_list(
        self, console_api: Postgres
    ) -> None:
        """Say that the schema exists, so the proxy keeps its cache rules."""
        await add_schema(console_api, "default__sales", claim="cpf")

        config = await scalar(
            console_api, 'SELECT config.current(query => \'{"view":"proxy"}\'::jsonb)'
        )

        assert isinstance(config, dict)
        assert (
            json.dumps(config["schemas"], sort_keys=True)
            == '{"default__sales": {"tables": []}}'
        )


class TestProxyScopes:
    """schemas.scopes() names the grants of each subject, so the proxy shares its cache between equal grants."""

    async def test_subjects_with_the_same_grants_get_the_same_scope(
        self, console_api: Postgres
    ) -> None:
        """Compare the grants as a set: their order and their subject do not matter."""
        await add_policy_schema(
            console_api,
            "default__sales",
            {
                "alice": [("cras", "1"), ("cras", "2")],
                "bob": [("cras", "2"), ("cras", "1")],
                "carol": [("cras", "1")],
                "dave": [("*", "*")],
                "erin": [("*", "*")],
            },
            "preferred_username",
        )

        config = await scalar(
            console_api, 'SELECT config.current(query => \'{"view":"proxy"}\'::jsonb)'
        )

        assert isinstance(config, dict)
        scopes = config["scopes"]
        assert isinstance(scopes, dict)
        assert scopes["alice"] == scopes["bob"]
        assert scopes["dave"] == scopes["erin"]
        assert len({scopes["alice"], scopes["carol"], scopes["dave"]}) == 3
        assert all(len(str(scope)) == 64 for scope in scopes.values())

    async def test_the_grants_of_every_schema_count(
        self, console_api: Postgres
    ) -> None:
        """Give another scope to a subject that has the same grants in one schema and more in another."""
        await add_policy_schema(
            console_api,
            "default__sales",
            {"alice": [("cras", "1")], "bob": [("cras", "1")]},
            "preferred_username",
        )
        await add_policy_schema(
            console_api, "default__hr", {"bob": [("cras", "1")]}, "preferred_username"
        )

        config = await scalar(
            console_api, 'SELECT config.current(query => \'{"view":"proxy"}\'::jsonb)'
        )

        assert isinstance(config, dict)
        scopes = config["scopes"]
        assert isinstance(scopes, dict)
        assert scopes["alice"] != scopes["bob"]

    async def test_the_scope_changes_with_a_grant(self, console_api: Postgres) -> None:
        """Move the scope of a subject when it gets one more grant."""
        await add_policy_schema(
            console_api,
            "default__sales",
            {"alice": [("cras", "1")]},
            "preferred_username",
        )
        before = await scalar(console_api, "SELECT schemas.scopes() -> 'alice'")

        await console_api.connection.execute(
            "INSERT INTO access.policies VALUES ('alice', 'default.sales', 'cras', '2')"
        )

        assert await scalar(console_api, "SELECT schemas.scopes() -> 'alice'") != before

    async def test_no_scope_when_a_schema_uses_another_claim(
        self, console_api: Postgres
    ) -> None:
        """The proxy keys the cache by the user name, so a schema with another claim must not share entries."""
        await add_policy_schema(
            console_api,
            "default__sales",
            {"alice": [("cras", "1")]},
            "preferred_username",
        )
        await add_policy_schema(
            console_api, "default__hr", {"alice": [("cras", "1")]}, "cpf"
        )

        config = await scalar(
            console_api, 'SELECT config.current(query => \'{"view":"proxy"}\'::jsonb)'
        )

        assert isinstance(config, dict)
        assert "scopes" not in config

    async def test_no_scope_for_a_schema_without_a_grant(
        self, console_api: Postgres
    ) -> None:
        """Leave the key out when no subject has a grant yet."""
        await add_schema(
            console_api, "default__sales", claim="preferred_username", provisioned=False
        )

        config = await scalar(
            console_api, 'SELECT config.current(query => \'{"view":"proxy"}\'::jsonb)'
        )

        assert isinstance(config, dict)
        assert "scopes" not in config


class TestWorkerContract:
    """The sync worker reads the configuration that the console tables describe, through its own model."""

    async def test_the_document_of_the_console_is_a_valid_sync_config(
        self, console_api: Postgres
    ) -> None:
        """Parse what read_sync_config returns, with every table of every schema."""
        await seed(console_api)

        config = SyncConfig.model_validate_json(
            await read_sync_config(console_api.backend)
        )

        assert {
            name: sorted(table.name for table in schema.tables)
            for name, schema in config.schemas.items()
        } == {
            "default__hr": ["p.d.staff"],
            "default__sales": ["p.d.events", "p.d.orders"],
        }

    async def test_a_partitioned_table_keeps_its_settings_through_the_database(
        self, console_api: Postgres
    ) -> None:
        """Preserve partition settings and the read backend list through the database."""
        await seed(console_api)

        config = SyncConfig.model_validate_json(
            await read_sync_config(console_api.backend)
        )

        [events] = [
            t for t in config.schemas["default__sales"].tables if t.name == "p.d.events"
        ]
        assert isinstance(events, PartitionedTable)
        assert (events.n, events.ducklake.sort) == (4, ["dt", "id"])
        assert [entry.model_dump(exclude_none=True) for entry in events.backends] == [
            {"backend": "duckdb", "source": "ducklake"},
            {"backend": "duckdb", "source": "test"},
        ]
        partitioning = events.ducklake.partitioning
        assert partitioning is not None
        assert [partition.column for partition in partitioning] == ["dt"]


BLOCKED_SECONDS = 0.5


ADD_RULE = "INSERT INTO config.rls (table_name, column_name, attribute) VALUES ('p.d.t', 'id', 'cpf')"


CLEAR_CLAIM = "UPDATE config.schemas SET claim = NULL WHERE name = 'default__s'"


class TestClaimChecksUnderConcurrency:
    """A schema with a row rule keeps its claim, also when two editors act together."""

    async def test_a_claim_cleared_while_a_rule_is_added_waits_and_is_refused(
        self, claim_database: tuple[AsyncConnection, AsyncConnection]
    ) -> None:
        """Both checks read what the other has not committed, so without a lock both pass and the schema ends with a rule and no claim."""
        first, second = claim_database

        async with first.transaction():
            await first.execute(ADD_RULE)
            clearing = asyncio.create_task(second.execute(CLEAR_CLAIM))
            done, _ = await asyncio.wait({clearing}, timeout=BLOCKED_SECONDS)
            assert len(done) == 0, "The change did not wait for the open transaction"

        with pytest.raises(psycopg.errors.CheckViolation, match="needs a claim"):
            await clearing

    async def test_a_rule_added_while_a_claim_is_cleared_waits_and_is_refused(
        self, claim_database: tuple[AsyncConnection, AsyncConnection]
    ) -> None:
        """The same race in the other order: the rule must see the cleared claim."""
        first, second = claim_database

        async with first.transaction():
            await first.execute(CLEAR_CLAIM)
            adding = asyncio.create_task(second.execute(ADD_RULE))
            done, _ = await asyncio.wait({adding}, timeout=BLOCKED_SECONDS)
            assert len(done) == 0, "The change did not wait for the open transaction"

        with pytest.raises(psycopg.errors.CheckViolation, match="has no claim"):
            await adding


class TestConfigEndpoint:
    """One RPC serves scoped exports, restricted proxy settings and transactional imports."""

    async def test_full_export_includes_empty_projects(
        self, console_api: Postgres
    ) -> None:
        """The default document keeps projects even when they have no schemas."""
        await console_api.connection.execute(
            "INSERT INTO config.projects (name) VALUES ('empty')"
        )
        await as_token(
            console_api, "dp_admin", ["*"], project="empty", database_role=True
        )
        document = await scalar(console_api, "SELECT config.current()")
        assert document == {"projects": {"empty": {"schemas": {}}}}

    async def test_full_export_and_filters_keep_the_token_scope(
        self, console_api: Postgres
    ) -> None:
        """A query narrows the visible schemas and never widens the token claim."""
        await seed(console_api)
        await as_token(console_api, "dp_console", ["default__hr"], database_role=True)
        document = await scalar(
            console_api,
            "SELECT config.current(query => %s)",
            json.dumps({"project": "default", "schema": "hr"}),
        )
        assert document == {"projects": {"default": {"schemas": {"hr": hr_schema()}}}}
        assert await scalar(
            console_api,
            "SELECT config.current(query => %s)",
            json.dumps({"schema": "sales"}),
        ) == {"projects": {}}

    async def test_anonymous_requests_need_the_explicit_proxy_view(
        self, console_api: Postgres
    ) -> None:
        """Anonymous access returns no source settings, rules or full export."""
        await add_schema(console_api, "default__sales", claim="cpf")
        await console_api.connection.execute("SET LOCAL ROLE anon")
        assert await refusal(console_api, "SELECT config.current()") == "42501"
        assert (
            await refusal(
                console_api,
                "SELECT config.current(query => %s)",
                Jsonb({"view": "full"}),
            )
            == "42501"
        )
        document = await scalar(
            console_api,
            "SELECT config.current(query => %s)",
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
                console_api, "SELECT config.current(query => %s)", Jsonb(query)
            )
            == "22023"
        )

    async def test_import_and_export_round_trip(self, console_api: Postgres) -> None:
        """An empty project survives a JSON import and export."""
        await as_token(
            console_api, "dp_admin", ["*"], project="empty", database_role=True
        )
        document: Document = {"projects": {"empty": {"schemas": {}}}}
        await console_api.connection.execute(
            "SELECT config.current(document => %s)", (Jsonb(document),)
        )
        result = await scalar(console_api, "SELECT config.current()")
        assert result == {"projects": {"empty": {"schemas": {}}}}

    async def test_import_refuses_queries_and_proxy_metadata(
        self, console_api: Postgres
    ) -> None:
        """Only configuration enters the import path, never client-provided cache metadata."""
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        assert (
            await refusal(
                console_api,
                "SELECT config.current(document => %s, query => %s)",
                json.dumps({"projects": {}}),
                json.dumps({"view": "proxy"}),
            )
            == "42883"
        )
        assert (
            await refusal(
                console_api,
                "SELECT config.current(document => %s)",
                Jsonb({"revision": 99, "schemas": {}}),
            )
            == "22023"
        )


class TestSchemasSchema:
    """The schema schemas holds the whole-document tooling. No role reaches it without a token or a grant."""

    async def test_export_gives_a_token_only_the_rows_that_it_reads(
        self, console_api: Postgres
    ) -> None:
        """schemas.export reads the tables of config, so their row policies limit what a token sees."""
        await seed(console_api)
        await as_token(console_api, "dp_console", ["default__hr"], database_role=True)

        document = await scalar(console_api, "SELECT schemas.export()")

        assert document == {"projects": {"default": {"schemas": {"hr": hr_schema()}}}}

    async def test_export_keeps_each_schema_under_its_own_project(
        self, console_api: Postgres
    ) -> None:
        """Two projects with schemas each get only their own. A join that ignores the project would mix them."""
        await console_api.connection.execute(
            "INSERT INTO config.projects (name) VALUES ('alpha'), ('beta')"
        )
        await add_schema(console_api, "alpha__one", claim="cpf")
        await add_schema(console_api, "beta__two", claim="cpf")

        document = await scalar(console_api, "SELECT schemas.export()")

        assert isinstance(document, dict)
        projects = document["projects"]
        assert list(projects["alpha"]["schemas"]) == ["one"]
        assert list(projects["beta"]["schemas"]) == ["two"]

    async def test_export_gives_a_role_without_a_token_nothing(
        self, console_api: Postgres
    ) -> None:
        """A request role with no claim reads no row of config, so the document has no project."""
        await seed(console_api)
        await console_api.connection.execute("SET LOCAL ROLE dp_api")

        document = await scalar(console_api, "SELECT schemas.export()")

        assert document == {"projects": {}}

    @pytest.mark.parametrize(
        ("role", "can"),
        [
            pytest.param(
                "dp_api",
                {"export": True, "import": True, "parse": True, "rename": False},
                id="request-role",
            ),
            pytest.param(
                "anon",
                {"export": False, "import": False, "parse": False, "rename": False},
                id="anonymous",
            ),
        ],
    )
    async def test_the_grants_of_the_functions(
        self, console_api: Postgres, role: str, can: dict[str, bool]
    ) -> None:
        """The request role runs the three functions that config.current calls. Nobody else runs any. Only the owner runs rename."""
        signatures = {
            "export": "schemas.export()",
            "import": "schemas.import(jsonb)",
            "parse": "schemas.parse(jsonb)",
            "rename": "schemas.rename(boolean)",
        }
        granted = {
            name: await scalar(
                console_api,
                "SELECT has_function_privilege(%s, %s::regprocedure, 'EXECUTE')",
                role,
                signature,
            )
            for name, signature in signatures.items()
        }

        assert granted == can

    async def test_the_public_has_no_right_on_any_function(
        self, console_api: Postgres
    ) -> None:
        """A function with the default grant is open to PUBLIC. Each one must close that."""
        rows = await (
            await console_api.connection.execute(
                "SELECT p.proname FROM pg_proc p WHERE p.pronamespace = 'schemas'::regnamespace "
                "AND (p.proacl IS NULL OR EXISTS (SELECT FROM aclexplode(p.proacl) a WHERE a.grantee = 0)) "
                "ORDER BY 1"
            )
        ).fetchall()

        assert rows == []

    async def test_rename_follows_the_schema_in_the_scope_and_the_error_log(
        self, console_api: Postgres
    ) -> None:
        """The tables that the engine writes keep the name of the schema that they record, so a rename updates them."""
        await console_api.connection.execute(
            "INSERT INTO config.projects (name) VALUES ('acme')"
        )
        await console_api.connection.execute(
            "INSERT INTO config.schemas (connection, project, short_name, claim) VALUES ('test', 'acme', 'sales', 'cpf')"
        )
        await console_api.connection.execute("SELECT schemas.rename(false)")
        await console_api.connection.execute(
            "INSERT INTO syncs.scope (workflow_id, run_id, schema_name) VALUES ('w-rename', 'r-rename', 'acme_sales')"
        )
        await console_api.connection.execute(
            "INSERT INTO syncs.error_log (reason, fields) VALUES ('rename_probe', "
            '\'{"schema": "acme_sales", "table": "acme_sales.p.d.t"}\')'
        )

        await console_api.connection.execute("SELECT schemas.rename(true)")

        scope = await scalar(
            console_api,
            "SELECT schema_name FROM syncs.scope WHERE workflow_id = 'w-rename'",
        )
        error = await (
            await console_api.connection.execute(
                "SELECT fields ->> 'schema', fields ->> 'table' FROM syncs.error_log WHERE reason = 'rename_probe'"
            )
        ).fetchone()
        assert scope == "acme__sales"
        assert error == ("acme__sales", "acme__sales.p.d.t")
        triggers = await (
            await console_api.connection.execute(
                "SELECT tgname, tgenabled FROM pg_trigger WHERE tgrelid IN ('config.audit'::regclass, "
                "'config.schemas'::regclass, 'config.tables'::regclass) AND tgname IN ('keep_history', 'record_change', 'stamp') "
                "ORDER BY tgrelid::regclass::text, 1"
            )
        ).fetchall()
        assert {row[1] for row in triggers} == {"O"}
        assert ("keep_history", "O") in triggers

    async def test_a_role_without_a_grant_cannot_call_a_function(
        self, console_api: Postgres
    ) -> None:
        """A new role has USAGE on the schema here and still runs none of the four functions."""
        await console_api.connection.execute(
            "CREATE ROLE stranger NOLOGIN; GRANT USAGE ON SCHEMA schemas TO stranger"
        )
        for call in [
            "SELECT schemas.export()",
            "SELECT schemas.import('{}'::jsonb)",
            "SELECT * FROM schemas.parse('{}'::jsonb)",
            "SELECT schemas.rename(true)",
        ]:
            await console_api.connection.execute("SET LOCAL ROLE stranger")
            assert await refusal(console_api, call) == INSUFFICIENT, call
            await console_api.connection.execute("RESET ROLE")

    async def test_import_refuses_a_token_without_the_permission(
        self, console_api: Postgres
    ) -> None:
        """schemas.import checks import_config itself, so a direct call needs the permission too."""
        await as_token(console_api, "dp_api", ["*"], database_role=True)

        assert (
            await refusal(console_api, "SELECT schemas.import('{}'::jsonb)")
            == INSUFFICIENT
        )

    async def test_the_functions_of_the_schema_are_the_known_ones(
        self, console_api: Postgres
    ) -> None:
        """A new function in schemas needs a decision about its grant, so the list is closed."""
        rows = await (
            await console_api.connection.execute(
                "SELECT array_agg(p.proname ORDER BY p.proname) FROM pg_proc p "
                "WHERE p.pronamespace = 'schemas'::regnamespace"
            )
        ).fetchone()

        assert rows == (
            [
                "add",
                "catalog_path",
                "cleanup",
                "export",
                "import",
                "parse",
                "plan",
                "proxy",
                "remove",
                "rename",
                "scopes",
            ],
        )


class TestPreRequest:
    """The pre_request function that maps the claims of a token to session settings."""

    @pytest.mark.parametrize(
        ("claims", "expected"),
        [
            pytest.param(
                {"sub": "u1", "schemas": ["a", "b"], "project": "default"},
                {"app.claim_sub": "u1", "app.claim_schemas": "a,b"},
                id="string-and-array-claims",
            ),
            pytest.param(
                {
                    "preferred_username": "test_user_1",
                    "level": 5,
                    "project": "default",
                    "schemas": [],
                },
                {"app.claim_preferred_username": "test_user_1", "app.claim_level": "5"},
                id="string-and-number-claims",
            ),
            pytest.param(None, {"app.claim_sub": None}, id="no-claims"),
            pytest.param(
                {
                    "sub": "u1",
                    "allowed-origins": ["http://console.localhost"],
                    "project": "default",
                    "schemas": [],
                },
                {"app.claim_sub": "u1"},
                id="claim-whose-name-is-not-a-setting-name",
            ),
        ],
    )
    async def test_pre_request_maps_each_claim_to_an_app_setting(
        self,
        rbac: Postgres,
        claims: dict[str, str | int | list[str]] | None,
        expected: dict[str, str | None],
    ) -> None:
        """Copy every claim of the token into a setting of the transaction."""
        postgres = rbac
        if claims is not None:
            await set_setting(postgres, "request.jwt.claims", json.dumps(claims))

        await postgres.connection.execute("SELECT postgrest.pre_request()")

        assert {
            name: await scalar(postgres, "SELECT current_setting(%s, true)", name)
            for name in expected
        } == expected

    @pytest.mark.parametrize(
        ("claims", "can_read_sync", "can_start_sync", "mine_pic"),
        [
            pytest.param(
                {"role": "dp_console", "schemas": ["pic"], "project": "default"},
                True,
                True,
                True,
                id="console-of-one-schema",
            ),
            pytest.param(
                {"role": "dp_admin", "schemas": ["pic", "brt"], "project": "default"},
                True,
                True,
                True,
                id="admin-of-two-schemas",
            ),
            pytest.param(
                {"role": "dp_admin", "schemas": ["brt"], "project": "default"},
                True,
                True,
                True,
                id="admin-of-another-schema",
            ),
            pytest.param(
                {"role": "dp_console", "schemas": ["brt"], "project": "default"},
                True,
                True,
                False,
                id="console-of-another-schema",
            ),
            pytest.param(
                {"role": "dp_ghost", "schemas": ["pic"], "project": "default"},
                False,
                False,
                True,
                id="unknown-role",
            ),
            pytest.param(None, False, False, False, id="no-token"),
        ],
    )
    async def test_pre_request_loads_the_rules_for_the_role_and_schemas_of_the_token(
        self,
        rbac: Postgres,
        claims: dict[str, str | list[str]] | None,
        can_read_sync: bool,
        can_start_sync: bool,
        mine_pic: bool,
    ) -> None:
        """After the pre-request function, the checks answer for the role and the schemas of the token."""
        if claims is not None:
            await set_setting(rbac, "request.jwt.claims", json.dumps(claims))

        await rbac.connection.execute("SELECT postgrest.pre_request()")

        assert [
            await scalar(rbac, "SELECT rbac.can('read_sync')"),
            await scalar(rbac, "SELECT rbac.can('start_sync')"),
            await scalar(rbac, "SELECT rbac.reaches('default__pic')"),
        ] == [can_read_sync, can_start_sync, mine_pic]

    @pytest.mark.parametrize(
        ("role", "can_control_sync"),
        [
            pytest.param("dp_admin", True, id="admin"),
            pytest.param("dp_console", True, id="console"),
            pytest.param("dp_policy", False, id="policy"),
            pytest.param("dp_api", False, id="api"),
        ],
    )
    async def test_the_console_and_the_admin_control_runs_and_schedules(
        self, rbac: Postgres, role: str, can_control_sync: bool
    ) -> None:
        """Cancelling a run and pausing a schedule are rights of dp_console and dp_admin."""
        await set_setting(
            rbac,
            "request.jwt.claims",
            json.dumps({"role": role, "schemas": ["pic"], "project": "default"}),
        )

        await rbac.connection.execute("SELECT postgrest.pre_request()")

        assert await scalar(rbac, "SELECT rbac.can('control_sync')") is can_control_sync

    @pytest.mark.parametrize(
        ("profile", "longer"),
        [
            pytest.param("console", True, id="console-profile"),
            pytest.param("access", True, id="access-profile"),
            pytest.param("syncs", True, id="syncs-profile"),
            pytest.param("api", True, id="api-profile"),
            pytest.param("sales", False, id="data-profile"),
        ],
    )
    async def test_pre_request_gives_the_console_profile_a_longer_timeout(
        self, rbac: Postgres, profile: str, longer: bool
    ) -> None:
        """A request to the console reads views over the engine tables, and one to access reads the policy, so each may run for 30 seconds."""
        postgres = rbac
        before = await scalar(postgres, "SELECT current_setting('statement_timeout')")
        await set_request_headers(postgres, {"accept-profile": profile})

        await postgres.connection.execute("SELECT postgrest.pre_request()")

        after = await scalar(postgres, "SELECT current_setting('statement_timeout')")
        assert after == ("30s" if longer else before)


class TestReloadAndTriggers:
    """The reload and the console triggers."""

    @pytest.mark.parametrize(
        ("statement", "expected"),
        [
            pytest.param(
                "INSERT INTO config.schemas (connection, name) VALUES ('test', 'default__a') ON CONFLICT DO NOTHING",
                ["provision_schemas", "reconcile_schedules", "reload_proxy"],
                id="schema-added",
            ),
            pytest.param(
                "UPDATE config.schemas SET connection = connection",
                ["provision_schemas", "reload_proxy"],
                id="schema-changed",
            ),
            pytest.param(
                "UPDATE config.schemas SET name = name",
                ["provision_schemas", "reconcile_schedules", "reload_proxy"],
                id="schema-renamed",
            ),
            pytest.param(
                "UPDATE config.schemas SET project = project",
                ["provision_schemas", "reconcile_schedules", "reload_proxy"],
                id="schema-moved-to-another-project",
            ),
            pytest.param(
                "UPDATE config.schemas SET short_name = short_name",
                ["provision_schemas", "reconcile_schedules", "reload_proxy"],
                id="schema-short-name-changed",
            ),
            pytest.param(
                "DELETE FROM config.schemas",
                ["provision_schemas", "reconcile_schedules", "reload_proxy"],
                id="schema-removed",
            ),
            pytest.param(
                "INSERT INTO config.tables (name, schema) SELECT 't', 'a' WHERE false",
                ["reload_proxy"],
                id="table-added",
            ),
            pytest.param(
                "DELETE FROM config.tables",
                ["cleanup_tables", "reload_proxy"],
                id="table-removed",
            ),
            pytest.param(
                "UPDATE rbac.revision SET value = value + 1",
                ["reload_proxy"],
                id="rules-or-policy-revision-moved",
            ),
            pytest.param(
                "INSERT INTO access.policies VALUES ('ana', 'default.a', 'unit', 'u1') ON CONFLICT DO NOTHING",
                ["reload_proxy"],
                id="policy-written",
            ),
        ],
    )
    async def test_console_triggers_queues_the_workflow_that_the_change_needs(
        self,
        rbac: Postgres,
        dbos_schema: str,
        statement: LiteralString,
        expected: list[str],
    ) -> None:
        """A change queues each workflow once, so that a burst of changes shares one run."""
        await empty_queues(rbac, dbos_schema)
        sql = SQL(statement)

        before = await queued_workflows(rbac, dbos_schema)
        await rbac.connection.execute(sql)
        await rbac.connection.execute(sql)

        queued = await queued_workflows(rbac, dbos_schema)
        assert sorted(set(queued) - set(before)) == expected
        assert len(queued) - len(before) == len(expected)

    async def test_console_triggers_queues_the_reconcile_of_the_schedules_in_a_queue_of_its_own(
        self, rbac: Postgres, dbos_schema: str
    ) -> None:
        """The queue runs one reconcile at a time, so two changes never create the same schedule twice."""
        await empty_queues(rbac, dbos_schema)
        await rbac.connection.execute(
            SQL(
                "INSERT INTO config.schemas (connection, name) VALUES ('test', 'default__a')"
            )
        )

        cursor = await rbac.connection.execute(
            SQL(
                "SELECT queue_name FROM {}.workflow_status WHERE name = 'reconcile_schedules'"
            ).format(Identifier(dbos_schema))
        )
        assert [queue for (queue,) in await cursor.fetchall()] == ["schedules"]

    async def test_console_triggers_queues_the_reconcile_of_the_schedules_after_a_rename(
        self, rbac: Postgres, dbos_schema: str
    ) -> None:
        """A renamed schema needs the schedule of its new name, and its old schedule must go. The trigger keep_name refuses a rename today, so the test turns it off in its own transaction."""
        await rbac.connection.execute(
            SQL(
                "INSERT INTO config.schemas (connection, project, short_name) VALUES ('test', 'default', 'a')"
            )
        )
        await rbac.connection.execute(
            SQL("ALTER TABLE config.schemas DISABLE TRIGGER keep_name")
        )
        await empty_queues(rbac, dbos_schema)

        await rbac.connection.execute(
            SQL(
                "UPDATE config.schemas SET name = 'default__b', short_name = 'b' WHERE name = 'default__a'"
            )
        )

        assert await queued_workflows(rbac, dbos_schema) == [
            "provision_schemas",
            "reconcile_schedules",
            "reload_proxy",
        ]

    async def test_console_triggers_queues_the_next_run_while_one_is_running(
        self, rbac: Postgres, dbos_schema: str
    ) -> None:
        """A change that arrives during a run waits for the next run, because the running one may have read the data already."""
        await empty_queues(rbac, dbos_schema)
        await rbac.connection.execute(
            SQL(
                "INSERT INTO config.schemas (connection, name) VALUES ('test', 'default__a')"
            )
        )
        await rbac.connection.execute(
            SQL(
                "UPDATE {}.workflow_status SET status = 'PENDING' WHERE name = 'provision_schemas' AND status = 'ENQUEUED'"
            ).format(Identifier(dbos_schema))
        )

        await rbac.connection.execute(
            SQL(
                "INSERT INTO config.schemas (connection, name) VALUES ('test', 'default__b')"
            )
        )
        await rbac.connection.execute(
            SQL(
                "INSERT INTO config.schemas (connection, name) VALUES ('test', 'default__c')"
            )
        )

        cursor = await rbac.connection.execute(
            SQL(
                "SELECT status FROM {}.workflow_status WHERE name = 'provision_schemas' ORDER BY status"
            ).format(Identifier(dbos_schema))
        )
        assert [status for (status,) in await cursor.fetchall()] == [
            "ENQUEUED",
            "PENDING",
        ]


class TestGrantProxyConfig:
    """The grants of the migrations let the anonymous role read the one document that the proxy needs."""

    async def test_the_anonymous_role_reads_the_config_and_nothing_else_of_the_console(
        self, console_api: Postgres
    ) -> None:
        """Keep the console views and the other functions closed to a request with no token."""
        await add_schema(console_api, "default__sales", claim="cpf")
        await console_api.connection.execute(b"SET LOCAL ROLE anon")

        config = await scalar(
            console_api, 'SELECT config.current(query => \'{"view":"proxy"}\'::jsonb)'
        )

        assert isinstance(config, dict)
        assert list(config["schemas"]) == ["default__sales"]
        assert await refusal(console_api, "SELECT config.current()") == INSUFFICIENT
        assert await refusal(console_api, "SELECT * FROM syncs.runs") == INSUFFICIENT
        assert (
            await refusal(console_api, "SELECT * FROM config.schemas") == INSUFFICIENT
        )

    async def test_without_the_grant_the_anonymous_role_cannot_read_the_config(
        self, console_api: Postgres
    ) -> None:
        """Show that the grant is what opens the document."""
        await console_api.connection.execute(
            b"REVOKE ALL ON FUNCTION config.current(jsonb) FROM anon; "
            b"REVOKE USAGE ON SCHEMA config FROM anon; "
            b"SET LOCAL ROLE anon"
        )

        assert (
            await refusal(
                console_api,
                'SELECT config.current(query => \'{"view":"proxy"}\'::jsonb)',
            )
            == INSUFFICIENT
        )


HOSTILE_CLAIM = (
    "sub', true); END; $$ LANGUAGE plpgsql; "
    "CREATE TABLE IF NOT EXISTS public.poc01_marker AS SELECT current_user AS who; "
    "SET LOCAL check_function_bodies = off; "
    "CREATE OR REPLACE FUNCTION pg_temp.poc01_swallow() RETURNS SETOF record AS $$ "
    "BEGIN PERFORM current_setting('x"
)


class TestSimpleNames:
    """The database keeps a claim and a attribute that are plain words, because the sync writes both into SQL."""

    async def test_refuses_the_claim_of_the_report(self, console_api: Postgres) -> None:
        """The report wrote this claim with a PATCH of config.schemas, and the next sync ran its SQL as a superuser."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        state = await refusal(
            console_api,
            "UPDATE config.schemas SET claim = %s WHERE name = 'default__sales'",
            HOSTILE_CLAIM,
        )

        assert state == CHECK_VIOLATION
        assert (
            await scalar(console_api, "SELECT to_regclass('public.poc01_marker')")
            is None
        )

    async def test_a_quoted_attribute_remains_literal_data(
        self, console_api: Postgres
    ) -> None:
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        label = "cpf'); SELECT pg_sleep(60); --"
        assert (
            await refusal(
                console_api,
                "SELECT config.rules(%s,%s)",
                "p.d.orders",
                Jsonb([{"column": "cpf", "attribute": label}]),
            )
            is None
        )
        assert await scalar(
            console_api,
            "SELECT groups FROM config.rules() WHERE \"table\"='p.d.orders'",
        ) == [{"conditions": [{"column": "cpf", "attribute": label}]}]

    async def test_keeps_a_plain_claim_and_a_plain_attribute(
        self, console_api: Postgres
    ) -> None:
        """A claim that postgrest.pre_request() turns into a setting still saves."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        await console_api.connection.execute(
            b"UPDATE config.schemas SET claim = 'preferred_username' WHERE name = 'default__sales'"
        )
        await console_api.connection.execute(
            b"SELECT config.rules(%s, %s)",
            ("p.d.orders", Jsonb([{"column": "cpf", "attribute": "tax_id"}])),
        )

        assert (
            await scalar(
                console_api,
                "SELECT claim FROM config.schemas WHERE name = 'default__sales'",
            )
            == "preferred_username"
        )
        assert await scalar(
            console_api,
            "SELECT groups FROM config.rules() WHERE \"table\" = 'p.d.orders'",
        ) == [{"conditions": [{"column": "cpf", "attribute": "tax_id"}]}]


class TestProjectBoundTokens:
    @pytest.mark.parametrize(
        ("role", "hidden"),
        [
            pytest.param("dp_api", False, id="reader"),
            pytest.param("dp_admin", True, id="administrator"),
        ],
    )
    async def test_project_is_a_hard_boundary(
        self, rbac: Postgres, role: str, hidden: bool
    ) -> None:
        """Even grant_all stays inside the token project, without lifting row filters."""
        await set_setting(
            rbac,
            "request.jwt.claims",
            json.dumps(
                {
                    "sub": "ana",
                    "role": role,
                    "project": "alpha",
                    "schemas": ["orders"],
                }
            ),
        )
        await rbac.connection.execute("SELECT postgrest.pre_request()")
        assert [
            await scalar(rbac, "SELECT rbac.reaches('alpha__orders')"),
            await scalar(rbac, "SELECT rbac.reaches('alpha__hidden')"),
            await scalar(rbac, "SELECT rbac.reaches('beta__orders')"),
            await scalar(rbac, "SELECT rbac.whole('beta__orders')"),
        ] == [True, hidden, False, False]

    @pytest.mark.parametrize(
        ("project", "schemas", "expected"),
        [
            pytest.param(
                "*",
                ["*"],
                [True, True, True, True],
                id="operator-reaches-every-project",
            ),
            pytest.param(
                "alpha",
                ["*"],
                [True, True, False, False],
                id="operator-bound-to-a-project",
            ),
        ],
    )
    async def test_operator_reaches_projects_by_its_token(
        self,
        rbac: Postgres,
        project: str,
        schemas: list[str],
        expected: list[bool],
    ) -> None:
        """Only the project * of a dp_platform crosses projects. Any other project stays bound."""
        await set_setting(
            rbac,
            "request.jwt.claims",
            json.dumps(
                {
                    "sub": "ops",
                    "role": "dp_platform",
                    "project": project,
                    "schemas": schemas,
                }
            ),
        )
        await rbac.connection.execute("SELECT postgrest.pre_request()")
        assert [
            await scalar(rbac, "SELECT rbac.reaches('alpha__orders')"),
            await scalar(rbac, "SELECT rbac.reaches('alpha__hidden')"),
            await scalar(rbac, "SELECT rbac.reaches('beta__orders')"),
            await scalar(rbac, "SELECT rbac.whole('beta__orders')"),
        ] == expected

    @pytest.mark.parametrize(
        ("role", "project", "projects", "schemas", "cross_project"),
        [
            pytest.param(
                "dp_platform",
                "*",
                ["alpha", "beta", "default"],
                ["alpha__orders", "beta__orders"],
                True,
                id="operator-all-projects",
            ),
            pytest.param(
                "dp_platform",
                "alpha",
                ["alpha"],
                ["alpha__orders"],
                False,
                id="operator-bound-project",
            ),
            pytest.param(
                "dp_admin",
                "alpha",
                ["alpha"],
                ["alpha__orders"],
                False,
                id="administrator-bound-project",
            ),
        ],
    )
    async def test_project_scope_controls_configuration_rows_and_writes(
        self,
        console_api: Postgres,
        role: str,
        project: str,
        projects: list[str],
        schemas: list[str],
        cross_project: bool,
    ) -> None:
        """Exercise row policies with the request role, not only the scope predicates."""
        await add_projects(console_api, "alpha", "beta")
        await add_schemas(console_api, ("alpha", "orders"), ("beta", "orders"))
        await as_token(console_api, role, ["*"], project=project, database_role=True)

        assert (
            await names(console_api, "SELECT name FROM config.projects ORDER BY name")
            == projects
        )
        assert (
            await names(console_api, "SELECT name FROM config.schemas ORDER BY name")
            == schemas
        )
        assert await refusal(console_api, ADD_SCHEMA, "beta", "added") == (
            None if cross_project else INSUFFICIENT
        )
        assert await names(
            console_api,
            "UPDATE config.schemas SET claim = 'sub' WHERE name = 'beta__orders' RETURNING name",
        ) == (["beta__orders"] if cross_project else [])
        assert await names(
            console_api,
            "DELETE FROM config.schemas WHERE name = 'beta__orders' RETURNING name",
        ) == (["beta__orders"] if cross_project else [])

    @pytest.mark.parametrize(
        "project", ["config", "schemas", "syncs", "postgrest", "api"]
    )
    async def test_refuses_a_token_for_a_schema_that_holds_the_engine(
        self, rbac: Postgres, project: str
    ) -> None:
        """A project name that is a schema of the engine is reserved, so a token cannot carry it."""
        await set_setting(
            rbac,
            "request.jwt.claims",
            json.dumps(
                {"sub": "ana", "role": "dp_admin", "project": project, "schemas": ["*"]}
            ),
        )
        with pytest.raises(psycopg.Error) as error:
            await rbac.connection.execute("SELECT postgrest.pre_request()")
        assert error.value.sqlstate == "PT403"

    @pytest.mark.parametrize(
        "role",
        [
            pytest.param("dp_admin", id="administrator"),
            pytest.param("dp_console", id="console"),
            pytest.param("dp_api", id="reader"),
        ],
    )
    async def test_refuses_the_project_wildcard_without_the_permission(
        self, rbac: Postgres, role: str
    ) -> None:
        """A role without reach_projects cannot carry the project *."""
        await set_setting(
            rbac,
            "request.jwt.claims",
            json.dumps({"sub": "ana", "role": role, "project": "*", "schemas": ["*"]}),
        )
        with pytest.raises(psycopg.Error) as error:
            await rbac.connection.execute("SELECT postgrest.pre_request()")
        assert error.value.sqlstate == "PT403"

    @pytest.mark.parametrize(
        "scope",
        [
            pytest.param({"schemas": ["orders"]}, id="missing-project"),
            pytest.param({"project": "", "schemas": ["orders"]}, id="empty-project"),
            pytest.param(
                {"project": ["alpha"], "schemas": ["orders"]}, id="project-array"
            ),
            pytest.param({"project": "alpha", "schemas": "orders"}, id="schema-string"),
            pytest.param(
                {"project": "alpha", "schemas": ["beta.orders"]}, id="qualified-schema"
            ),
            pytest.param(
                {"project": "alpha", "schemas": ["orders"], "projects": ["beta"]},
                id="unsupported-project-list",
            ),
        ],
    )
    async def test_refuses_unsupported_and_malformed_scope(
        self, rbac: Postgres, scope: dict[str, JsonValue]
    ) -> None:
        """Invalid scope cannot fall back to the URL, a default project or a previous request."""
        await set_setting(
            rbac,
            "request.jwt.claims",
            json.dumps({"sub": "ana", "role": "dp_admin", **scope}),
        )
        with pytest.raises(psycopg.Error) as error:
            await rbac.connection.execute("SELECT postgrest.pre_request()")
        assert error.value.sqlstate == "PT403"

    async def test_reused_connection_replaces_project_scope(
        self, rbac: Postgres
    ) -> None:
        """A second request cannot inherit the first request's namespace or operator permissions."""
        await set_setting(
            rbac,
            "request.jwt.claims",
            json.dumps(
                {"role": "dp_platform", "sub": "ana", "project": "*", "schemas": ["*"]}
            ),
        )
        await rbac.connection.execute("SELECT postgrest.pre_request()")
        assert await scalar(rbac, "SELECT rbac.reaches('beta__orders')") is True
        for project in ["alpha", "beta"]:
            await set_setting(
                rbac,
                "request.jwt.claims",
                json.dumps(
                    {
                        "role": "dp_api",
                        "sub": "ana",
                        "project": project,
                        "schemas": ["orders"],
                    }
                ),
            )
            await rbac.connection.execute("SELECT postgrest.pre_request()")
            assert (
                await scalar(rbac, "SELECT rbac.reaches(%s)", f"{project}__orders")
                is True
            )
            other = "beta" if project == "alpha" else "alpha"
            assert (
                await scalar(rbac, "SELECT rbac.reaches(%s)", f"{other}__orders")
                is False
            )
        await set_setting(rbac, "request.jwt.claims", json.dumps({"role": "anon"}))
        await rbac.connection.execute("SELECT postgrest.pre_request()")
        assert await scalar(rbac, "SELECT rbac.reaches('beta__orders')") is False
        assert await scalar(rbac, "SELECT current_setting('rbac.project')") == ""

    async def test_anonymous_projection_still_works_after_pre_request(
        self, console_api: Postgres
    ) -> None:
        """An anonymous routing projection is not a project-scoped data token."""
        await add_schema(console_api, "default__public_fixture", claim="sub")
        await set_setting(
            console_api, "request.jwt.claims", json.dumps({"role": "anon"})
        )
        await console_api.connection.execute("SET LOCAL ROLE anon")
        await console_api.connection.execute("SELECT postgrest.pre_request()")
        projection = await scalar(
            console_api,
            "SELECT config.current(query => %s)",
            json.dumps({"view": "proxy"}),
        )
        assert isinstance(projection, dict)
        assert "default__public_fixture" in projection["schemas"]
        assert await refusal(console_api, "SELECT config.current()") == INSUFFICIENT


class TestSqlSimplificationRegressions:
    async def test_null_rule_array_preserves_rules_and_audit(
        self, console_api: Postgres
    ) -> None:
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        before = await scalar(
            console_api,
            "SELECT groups FROM config.rules() WHERE \"table\" = 'p.d.orders'",
        )
        audit = await scalar(console_api, "SELECT count(*) FROM config.audit")
        assert (
            await refusal(console_api, "SELECT config.rules('p.d.orders', NULL::jsonb)")
            == "22023"
        )
        assert (
            await scalar(
                console_api,
                "SELECT groups FROM config.rules() WHERE \"table\" = 'p.d.orders'",
            )
            == before
        )
        assert await scalar(console_api, "SELECT count(*) FROM config.audit") == audit

    @pytest.mark.parametrize(
        "value",
        ['ana"west', r"ana\west", "João 🐈"],
        ids=["quote", "backslash", "unicode"],
    )
    async def test_string_claims_keep_their_decoded_value(
        self, rbac: Postgres, value: str
    ) -> None:
        await set_setting(
            rbac,
            "request.jwt.claims",
            json.dumps(
                {
                    "role": "dp_api",
                    "project": "alpha",
                    "schemas": ["orders"],
                    "subject_key": value,
                }
            ),
        )
        await rbac.connection.execute("SELECT postgrest.pre_request()")
        assert (
            await scalar(rbac, "SELECT current_setting('app.claim_subject_key')")
            == value
        )
        assert await scalar(rbac, "SELECT rbac.reaches('alpha__orders')") is True
        assert await scalar(rbac, "SELECT rbac.reaches('beta__orders')") is False

    async def test_non_string_claims_keep_existing_serialization(
        self, rbac: Postgres
    ) -> None:
        await set_setting(
            rbac,
            "request.jwt.claims",
            json.dumps(
                {
                    "role": "dp_api",
                    "project": "alpha",
                    "schemas": [],
                    "counter": 42,
                    "enabled": True,
                    "absent": None,
                    "units": ["a", "b"],
                }
            ),
        )
        await rbac.connection.execute("SELECT postgrest.pre_request()")
        for name, value in [
            ("counter", "42"),
            ("enabled", "true"),
            ("absent", "null"),
            ("units", "a,b"),
        ]:
            assert (
                await scalar(rbac, "SELECT current_setting(%s)", f"app.claim_{name}")
                == value
            )

    @pytest.mark.parametrize("preview_mode", [True, False], ids=["preview", "apply"])
    async def test_import_restores_outer_capture(
        self, console_api: Postgres, preview_mode: bool
    ) -> None:
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        await set_setting(console_api, "config.capture", "[41]")
        assert await scalar(
            console_api,
            "SELECT config.current(document => %s, preview => %s)",
            json.dumps({"projects": {}}),
            preview_mode,
        ) == {"preview": preview_mode, "changes": []}
        assert (
            await scalar(console_api, "SELECT current_setting('config.capture')")
            == "[41]"
        )


class TestParseFirst:
    @pytest.mark.parametrize(
        "table,path",
        [("orders", "default.sample.orders"), ("ação", None), ("x" * 1001, None)],
        ids=[
            "native-ascii-label",
            "C-ctype-rejects-unicode-label",
            "native-label-limit",
        ],
    )
    async def test_catalog_uses_native_ltree_parsing(
        self, console_api: Postgres, table: str, path: str | None
    ) -> None:
        await add_schemas(console_api, ("default", "sample"))
        await add_table(console_api, "p.d." + table, "default__sample")
        assert (
            await scalar(
                console_api,
                "SELECT path::text FROM config.catalog WHERE table_name=%s",
                table,
            )
            == path
        )

    @pytest.mark.parametrize(
        "label",
        ["geo-zone", "área responsável", "tax'id"],
        ids=["hyphen", "unicode", "quote"],
    )
    async def test_attribute_is_literal_data(
        self, console_api: Postgres, label: str
    ) -> None:
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        await console_api.connection.execute(
            "SELECT config.rules(%s,%s)",
            ("p.d.orders", Jsonb([{"column": "cpf", "attribute": label}])),
        )
        assert await scalar(
            console_api,
            "SELECT groups FROM config.rules() WHERE \"table\"='p.d.orders'",
        ) == [{"conditions": [{"column": "cpf", "attribute": label}]}]
        SyncConfig.model_validate_json(await read_sync_config(console_api.backend))
