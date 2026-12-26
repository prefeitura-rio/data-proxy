"""data_proxy.access(regclass): the token check, the policy as data, the sources and the snapshot."""

import json
from collections.abc import Mapping, Sequence
from typing import Final

import psycopg
import pytest
from psycopg.sql import SQL, Identifier, Literal
from psycopg.types.json import Jsonb

from sync.models import Strategy, TableState
from sync.sources.partitions import RangeSelection, RemainderSelection
from sync.views.mappings import scope_path
from tests.constants import ROUTED_TABLE
from tests.fixtures.types import Postgres
from tests.helpers.access import act_as_token
from tests.helpers.core import scalar, set_setting
from tests.helpers.state import partition, partitioned, put_state

INSUFFICIENT: Final = "42501"
UNIT: Final = [{"col": "unit_id", "ut": "unit", "ty": "VARCHAR", "grp": None}]
FULL: Final = TableState(strategy=Strategy.FULL, signature="s")
ALL: Final = [{"type": "all"}]
ONE_RANGE: Final = {"type": "number", "lower": "1", "upper": "10", "bounds": "[)"}


async def seed_table(
    pg: Postgres,
    *,
    rules: Sequence[Mapping[str, str | int | None]] | None = None,
    fallbacks: tuple[str, ...] = (),
) -> str:
    """Create a backend foreign table and its meta row. Return the quoted table name."""
    schema = pg.namespace.schema
    await pg.connection.execute(
        SQL("CREATE SERVER {} FOREIGN DATA WRAPPER pg_data_proxy").format(
            Identifier(schema)
        )
    )
    await pg.connection.execute(
        SQL(
            "CREATE FOREIGN TABLE {}.t (unit_id text, qty bigint) SERVER {} OPTIONS (backends {})"
        ).format(
            Identifier(schema),
            Identifier(schema),
            Literal(",".join(("duckdb:ducklake", *fallbacks))),
        )
    )
    await pg.connection.execute(
        "INSERT INTO data_proxy.meta (schema_name, table_name, source_table, scope_path, claim_setting, "
        "settings, column_names, rls_mappings, backends) "
        "VALUES (%s, 't', %s, %s, 'app.claim_sub', jsonb_build_object('data_path','s3://unused'), %s, %s, %s)",
        (
            schema,
            ROUTED_TABLE,
            scope_path(schema, "t"),
            ["unit_id", "qty"],
            Jsonb(UNIT if rules is None else rules),
            Jsonb(
                [{"backend": "duckdb", "source": "ducklake", "coverage": "synced"}]
                + [{"backend": name} for name in fallbacks]
            ),
        ),
    )
    return f'"{schema}".t'


async def grant(
    pg: Postgres,
    *,
    subject: str = "u",
    unit_type: str = "unit",
    unit_id: str | None = None,
    value_range: dict[str, str] | None = None,
    scope: str | None = None,
) -> None:
    """Insert one grant. The scope is the schema of the test unless the test gives another."""
    await pg.connection.execute(
        "INSERT INTO access.policies (subject, scope, unit_type, unit_id, range) VALUES (%s, %s::ltree, %s, %s, %s)",
        (
            subject,
            scope_path(pg.namespace.schema) if scope is None else scope,
            unit_type,
            unit_id,
            None if value_range is None else Jsonb(value_range),
        ),
    )


async def become(
    pg: Postgres, *, subject: str = "u", schemas: str | None = None
) -> None:
    """Act as the subject with a token of the role dp_api for the schemas."""
    await set_setting(pg, "app.claim_sub", subject)
    await act_as_token(
        pg, "dp_api", pg.namespace.schema if schemas is None else schemas
    )


async def entries(pg: Postgres, table: str) -> list[tuple[str, object, object, object]]:
    cursor = await pg.connection.execute(
        "SELECT source, include, exclude, policy FROM data_proxy.access(%s::regclass)",
        (table,),
    )
    return await cursor.fetchall()


async def refusal(pg: Postgres, table: str) -> str | None:
    with pytest.raises(psycopg.Error) as error:
        await entries(pg, table)
    await pg.connection.rollback()
    return error.value.sqlstate


