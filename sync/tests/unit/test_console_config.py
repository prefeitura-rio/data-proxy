import json
from typing import ClassVar

import pytest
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
    RULES,
    Document,
    export,
    export_config,
    exported,
    hr_schema,
    member,
    preview,
    projects_document,
)
from tests.helpers.core import scalar

INSUFFICIENT = "42501"
UNDEFINED_FUNCTION = "42883"
CHECK_VIOLATION = "23514"


@pytest.mark.postgres
class TestSyncConfig:
    """console.sync_config() writes the configuration as the sync.json that the worker reads."""

    async def test_writes_each_schema_with_its_claim_its_source_and_its_tables(
        self, console_api: Postgres
    ) -> None:
        """Leave out every value that the table does not set."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        assert await export(console_api) == exported()

    async def test_marks_an_encrypted_schema_and_keeps_the_source_settings(
        self, console_api: Postgres
    ) -> None:
        """Write the ducklake block only for an encrypted schema."""
        await console_api.connection.execute(
            "INSERT INTO console.schemas (name, source, settings, encrypted) VALUES "
            "('vault', 'bigquery', '{\"project\": \"p\"}', TRUE)"
        )
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        document = await export(console_api)

        assert document == {
            "schemas": {
                "vault": {
                    "source": {"type": "bigquery", "settings": {"project": "p"}},
                    "ducklake": {"encrypted": True},
                    "tables": [],
                }
            }
        }

    async def test_shows_only_the_schemas_of_the_token(
        self, console_api: Postgres
    ) -> None:
        """Apply the row policies, so a token exports its part of the configuration."""
        await seed(console_api)
        await as_token(console_api, "dp_console", ["hr"], database_role=True)

        assert await export(console_api) == {"schemas": {"hr": hr_schema()}}


@pytest.mark.postgres
class TestImportPreview:
    """console.import_preview() says what an import does, and changes nothing."""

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
                [("tables", "sales", "p.d.orders", "update")],
                id="cache-ttl-changes",
            ),
            pytest.param(
                exported(hr_claim="other"),
                [("schemas", "hr", "hr", "update")],
                id="claim-changes",
            ),
            pytest.param(
                exported(rules=RULES[:1]),
                [("rls", "sales", "p.d.orders.cnpj", "delete")],
                id="rule-goes-away",
            ),
            pytest.param(
                exported(rules=[*RULES, {"column": "email", "unit_type": "mail"}]),
                [("rls", "sales", "p.d.orders.email", "insert")],
                id="rule-comes",
            ),
            pytest.param(
                exported(rules=[{"column": "cpf", "unit_type": "tax_id"}, RULES[1]]),
                [("rls", "sales", "p.d.orders.cpf", "update")],
                id="rule-changes-its-unit-type",
            ),
            pytest.param(
                exported(
                    more={
                        "new": {
                            "claim": "cpf",
                            "tables": [{"name": "p.d.fresh", "strategy": "full"}],
                        }
                    }
                ),
                [
                    ("schemas", "new", "new", "insert"),
                    ("tables", "new", "p.d.fresh", "insert"),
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
        history = await scalar(
            console_api, "SELECT count(*) FROM console.config_history"
        )

        await preview(console_api, exported(ttl=5))

        assert await export(console_api) == before
        assert (
            await scalar(console_api, "SELECT count(*) FROM console.config_history")
            == history
        )

    @pytest.mark.parametrize("function", ["import_preview", "import_config"])
    async def test_needs_the_import_permission(
        self, console_api: Postgres, function: str
    ) -> None:
        """Refuse a token without the import permission."""
        await seed(console_api)
        await as_token(console_api, "dp_api", ["*"], database_role=True)

        state = await refusal(
            console_api, f"SELECT * FROM console.{function}(%s)", Jsonb({"schemas": {}})
        )

        assert state == INSUFFICIENT


@pytest.mark.postgres
class TestImportConfig:
    """console.import_config() writes the document, inside the rights of the token."""

    async def test_an_import_writes_what_the_preview_said(
        self, console_api: Postgres
    ) -> None:
        """Apply the changes of a document to the tables."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        document = exported(ttl=120, rules=[{"column": "email", "unit_type": "mail"}])
        planned = await preview(console_api, document)

        await console_api.connection.execute(
            b"SELECT console.import_config(%s)", (Jsonb(document),)
        )

        assert (
            await scalar(
                console_api,
                "SELECT cache_ttl FROM console.tables WHERE name = 'p.d.orders'",
            )
            == 120
        )
        assert await scalar(
            console_api,
            "SELECT groups FROM console.rules() WHERE table_name = 'p.d.orders'",
        ) == [{"conditions": [{"column": "email", "unit_type": "mail"}]}]
        assert [row for row in planned if row[3] != "unchanged"] == [
            ("rls", "sales", "p.d.orders.cnpj", "delete"),
            ("rls", "sales", "p.d.orders.cpf", "delete"),
            ("rls", "sales", "p.d.orders.email", "insert"),
            ("tables", "sales", "p.d.orders", "update"),
        ]

    async def test_importing_an_export_changes_no_value(
        self, console_api: Postgres
    ) -> None:
        """Make the export and the import the two halves of one round trip."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        before = await export(console_api)

        await console_api.connection.execute(
            b"SELECT console.import_config(%s)", (Jsonb(before),)
        )

        assert await export(console_api) == before

    async def test_a_document_never_deletes_a_schema_or_a_table(
        self, console_api: Postgres
    ) -> None:
        """Keep what the document does not name, and replace only the rules of the tables that it names."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        await console_api.connection.execute(
            b"SELECT console.import_config(%s)",
            (Jsonb({"schemas": {"sales": {"claim": "cpf", "tables": []}}}),),
        )

        assert await scalar(console_api, "SELECT count(*) FROM console.schemas") == 2
        assert await scalar(console_api, "SELECT count(*) FROM console.tables") == 3
        assert (
            await scalar(
                console_api,
                "SELECT count(*) FROM console.rules() AS r, jsonb_array_elements(r.groups)",
            )
            == 2
        )

    async def test_refuses_a_schema_outside_the_claim_of_the_token(
        self, console_api: Postgres
    ) -> None:
        """Let the row policies of the tables stop an import that reaches beyond the schemas of the token."""
        await seed(console_api)
        await as_token(console_api, "dp_console", ["sales"], database_role=True)

        state = await refusal(
            console_api,
            "SELECT console.import_config(%s)",
            Jsonb({"schemas": {"hr": {"claim": "cpf", "tables": []}}}),
        )

        assert state == INSUFFICIENT

    async def test_refuses_a_rule_on_a_schema_with_no_claim(
        self, console_api: Postgres
    ) -> None:
        """Say why: the schema needs a claim before its tables can have row rules."""
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        document = {
            "schemas": {
                "open": {
                    "tables": [
                        {
                            "name": "p.d.t",
                            "rls": [{"column": "cpf", "unit_type": "cpf"}],
                        }
                    ]
                }
            }
        }

        state = await refusal(
            console_api, "SELECT console.import_config(%s)", Jsonb(document)
        )

        assert state == CHECK_VIOLATION