class TestToken:
    """The first step: the token and the schema."""

    async def test_a_token_without_read_api_is_refused(
        self, postgres: Postgres, rbac: Postgres
    ) -> None:
        """A role that does not hold read_api reads no table."""
        table = await seed_table(postgres)
        await set_setting(postgres, "app.claim_sub", "u")
        await act_as_token(postgres, "dp_nobody", postgres.namespace.schema)

        assert await refusal(postgres, table) == INSUFFICIENT

    async def test_a_token_for_another_schema_is_refused(
        self, postgres: Postgres, rbac: Postgres
    ) -> None:
        """A schema outside the claim of the token raises an error and does not return an empty answer."""
        table = await seed_table(postgres)
        await grant(postgres, unit_id="u1")
        await become(postgres, schemas="default__elsewhere")

        assert await refusal(postgres, table) == INSUFFICIENT

    async def test_a_table_without_meta_looks_like_a_refused_one(
        self, postgres: Postgres, rbac: Postgres
    ) -> None:
        """An unknown table and a refused table give the same error, so the error tells nothing."""
        await postgres.connection.execute(
            f'CREATE TABLE "{postgres.namespace.schema}".bare (id int)'.encode()
        )
        await become(postgres)

        assert (
            await refusal(postgres, f'"{postgres.namespace.schema}".bare')
            == INSUFFICIENT
        )


class TestPolicy:
    """The second step: the row policy as data."""

    @pytest.mark.parametrize(
        ("grants", "rules", "expected"),
        [
            pytest.param([], None, None, id="no-grant"),
            pytest.param(
                [{"unit_id": "u1"}],
                [],
                None,
                id="grant-but-no-rule",
            ),
            pytest.param(
                [{"unit_id": "u1"}],
                None,
                {
                    "any_of": [
                        {
                            "all_of": [
                                {
                                    "column": "unit_id",
                                    "type": "VARCHAR",
                                    "values": ["u1"],
                                }
                            ]
                        }
                    ]
                },
                id="one-unit",
            ),
            pytest.param(
                [
                    {"unit_id": "u2"},
                    {"unit_id": "u1"},
                    {"unit_id": "u1", "scope": "default"},
                ],
                None,
                {
                    "any_of": [
                        {
                            "all_of": [
                                {
                                    "column": "unit_id",
                                    "type": "VARCHAR",
                                    "values": ["u1", "u2"],
                                }
                            ]
                        }
                    ]
                },
                id="units-sorted-and-unique",
            ),
            pytest.param(
                [{"value_range": ONE_RANGE, "unit_type": "unit"}],
                None,
                {
                    "any_of": [
                        {
                            "all_of": [
                                {
                                    "column": "unit_id",
                                    "type": "VARCHAR",
                                    "ranges": [ONE_RANGE],
                                }
                            ]
                        }
                    ]
                },
                id="one-range",
            ),
            pytest.param(
                [{"unit_id": "u1"}, {"value_range": ONE_RANGE}],
                None,
                {
                    "any_of": [
                        {
                            "all_of": [
                                {
                                    "column": "unit_id",
                                    "type": "VARCHAR",
                                    "values": ["u1"],
                                    "ranges": [ONE_RANGE],
                                }
                            ]
                        }
                    ]
                },
                id="unit-and-range-on-one-column",
            ),
            pytest.param(
                [{"unit_type": "*", "unit_id": "*"}],
                None,
                {"all": True},
                id="wildcard-grant",
            ),
            pytest.param(
                [{"unit_id": "u1", "subject": "someone-else"}],
                None,
                None,
                id="grant-of-another-subject",
            ),
            pytest.param(
                [{"unit_id": "u1", "scope": "default.other"}],
                None,
                None,
                id="grant-of-another-scope",
            ),
            pytest.param(
                [{"unit_id": "u1", "scope": "default"}],
                None,
                {
                    "any_of": [
                        {
                            "all_of": [
                                {
                                    "column": "unit_id",
                                    "type": "VARCHAR",
                                    "values": ["u1"],
                                }
                            ]
                        }
                    ]
                },
                id="grant-of-the-project-covers-the-table",
            ),
        ],
    )
    async def test_the_policy_of_a_subject(
        self,
        postgres: Postgres,
        rbac: Postgres,
        grants: list[dict[str, object]],
        rules: Sequence[Mapping[str, str | int | None]] | None,
        expected: dict[str, object] | None,
    ) -> None:
        """No policy gives no row. A policy is data and never SQL text."""
        table = await seed_table(postgres, rules=rules)
        await put_state(postgres, ROUTED_TABLE, FULL)
        for item in grants:
            await grant(postgres, **item)  # type: ignore[arg-type]
        await become(postgres)

        rows = await entries(postgres, table)

        assert [row[3] for row in rows] == ([] if expected is None else [expected])

    async def test_a_token_for_the_whole_schema_reads_every_row(
        self, postgres: Postgres, rbac: Postgres
    ) -> None:
        """A token with the schema claim * needs no grant."""
        table = await seed_table(postgres)
        await put_state(postgres, ROUTED_TABLE, FULL)
        await become(postgres, schemas="*")

        assert [row[3] for row in await entries(postgres, table)] == [{"all": True}]

    async def test_a_group_needs_a_grant_on_every_rule(
        self, postgres: Postgres, rbac: Postgres
    ) -> None:
        """Rules of one group are ANDed, so one missing grant drops the group. Groups are ORed."""
        rules = [
            {"col": "unit_id", "ut": "unit", "ty": "VARCHAR", "grp": 1},
            {"col": "qty", "ut": "quantity", "ty": "BIGINT", "grp": 1},
            {"col": "unit_id", "ut": "owner", "ty": "VARCHAR", "grp": 2},
        ]
        table = await seed_table(postgres, rules=rules)
        await put_state(postgres, ROUTED_TABLE, FULL)
        await grant(postgres, unit_id="u1")
        await grant(postgres, unit_type="owner", unit_id="o1")
        await become(postgres)

        only_one_rule = await entries(postgres, table)
        await grant(postgres, unit_type="quantity", unit_id="7")
        both_rules = await entries(postgres, table)

        assert [row[3] for row in only_one_rule] == [
            {
                "any_of": [
                    {
                        "all_of": [
                            {"column": "unit_id", "type": "VARCHAR", "values": ["o1"]}
                        ]
                    }
                ]
            }
        ]
        assert [row[3] for row in both_rules] == [
            {
                "any_of": [
                    {
                        "all_of": [
                            {"column": "qty", "type": "BIGINT", "values": ["7"]},
                            {"column": "unit_id", "type": "VARCHAR", "values": ["u1"]},
                        ]
                    },
                    {
                        "all_of": [
                            {"column": "unit_id", "type": "VARCHAR", "values": ["o1"]}
                        ]
                    },
                ]
            }
        ]

    async def test_the_policy_is_read_for_each_call(
        self, postgres: Postgres, rbac: Postgres
    ) -> None:
        """Two subjects on one connection get two policies. Nothing stays between calls."""
        table = await seed_table(postgres)
        await put_state(postgres, ROUTED_TABLE, FULL)
        await grant(postgres, subject="a", unit_id="ua")
        await grant(postgres, subject="b", unit_id="ub")

        await become(postgres, subject="a")
        first = [row[3] for row in await entries(postgres, table)]
        await become(postgres, subject="b")
        second = [row[3] for row in await entries(postgres, table)]

        assert first[0]["any_of"][0]["all_of"][0]["values"] == ["ua"]  # type: ignore[index]
        assert second[0]["any_of"][0]["all_of"][0]["values"] == ["ub"]  # type: ignore[index]


def ranges(*pairs: tuple[int, int]) -> TableState:
    """A partitioned table with one integer range per pair."""
    return TableState(
        strategy=Strategy.PARTITIONED,
        signature="signature",
        partitions={
            str(low): partition(
                str(low),
                RangeSelection(
                    partition_id=str(low), column="cpf", lower=low, upper=high
                ),
            )
            for low, high in pairs
        },
    )


REMAINDER: Final = TableState(
    strategy=Strategy.PARTITIONED,
    signature="signature",
    partitions={
        "r": partition("r", RemainderSelection(column="cpf", start=100, end=200)),
    },
)


class TestSources:
    """Steps 3 to 5: the sources, their slices and the snapshot."""

    @pytest.mark.parametrize(
        ("state", "fallbacks", "expected"),
        [
            pytest.param(FULL, (), [("ducklake", ALL, [], None)], id="full-table"),
            pytest.param(
                FULL,
                ("bigquery",),
                [("ducklake", ALL, [], None)],
                id="full-table-leaves-nothing-for-the-fallback",
            ),
            pytest.param(
                None,
                ("bigquery",),
                [("bigquery", ALL, [], None)],
                id="unpublished-table-goes-to-the-fallback",
            ),
            pytest.param(
                partitioned(23, 25),
                (),
                [
                    (
                        "ducklake",
                        [
                            {
                                "type": "range",
                                "column": "date",
                                "lower": "2026-09-23",
                                "upper": "2026-09-24",
                            },
                            {
                                "type": "range",
                                "column": "date",
                                "lower": "2026-09-25",
                                "upper": "2026-09-26",
                            },
                        ],
                        [],
                        None,
                    )
                ],
                id="partitions-as-selections",
            ),
            pytest.param(
                ranges((10, 20)),
                ("bigquery",),
                [
                    (
                        "ducklake",
                        [
                            {
                                "type": "range",
                                "column": "cpf",
                                "lower": "10",
                                "upper": "20",
                            }
                        ],
                        [],
                        None,
                    ),
                    (
                        "bigquery",
                        ALL,
                        [
                            {
                                "type": "range",
                                "column": "cpf",
                                "lower": "10",
                                "upper": "20",
                            }
                        ],
                        None,
                    ),
                ],
                id="the-fallback-excludes-what-ducklake-holds",
            ),
            pytest.param(
                REMAINDER,
                ("bigquery",),
                [
                    (
                        "ducklake",
                        [
                            {
                                "type": "remainder",
                                "column": "cpf",
                                "start": "100",
                                "end": "200",
                            }
                        ],
                        [],
                        None,
                    ),
                    (
                        "bigquery",
                        ALL,
                        [
                            {
                                "type": "remainder",
                                "column": "cpf",
                                "start": "100",
                                "end": "200",
                            }
                        ],
                        None,
                    ),
                ],
                id="remainder-selection",
            ),
            pytest.param(
                partitioned(),
                ("bigquery",),
                [("bigquery", ALL, [], None)],
                id="no-partition-holds-nothing",
            ),
            pytest.param(
                FULL,
                ("bigquery", "other"),
                [("ducklake", ALL, [], None)],
                id="two-fallbacks-full-table",
            ),
            pytest.param(
                None,
                ("bigquery", "other"),
                [("bigquery", ALL, [], None)],
                id="the-second-fallback-never-runs",
            ),
        ],
    )
    async def test_the_sources_of_a_table(
        self,
        postgres: Postgres,
        rbac: Postgres,
        state: TableState | None,
        fallbacks: tuple[str, ...],
        expected: list[tuple[str, object, object, int | None]],
    ) -> None:
        """DuckLake first, then the first fallback with the rows that DuckLake lacks."""
        table = await seed_table(postgres, fallbacks=fallbacks)
        await put_state(postgres, ROUTED_TABLE, state)
        await grant(postgres, subject="u", unit_type="*", unit_id="*")
        await become(postgres)

        rows = await entries(postgres, table)

        assert [(row[0], row[1], row[2]) for row in rows] == [
            item[:3] for item in expected
        ]
        assert {json.dumps(row[3]) for row in rows} <= {'{"all": true}'}

    async def test_a_table_without_data_and_without_fallback_is_not_found(
        self, postgres: Postgres, rbac: Postgres
    ) -> None:
        """Nothing holds the rows, so the answer is PT404."""
        table = await seed_table(postgres)
        await put_state(postgres, ROUTED_TABLE, None)
        await grant(postgres, unit_type="*", unit_id="*")
        await become(postgres)

        assert await refusal(postgres, table) == "PT404"

    async def test_a_policy_that_returns_no_row_hides_the_sources(
        self, postgres: Postgres, rbac: Postgres
    ) -> None:
        """A subject without grants gets no entry, so no backend is called."""
        table = await seed_table(postgres, fallbacks=("bigquery",))
        await put_state(postgres, ROUTED_TABLE, FULL)
        await become(postgres)

        assert await entries(postgres, table) == []