@pytest.mark.postgres
class TestRuleGroups:
    """A rule is a condition, or a group that holds conditions that all must match. No number is visible."""

    WAYS: ClassVar[list[JsonValue]] = [
        {
            "conditions": [
                {"column": "region_id", "unit_type": "region"},
                {"column": "unit_id", "unit_type": "unit"},
            ]
        },
        {"conditions": [{"column": "area", "unit_type": "area"}]},
    ]

    async def replace(
        self, pg: Postgres, groups: list[JsonValue], table: str = "p.d.orders"
    ) -> None:
        """Replace the rules of a table, as the console and Terraform do."""
        await pg.connection.execute(
            b"SELECT console.replace_rls(%s, %s)", (table, Jsonb(groups))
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
        await self.replace(console_api, [{"column": "area", "unit_type": "area"}])

        assert await scalar(
            console_api,
            "SELECT groups FROM console.rules() WHERE table_name = 'p.d.orders'",
        ) == [{"conditions": [{"column": "area", "unit_type": "area"}]}]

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
            b"SELECT console.import_config(%s)", (Jsonb(before),)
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

        await self.replace(console_api, [{"column": "email", "unit_type": "mail"}])

        assert await scalar(
            console_api,
            "SELECT groups FROM console.rules() WHERE table_name = 'p.d.orders'",
        ) == [{"conditions": [{"column": "email", "unit_type": "mail"}]}]

    @pytest.mark.parametrize(
        ("groups", "state"),
        [
            pytest.param(
                [{"conditions": [{"column": "", "unit_type": "x"}]}],
                CHECK_VIOLATION,
                id="empty-column",
            ),
            pytest.param(
                [
                    {"conditions": [{"column": "a", "unit_type": "x"}]},
                    {"conditions": [{"column": "a", "unit_type": "x"}]},
                ],
                "23505",
                id="the-same-rule-twice",
            ),
            pytest.param([{"conditions": []}], "22023", id="a-rule-with-no-condition"),
            pytest.param([{"unit_type": "x"}], "22023", id="a-rule-with-no-conditions"),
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
            "SELECT groups FROM console.rules() WHERE table_name = 'p.d.orders'",
        )

        found = await refusal(
            console_api,
            "SELECT console.replace_rls(%s, %s)",
            "p.d.orders",
            Jsonb(groups),
        )

        assert found == state
        assert (
            await scalar(
                console_api,
                "SELECT groups FROM console.rules() WHERE table_name = 'p.d.orders'",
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
            console_api, "SELECT console.replace_rls(%s, %s)", "p.d.orders", Jsonb([])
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
            "SELECT console.replace_rls(%s, %s)",
            "p.d.orders",
            Jsonb([{"column": "a", "unit_type": "x"}]),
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
            "SELECT array_agg(new_row::text) FROM console.config_history WHERE object = 'rls' AND action = 'insert'",
        )
        keys = await scalar(
            console_api,
            "SELECT array_agg(key) FROM console.config_history WHERE object = 'rls'",
        )

        assert isinstance(rows, list)
        assert isinstance(keys, list)
        assert len(rows) > 0
        assert all(
            isinstance(row, str) and "rule_group" not in row and "sort_order" not in row
            for row in rows
        )
        assert "p.d.orders.region_id" in keys


@pytest.mark.postgres
class TestRulesAreReachedOnlyThroughFunctions:
    """The group number is internal. The token role reads and writes the rules through functions, never through the table."""

    async def test_the_token_role_cannot_read_the_table_of_rules(
        self, console_api: Postgres
    ) -> None:
        """A flat read would show the conditions of a group as alternatives."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        state = await refusal(console_api, "SELECT * FROM console.rls")

        assert state == INSUFFICIENT

    async def test_the_token_role_cannot_write_the_table_of_rules(
        self, console_api: Postgres
    ) -> None:
        """Only replace_rls writes the rules, so a caller never passes a number."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        state = await refusal(
            console_api,
            "INSERT INTO console.rls (table_name, column_name, unit_type) VALUES ('p.d.orders', 'a', 'x')",
        )

        assert state == INSUFFICIENT

    @pytest.mark.parametrize(
        "call",
        [
            pytest.param(
                "SELECT console.write_rls('p.d.orders', '[]'::jsonb)",
                id="write_rls-in-the-exposed-schema",
            ),
            pytest.param(
                "SELECT * FROM console.groups()", id="groups-in-the-exposed-schema"
            ),
        ],
    )
    async def test_the_helpers_are_not_in_the_schema_that_the_api_exposes(
        self, console_api: Postgres, call: str
    ) -> None:
        """PostgREST serves the schema console, so a helper there is a route that skips the checks."""
        await seed(console_api)
        await as_token(console_api, "dp_console", ["*"], database_role=True)

        state = await refusal(console_api, call)

        assert state == UNDEFINED_FUNCTION

    @pytest.mark.parametrize(
        "call",
        [
            pytest.param(
                "SELECT data_proxy.write_rls('p.d.orders', '[]'::jsonb)", id="write_rls"
            ),
            pytest.param("SELECT * FROM data_proxy.groups()", id="groups"),
        ],
    )
    async def test_the_public_has_no_right_on_the_helpers(
        self, console_api: Postgres, call: str
    ) -> None:
        """Only the functions that check the token may call the helpers, so a role outside them is refused."""
        await seed(console_api)
        await console_api.connection.execute(
            "CREATE ROLE stranger NOLOGIN; GRANT USAGE ON SCHEMA data_proxy TO stranger; SET LOCAL ROLE stranger"
        )

        state = await refusal(console_api, call)

        assert state == INSUFFICIENT

    async def test_a_token_without_the_write_permissions_changes_no_rule(
        self, console_api: Postgres
    ) -> None:
        """replace_rls is the only way to write, and it refuses a token without create and delete."""
        await seed(console_api)
        await as_token(console_api, "dp_api", ["*"], database_role=True)

        state = await refusal(
            console_api,
            "SELECT console.replace_rls('p.d.orders', '[]'::jsonb)",
        )

        assert state == INSUFFICIENT

    async def test_the_owner_without_a_claim_reads_every_rule_in_sync_config(
        self, console_api: Postgres
    ) -> None:
        """The sync worker and the helm jobs read the configuration with no token, so they must still see the rules."""
        await seed(console_api)

        document = await export(console_api)

        schemas = document["schemas"]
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
            {"conditions": [{"column": "cpf", "unit_type": "cpf"}]},
            {"conditions": [{"column": "cnpj", "unit_type": "cnpj"}]},
        ]

    async def test_rules_gives_the_groups_of_a_table_with_no_number(
        self, console_api: Postgres
    ) -> None:
        """Read the rules as the console and Terraform do, and find no group key."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        await console_api.connection.execute(
            b"SELECT console.replace_rls(%s, %s)",
            (
                "p.d.orders",
                Jsonb(
                    [
                        {"conditions": [{"column": "area", "unit_type": "area"}]},
                        {
                            "conditions": [
                                {"column": "region_id", "unit_type": "region"},
                                {"column": "unit_id", "unit_type": "unit"},
                            ]
                        },
                    ]
                ),
            ),
        )

        document = await scalar(
            console_api,
            "SELECT jsonb_agg(to_jsonb(r) ORDER BY table_name) FROM console.rules() AS r WHERE table_name = 'p.d.orders'",
        )

        assert document == [
            {
                "table_name": "p.d.orders",
                "groups": [
                    {"conditions": [{"column": "area", "unit_type": "area"}]},
                    {
                        "conditions": [
                            {"column": "region_id", "unit_type": "region"},
                            {"column": "unit_id", "unit_type": "unit"},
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
            console_api, "SELECT array_agg(table_name) FROM console.rules()"
        )

        assert tables in (None, [])

    async def test_rules_needs_the_permission_to_read_the_configuration(
        self, console_api: Postgres
    ) -> None:
        """A token that may not read the configuration gets nothing."""
        await seed(console_api)
        await as_token(console_api, "dp_api", ["sales"], database_role=True)

        state = await refusal(console_api, "SELECT * FROM console.rules()")

        assert state == INSUFFICIENT


@pytest.mark.postgres
class TestClaimChecksReadTheRulesPastTheRoleOfTheTokens:
    """The triggers that guard a claim read console.rls, which the role of the tokens cannot read."""

    async def test_a_token_changes_the_settings_of_a_schema_that_has_rules(
        self, console_api: Postgres
    ) -> None:
        """Mark a schema as encrypted. The trigger keep_claim reads the rules, and it must not need a right on the table."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        await console_api.connection.execute(
            b"UPDATE console.schemas SET encrypted = TRUE WHERE name = 'sales'"
        )

        assert (
            await scalar(
                console_api,
                "SELECT encrypted FROM console.schemas WHERE name = 'sales'",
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
            console_api, "UPDATE console.schemas SET claim = NULL WHERE name = 'sales'"
        )

        assert state == CHECK_VIOLATION

    async def test_a_token_adds_a_rule_to_a_table_of_a_schema_with_a_claim(
        self, console_api: Postgres
    ) -> None:
        """The trigger require_claim reads the schema and the table, and the new write path runs it too."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        await console_api.connection.execute(
            b"SELECT console.replace_rls(%s, %s)",
            ("p.d.staff", Jsonb([{"column": "cpf", "unit_type": "cpf"}])),
        )

        assert await scalar(
            console_api,
            "SELECT groups FROM console.rules() WHERE table_name = 'p.d.staff'",
        ) == [{"conditions": [{"column": "cpf", "unit_type": "cpf"}]}]

    async def test_a_rule_on_a_schema_with_no_claim_is_refused(
        self, console_api: Postgres
    ) -> None:
        """Say why: the schema needs a claim before its tables can have rules."""
        await seed(console_api)
        await add_schema(console_api, "open")
        await add_table(console_api, "p.d.open", "open")
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        state = await refusal(
            console_api,
            "SELECT console.replace_rls(%s, %s)",
            "p.d.open",
            Jsonb([{"column": "cpf", "unit_type": "cpf"}]),
        )

        assert state == CHECK_VIOLATION


HOSTILE_CLAIM = (
    "sub', true); END; $$ LANGUAGE plpgsql; "
    "CREATE TABLE IF NOT EXISTS public.poc01_marker AS SELECT current_user AS who; "
    "SET LOCAL check_function_bodies = off; "
    "CREATE OR REPLACE FUNCTION pg_temp.poc01_swallow() RETURNS SETOF record AS $$ "
    "BEGIN PERFORM current_setting('x"
)


@pytest.mark.postgres
class TestSimpleNames:
    """The database keeps a claim and a unit type that are plain words, because the sync writes both into SQL."""

    async def test_refuses_the_claim_of_the_report(self, console_api: Postgres) -> None:
        """The report wrote this claim with a PATCH of console.schemas, and the next sync ran its SQL as a superuser."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        state = await refusal(
            console_api,
            "UPDATE console.schemas SET claim = %s WHERE name = 'sales'",
            HOSTILE_CLAIM,
        )

        assert state == CHECK_VIOLATION
        assert (
            await scalar(console_api, "SELECT to_regclass('public.poc01_marker')")
            is None
        )

    async def test_refuses_a_unit_type_with_a_quote(
        self, console_api: Postgres
    ) -> None:
        """The unit type went into the same function, so it takes the same check."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        state = await refusal(
            console_api,
            "SELECT console.replace_rls(%s, %s)",
            "p.d.orders",
            Jsonb([{"column": "cpf", "unit_type": "cpf'); SELECT pg_sleep(60); --"}]),
        )

        assert state == CHECK_VIOLATION

    async def test_keeps_a_plain_claim_and_a_plain_unit_type(
        self, console_api: Postgres
    ) -> None:
        """A claim that data_proxy.pre_request() turns into a setting still saves."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        await console_api.connection.execute(
            b"UPDATE console.schemas SET claim = 'preferred_username' WHERE name = 'sales'"
        )
        await console_api.connection.execute(
            b"SELECT console.replace_rls(%s, %s)",
            ("p.d.orders", Jsonb([{"column": "cpf", "unit_type": "tax_id"}])),
        )

        assert (
            await scalar(
                console_api, "SELECT claim FROM console.schemas WHERE name = 'sales'"
            )
            == "preferred_username"
        )
        assert await scalar(
            console_api,
            "SELECT groups FROM console.rules() WHERE table_name = 'p.d.orders'",
        ) == [{"conditions": [{"column": "cpf", "unit_type": "tax_id"}]}]


@pytest.mark.postgres
class TestProjectDocument:
    """The document has a projects form, and the old schemas form belongs to the project default."""

    async def test_the_projects_form_adds_the_projects_and_names_the_schemas_by_project(
        self, console_api: Postgres
    ) -> None:
        """Make `sales/orders` the schema `sales_orders`, and keep its table under that name."""
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        await console_api.connection.execute(
            b"SELECT console.import_config(%s)",
            (Jsonb(projects_document(("sales", "orders"))),),
        )

        cursor = await console_api.connection.execute(
            b"SELECT project, short_name, name FROM console.schemas"
        )
        assert await cursor.fetchall() == [("sales", "orders", "sales_orders")]
        assert (
            await scalar(console_api, "SELECT schema FROM console.tables")
            == "sales_orders"
        )
        assert [
            row[0]
            for row in await (
                await console_api.connection.execute(
                    b"SELECT name FROM console.projects ORDER BY name"
                )
            ).fetchall()
        ] == ["default", "empty", "sales"]

    async def test_the_schemas_form_belongs_to_default(
        self, console_api: Postgres
    ) -> None:
        """Keep a document of the old form working, with the names that it has."""
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        await console_api.connection.execute(
            b"SELECT console.import_config(%s)",
            (Jsonb({"schemas": {"hr": {"claim": "cpf", "tables": []}}}),),
        )

        cursor = await console_api.connection.execute(
            b"SELECT project, short_name, name FROM console.schemas"
        )
        assert await cursor.fetchall() == [("default", "hr", "hr")]

    async def test_the_export_by_project_imports_without_a_change(
        self, console_api: Postgres
    ) -> None:
        """Make `export_config` and `import_config` the two halves of one round trip, empty projects too."""
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        await console_api.connection.execute(
            b"SELECT console.import_config(%s)",
            (
                Jsonb(
                    projects_document(
                        ("sales", "orders"), ("sales", "crm"), ("hr", "staff")
                    )
                ),
            ),
        )

        document = await export_config(console_api)
        rows = await preview(console_api, document)

        assert set(document) == {"projects"}
        assert document["projects"] == {
            "default": {"schemas": {}},
            "empty": {"schemas": {}},
            "hr": {"schemas": {"staff": member("hr", "staff")}},
            "sales": {
                "schemas": {
                    "crm": member("sales", "crm"),
                    "orders": member("sales", "orders"),
                }
            },
        }
        assert {action for *_, action in rows} == {"unchanged"}

    async def test_the_flat_export_for_the_sync_keeps_the_names_of_the_schemas(
        self, console_api: Postgres
    ) -> None:
        """Give the engine one name for each schema, with no project in it."""
        await as_token(console_api, "dp_admin", ["*"], database_role=True)
        await console_api.connection.execute(
            b"SELECT console.import_config(%s)",
            (Jsonb(projects_document(("sales", "orders"))),),
        )

        schemas = (await export(console_api))["schemas"]
        assert isinstance(schemas, dict)
        assert set(schemas) == {"sales_orders"}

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
            b"INSERT INTO console.projects (name) VALUES ('sales'), ('hr')"
        )
        await as_token(
            console_api, "dp_console", [], projects=["sales"], database_role=True
        )

        assert (
            await refusal(
                console_api,
                "SELECT console.import_config(%s)",
                Jsonb(
                    {
                        "projects": {
                            project: {
                                "schemas": {
                                    "ledger": {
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


@pytest.mark.postgres
class TestConfigHistory:
    """A change to the configuration writes a row that says who changed what."""

    async def test_records_an_insert_an_update_and_a_delete_with_the_user_name(
        self, console_api: Postgres
    ) -> None:
        """Keep the old and the new row of a change."""
        await as_token(console_api, "dp_admin", ["*"], user="lia", database_role=True)

        await console_api.connection.execute(
            "INSERT INTO console.schemas (name, claim) VALUES ('sales', 'cpf')"
        )
        await console_api.connection.execute(
            "UPDATE console.schemas SET claim = 'tax' WHERE name = 'sales'"
        )
        await console_api.connection.execute(
            "DELETE FROM console.schemas WHERE name = 'sales'"
        )

        cursor = await console_api.connection.execute(
            b"SELECT action, object, key, changed_by, old_row ->> 'claim', new_row ->> 'claim' "
            b"FROM console.config_history ORDER BY id"
        )
        assert await cursor.fetchall() == [
            ("insert", "schemas", "sales", "lia", None, "cpf"),
            ("update", "schemas", "sales", "lia", "cpf", "tax"),
            ("delete", "schemas", "sales", "lia", "tax", None),
        ]

    async def test_names_a_rule_by_its_table_and_its_column(
        self, console_api: Postgres
    ) -> None:
        """Give the key of a row rule as table.column, in the schema of the table."""
        await seed(console_api)
        await as_token(console_api, "dp_admin", ["*"], database_role=True)

        cursor = await console_api.connection.execute(
            b"SELECT schema_name, key FROM console.config_history WHERE object = 'rls' ORDER BY key"
        )

        assert await cursor.fetchall() == [
            ("sales", "p.d.orders.cnpj"),
            ("sales", "p.d.orders.cpf"),
        ]

    async def test_shows_a_token_the_history_of_its_own_schemas(
        self, console_api: Postgres
    ) -> None:
        """Hide the changes of a schema that the token does not reach."""
        await seed(console_api)
        await as_token(console_api, "dp_console", ["hr"], database_role=True)

        cursor = await console_api.connection.execute(
            b"SELECT DISTINCT schema_name FROM console.config_history"
        )

        assert await cursor.fetchall() == [("hr",)]

    async def test_a_token_that_may_not_read_the_configuration_sees_no_history(
        self, console_api: Postgres
    ) -> None:
        """Apply the permission and not only the schema."""
        await seed(console_api)
        await as_token(console_api, "dp_api", ["*"], database_role=True)

        assert (
            await scalar(console_api, "SELECT count(*) FROM console.config_history")
            == 0
        )


@pytest.mark.postgres
class TestProxyConfig:
    """console.config() is the one document that the proxy reads."""

    async def test_lists_each_table_with_its_ttl_and_the_revision_of_the_rules(
        self, console_api: Postgres
    ) -> None:
        """Leave out the values that the proxy does not read, and the TTL of a table that has none."""
        await seed(console_api)
        revision = await scalar(console_api, "SELECT value FROM rbac.revision")

        config = await scalar(console_api, "SELECT console.config()")

        assert config == {
            "revision": revision,
            "schemas": {
                "hr": {"tables": [{"name": "p.d.staff"}]},
                "sales": {
                    "tables": [
                        {"name": "p.d.events"},
                        {"name": "p.d.orders", "cache_ttl": 60},
                    ]
                },
            },
        }

    async def test_is_the_document_that_the_proxy_reads(
        self, console_api: Postgres
    ) -> None:
        """Match the golden file that the specs of the proxy check against its schema."""
        await seed(console_api)
        await console_api.connection.execute("UPDATE rbac.revision SET value = 7")

        config = await scalar(console_api, "SELECT console.config()")

        assert config == json.loads(PROXY_CONSOLE_CONFIG.read_text())

    async def test_is_the_same_for_every_token(self, console_api: Postgres) -> None:
        """Give the proxy every schema, whatever the claim of the token that the call carries."""
        await seed(console_api)
        await as_token(console_api, "dp_api", ["hr"], database_role=True)

        config = await scalar(console_api, "SELECT console.config()")

        assert isinstance(config, dict)
        assert sorted(config["schemas"]) == ["hr", "sales"]

    async def test_lists_a_schema_with_no_table_as_an_empty_list(
        self, console_api: Postgres
    ) -> None:
        """Say that the schema exists, so the proxy keeps its cache rules."""
        await add_schema(console_api, "sales", claim="cpf")

        config = await scalar(console_api, "SELECT console.config()")

        assert isinstance(config, dict)
        assert (
            json.dumps(config["schemas"], sort_keys=True) == '{"sales": {"tables": []}}'
        )


@pytest.mark.postgres
class TestProxyScopes:
    """console.scopes() names the grants of each subject, so the proxy shares its cache between equal grants."""

    async def test_subjects_with_the_same_grants_get_the_same_scope(
        self, console_api: Postgres
    ) -> None:
        """Compare the grants as a set: their order and their subject do not matter."""
        await add_policy_schema(
            console_api,
            "sales",
            {
                "alice": [("cras", "1"), ("cras", "2")],
                "bob": [("cras", "2"), ("cras", "1")],
                "carol": [("cras", "1")],
                "dave": [("*", "*")],
                "erin": [("*", "*")],
            },
            "preferred_username",
        )

        config = await scalar(console_api, "SELECT console.config()")

        assert isinstance(config, dict)
        scopes = config["scopes"]
        assert isinstance(scopes, dict)
        assert scopes["alice"] == scopes["bob"]
        assert scopes["dave"] == scopes["erin"]
        assert len({scopes["alice"], scopes["carol"], scopes["dave"]}) == 3
        assert all(len(str(scope)) == 32 for scope in scopes.values())

    async def test_the_grants_of_every_schema_count(
        self, console_api: Postgres
    ) -> None:
        """Give another scope to a subject that has the same grants in one schema and more in another."""
        await add_policy_schema(
            console_api,
            "sales",
            {"alice": [("cras", "1")], "bob": [("cras", "1")]},
            "preferred_username",
        )
        await add_policy_schema(
            console_api, "hr", {"bob": [("cras", "1")]}, "preferred_username"
        )

        config = await scalar(console_api, "SELECT console.config()")

        assert isinstance(config, dict)
        scopes = config["scopes"]
        assert isinstance(scopes, dict)
        assert scopes["alice"] != scopes["bob"]

    async def test_the_scope_changes_with_a_grant(self, console_api: Postgres) -> None:
        """Move the scope of a subject when it gets one more grant."""
        await add_policy_schema(
            console_api, "sales", {"alice": [("cras", "1")]}, "preferred_username"
        )
        before = await scalar(console_api, "SELECT console.scopes() -> 'alice'")

        await console_api.connection.execute(
            "INSERT INTO sales.access_policy VALUES ('alice', 'cras', '2')"
        )

        assert await scalar(console_api, "SELECT console.scopes() -> 'alice'") != before

    async def test_no_scope_when_a_schema_uses_another_claim(
        self, console_api: Postgres
    ) -> None:
        """The proxy keys the cache by the user name, so a schema with another claim must not share entries."""
        await add_policy_schema(
            console_api, "sales", {"alice": [("cras", "1")]}, "preferred_username"
        )
        await add_policy_schema(console_api, "hr", {"alice": [("cras", "1")]}, "cpf")

        config = await scalar(console_api, "SELECT console.config()")

        assert isinstance(config, dict)
        assert "scopes" not in config

    async def test_no_scope_for_a_schema_without_a_policy_table(
        self, console_api: Postgres
    ) -> None:
        """Leave the key out when no schema has a policy yet."""
        await add_schema(
            console_api, "sales", claim="preferred_username", provisioned=False
        )

        config = await scalar(console_api, "SELECT console.config()")

        assert isinstance(config, dict)
        assert "scopes" not in config


@pytest.mark.postgres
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
        } == {"hr": ["p.d.staff"], "sales": ["p.d.events", "p.d.orders"]}

    async def test_a_partitioned_table_keeps_its_settings_through_the_database(
        self, console_api: Postgres
    ) -> None:
        """Carry n, the fallback, the partitioning and the sort from the row to the model."""
        await seed(console_api)

        config = SyncConfig.model_validate_json(
            await read_sync_config(console_api.backend)
        )

        [events] = [t for t in config.schemas["sales"].tables if t.name == "p.d.events"]
        assert isinstance(events, PartitionedTable)
        assert (events.n, events.fallback, events.ducklake.sort) == (
            4,
            True,
            ["dt", "id"],
        )
        partitioning = events.ducklake.partitioning
        assert partitioning is not None
        assert [partition.column for partition in partitioning] == ["dt"]