class TestGenericCoverage:
    async def test_synced_coverage_does_not_depend_on_backend_or_source_names(
        self, postgres: Postgres, rbac: Postgres
    ) -> None:
        table = await seed_table(postgres, fallbacks=("crm",))
        await postgres.connection.execute(
            SQL(
                "ALTER FOREIGN TABLE {}.t OPTIONS (SET backends 'lake:archive,crm')"
            ).format(postgres.namespace.identifier)
        )
        await postgres.connection.execute(
            "UPDATE data_proxy.meta SET backends=%s WHERE schema_name=%s AND table_name='t'",
            (
                Jsonb(
                    [
                        {"backend": "lake", "source": "archive", "coverage": "synced"},
                        {"backend": "crm"},
                    ]
                ),
                postgres.namespace.schema,
            ),
        )
        await put_state(postgres, ROUTED_TABLE, ranges((10, 20)))
        await grant(postgres, unit_type="*", unit_id="*")
        await become(postgres)
        result = await entries(postgres, table)
        assert [row[0] for row in result] == ["archive", "crm"]
        assert result[0][1] == result[1][2]
        assert result[0][2] == []
        assert result[1][1] == ALL


class TestGrants:
    """The function is for the extension owner only."""

    @pytest.mark.parametrize("role", ["dp_api", "anon", "public"])
    async def test_no_request_role_runs_it(self, postgres: Postgres, role: str) -> None:
        """The core calls it as the owner. A request role sees every policy through it, so it holds no EXECUTE."""
        assert (
            await scalar(
                postgres,
                "SELECT has_function_privilege(%s, 'data_proxy.access(regclass)', 'EXECUTE')",
                role,
            )
            is False
        )
