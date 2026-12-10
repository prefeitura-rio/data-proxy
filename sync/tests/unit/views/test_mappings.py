import json
import re
from collections.abc import Callable, Mapping

import pytest
from psycopg.sql import Literal
from pydantic import TypeAdapter

import sync.views.mappings as utils
from sync.models import (
    FullTable,
    PartitionedTable,
    RlsRule,
    UnitMapping,
)
from sync.settings import settings
from sync.templates import render_template
from sync.types import TemplateValue


def decoded_mappings(
    mapping: Mapping[str, TemplateValue],
) -> list[dict[str, str | int | None]]:
    """Read the JSON list of unit mappings that the table function passes to rls_where."""
    literal = mapping["rls_mappings"]
    assert isinstance(literal, Literal)
    return TypeAdapter(list[dict[str, str | int | None]]).validate_json(
        literal.as_string(None).strip("'").replace("''", "'")
    )


class TestForeignTableMapping:
    """Foreign tables retain API types and disable unsafe source pushdown."""

    @pytest.mark.parametrize(
        "kind", ["VARIANT", "JSON", "STRUCT(id BIGINT)", "BIGINT[]"]
    )
    def test_nested_columns_use_jsonb(self, kind: str) -> None:
        mapping = utils.foreign_table_mapping(
            "app", FullTable(name="p.d.people"), [("payload", kind)]
        )
        rendered = render_template("postgres/views/create_foreign_table", mapping)
        assert '"payload" jsonb' in rendered
        assert "read_function" in rendered
        assert "ordering 'true'" in rendered
        assert "aggregation 'true'" in rendered

    def test_fallback_tables_keep_order_and_aggregation_local(self) -> None:
        table = PartitionedTable(name="p.d.people", fallback=True)
        rendered = render_template(
            "postgres/views/create_foreign_table",
            utils.foreign_table_mapping("app", table, [("cpf", "BIGINT")]),
        )
        assert "ordering 'false'" in rendered
        assert "aggregation 'false'" in rendered


class TestUniqueKey:
    """The foreign table declares a unique key only when one source can cut the rows and the key is usable."""

    @staticmethod
    def render(
        table: FullTable | PartitionedTable, columns: list[tuple[str, str]]
    ) -> str:
        return render_template(
            "postgres/views/create_foreign_table",
            utils.foreign_table_mapping("app", table, columns),
        )

    def test_a_declared_key_reaches_the_option(self) -> None:
        table = FullTable(name="p.d.people", unique_key="cpf")
        assert "unique_key 'cpf'" in self.render(table, [("cpf", "BIGINT")])

    def test_no_key_writes_no_option(self) -> None:
        table = FullTable(name="p.d.people")
        assert "unique_key" not in self.render(table, [("cpf", "BIGINT")])

    @pytest.mark.parametrize(
        ("columns", "id"),
        [
            pytest.param([("other", "BIGINT")], "unknown column", id="unknown"),
            pytest.param([("cpf", "DOUBLE")], "type outside the protocol", id="double"),
            pytest.param([("cpf", "VARIANT")], "nested type", id="variant"),
        ],
    )
    def test_an_unusable_key_writes_no_option(
        self, columns: list[tuple[str, str]], id: str
    ) -> None:
        table = FullTable(name="p.d.people", unique_key="cpf")
        assert "unique_key" not in self.render(table, columns), id

    def test_a_fallback_table_writes_no_option(self) -> None:
        table = PartitionedTable(name="p.d.people", fallback=True, unique_key="cpf")
        assert "unique_key" not in self.render(table, [("cpf", "BIGINT")])

    def test_a_partitioned_table_without_fallback_keeps_the_key(self) -> None:
        table = PartitionedTable(name="p.d.people", unique_key="cpf")
        assert "unique_key 'cpf'" in self.render(table, [("cpf", "BIGINT")])

    def test_an_empty_key_is_rejected(self) -> None:
        with pytest.raises(ValueError):
            FullTable(name="p.d.people", unique_key="")

    def test_the_key_does_not_change_the_sync_signature(self) -> None:
        with_key = FullTable(name="p.d.people", unique_key="cpf")
        without = FullTable(name="p.d.people")
        assert with_key.config_signature_fields() == without.config_signature_fields()


class TestPredicateType:
    """A source column pushes a predicate only when its type keeps exact semantics in the protocol."""

    @pytest.mark.parametrize(
        ("source", "expected"),
        [
            pytest.param("BIGINT", "bigint", id="bigint"),
            pytest.param("INTEGER", "bigint", id="integer widens to bigint"),
            pytest.param("BOOLEAN", "boolean", id="boolean"),
            pytest.param("DATE", "date", id="date"),
            pytest.param("TIMESTAMP", "timestamp", id="timestamp with microseconds"),
            pytest.param("TIMESTAMPTZ", "timestamptz", id="timestamptz"),
            pytest.param(
                "TIMESTAMP WITH TIME ZONE", "timestamptz", id="timestamptz long name"
            ),
            pytest.param("timestamp", "timestamp", id="lower case"),
            pytest.param("VARCHAR", "text", id="varchar"),
            pytest.param("TEXT", "text", id="text"),
            pytest.param("DECIMAL(18,4)", "numeric", id="decimal of 18 digits"),
            pytest.param("DECIMAL(10,2)", "numeric", id="decimal of 10 digits"),
        ],
    )
    def test_exact_types_push_down(self, source: str, expected: str) -> None:
        assert utils.predicate_type(source) == expected

    @pytest.mark.parametrize(
        "source",
        [
            pytest.param("TIMESTAMP_S", id="seconds keep less precision"),
            pytest.param("TIMESTAMP_MS", id="milliseconds keep less precision"),
            pytest.param("TIMESTAMP_NS", id="nanoseconds reach PostgreSQL as text"),
            pytest.param("TIME", id="time stays local"),
            pytest.param("INTERVAL", id="interval stays local"),
            pytest.param("DECIMAL(19,2)", id="decimal of 19 digits stays local"),
            pytest.param("DECIMAL(38,0)", id="wide decimal stays local"),
            pytest.param("DOUBLE", id="double stays local"),
            pytest.param("VARCHAR[]", id="list of text stays local"),
            pytest.param("UUID", id="uuid has no source mapping yet"),
            pytest.param("BLOB", id="bytea stays local"),
        ],
    )
    def test_other_types_stay_local(self, source: str) -> None:
        assert utils.predicate_type(source) is None


class TestListColumns:
    """The rls rule of a list column."""

    @pytest.mark.parametrize(
        ("duckdb_type", "is_list"),
        [
            pytest.param("VARCHAR[]", True, id="list-of-text"),
            pytest.param("VARCHAR[][]", True, id="nested-list"),
            pytest.param("varchar[]", True, id="lower-case"),
            pytest.param("VARCHAR", False, id="text"),
            pytest.param("STRUCT(a VARCHAR)", False, id="struct"),
            pytest.param("VARCHAR[3]", False, id="fixed-size-array"),
        ],
    )
    def test_tells_a_list_column_from_a_scalar_one(
        self, duckdb_type: str, is_list: bool
    ) -> None:
        """A list column gets the list_has_any predicate in the rls rule."""
        assert utils.is_list(duckdb_type) is is_list

    @pytest.mark.parametrize(
        "duckdb_type",
        [
            pytest.param("VARCHAR[]", id="list-of-text"),
            pytest.param("VARCHAR", id="text"),
        ],
    )
    def test_passes_the_type_of_the_rls_column_to_the_macro(
        self, duckdb_type: str
    ) -> None:
        """The mapping of the table function carries the type, and the macro chooses the predicate."""
        table = FullTable(
            name="p.d.people",
            resolved_source="bigquery",
            rls=[RlsRule(conditions=[UnitMapping(column="area", unit_type="area")])],
        )

        mapping = utils.table_function_mapping(
            "app", table, [("area", duckdb_type)], "sub"
        )

        assert decoded_mappings(mapping) == [
            {"col": "area", "ut": "area", "ty": duckdb_type, "grp": None}
        ]

    @pytest.mark.parametrize(
        ("rls", "expected"),
        [
            pytest.param(
                [{"conditions": [{"column": "a", "unit_type": "x"}]}],
                [("a", "x", "")],
                id="a-rule-of-one-condition-has-no-group",
            ),
            pytest.param(
                [{"column": "a", "unit_type": "x"}],
                [("a", "x", "")],
                id="a-flat-condition-reads-as-a-rule-of-one",
            ),
            pytest.param(
                [
                    {
                        "conditions": [
                            {"column": "a", "unit_type": "x"},
                            {"column": "b", "unit_type": "y"},
                        ]
                    }
                ],
                [("a", "x", "1"), ("b", "y", "1")],
                id="the-conditions-of-a-group-share-a-number",
            ),
            pytest.param(
                [
                    {
                        "conditions": [
                            {"column": "a", "unit_type": "x"},
                            {"column": "b", "unit_type": "y"},
                        ]
                    },
                    {"conditions": [{"column": "c", "unit_type": "z"}]},
                    {
                        "conditions": [
                            {"column": "d", "unit_type": "w"},
                            {"column": "e", "unit_type": "v"},
                        ]
                    },
                ],
                [
                    ("a", "x", "1"),
                    ("b", "y", "1"),
                    ("c", "z", ""),
                    ("d", "w", "2"),
                    ("e", "v", "2"),
                ],
                id="groups-are-numbered-by-position-from-one",
            ),
        ],
    )
    def test_numbers_the_groups_by_position_only_to_render_the_sql(
        self, rls: list[dict[str, object]], expected: list[tuple[str, str, str]]
    ) -> None:
        """The number is internal. It goes to the template and nowhere else."""
        table = FullTable.model_validate(
            {"name": "p.d.people", "resolved_source": "bigquery", "rls": rls}
        )
        columns: list[tuple[str, str]] = [(name, "VARCHAR") for name in "abcde"]

        mapping = utils.table_function_mapping("app", table, columns, "sub")

        assert [
            (
                entry["col"],
                entry["ut"],
                "" if entry["grp"] is None else str(entry["grp"]),
            )
            for entry in decoded_mappings(mapping)
        ] == expected


def render_macro(name: str, *arguments: object) -> str:
    """Render one macro of the serving macros with the arguments of its call."""
    from sync.constants import SQL_DIR
    from sync.templates import jinja_environment

    module = (
        jinja_environment(SQL_DIR).get_template("postgres/macros.sql").make_module()
    )
    macro: Callable[..., object] = getattr(module, name)
    return str(macro(*arguments))


class TestSourceMappings:
    """Source adapter and table function mapping behavior."""

    @pytest.mark.parametrize(
        ("duckdb_type", "exact", "ordered"),
        [
            pytest.param("BIGINT", True, True, id="bigint"),
            pytest.param("INTEGER", True, True, id="integer"),
            pytest.param(
                "HUGEINT", False, True, id="hugeint-overflows-where-numeric-does-not"
            ),
            pytest.param("DECIMAL(18,2)", True, True, id="decimal"),
            pytest.param(
                "DECIMAL(38,0)", False, True, id="wide-decimal-overflows-in-a-sum"
            ),
            pytest.param("DOUBLE", False, True, id="double-differs-in-the-last-digits"),
            pytest.param("FLOAT", False, True, id="float-differs-in-the-last-digits"),
            pytest.param("DATE", False, True, id="date-has-an-order-and-no-sum"),
            pytest.param(
                "TIMESTAMP", False, True, id="timestamp-has-an-order-and-no-sum"
            ),
            pytest.param(
                "TIMESTAMPTZ",
                False,
                False,
                id="timestamptz-offset-is-written-differently",
            ),
            pytest.param("TIMESTAMP_NS", False, False, id="nanoseconds-are-text"),
            pytest.param("VARCHAR", False, False, id="text-sorts-by-collation"),
            pytest.param("BOOLEAN", False, False, id="boolean-has-no-order-here"),
            pytest.param("STRUCT(id BIGINT)", False, False, id="json"),
        ],
    )
    def test_marks_the_types_that_sum_average_min_and_max_may_run_in_duckdb(
        self, duckdb_type: str, exact: bool, ordered: bool
    ) -> None:
        """Sum and average run only on a type where DuckDB gives the number that PostgreSQL gives. Min and max also run on a date and a timestamp."""
        column = utils.function_columns([("c", duckdb_type)], raw_json=True)[0]

        assert column["exact_numeric"] is exact
        assert column["ordered"] is ordered

    @pytest.mark.parametrize("duckdb_type", ["STRUCT(id BIGINT)", "VARIANT"])
    def test_marks_nested_columns_as_json(self, duckdb_type: str) -> None:
        """The table function returns nested columns as text, and the boundary view converts them to jsonb."""
        columns = utils.function_columns(
            [("payload", duckdb_type), ("count", "BIGINT")],
            raw_json=False,
        )

        assert columns[0]["is_json"] is True
        assert columns[0]["pg_type"] == "text"
        assert columns[0]["return_type"] == "text"
        assert columns[0]["countable"] is False
        assert columns[1]["is_json"] is False
        assert columns[1]["pg_type"] == "bigint"

    @pytest.mark.parametrize(
        "duckdb_type",
        [
            pytest.param("JSON", id="json"),
            pytest.param("VARIANT", id="variant"),
            pytest.param(" variant ", id="variant-normalized"),
            pytest.param("STRUCT(id BIGINT)", id="struct"),
            pytest.param("BIGINT[]", id="list"),
            pytest.param("VARCHAR[]", id="list-of-text"),
            pytest.param("MAP(VARCHAR, BIGINT)", id="map"),
            pytest.param("INTEGER[3]", id="array"),
            pytest.param("UNION(a INTEGER, b VARCHAR)", id="union"),
        ],
    )
    def test_marks_every_json_and_nested_type_as_json(self, duckdb_type: str) -> None:
        """Every nested type reaches the boundary view as JSON text, so the view can convert it."""
        assert utils.is_nested_or_json(duckdb_type) is True

    @pytest.mark.parametrize(
        "duckdb_type",
        [
            pytest.param("JSON", id="json"),
            pytest.param("VARIANT", id="variant"),
            pytest.param("STRUCT(id BIGINT)", id="struct"),
            pytest.param("BIGINT[]", id="list"),
            pytest.param("MAP(VARCHAR, BIGINT)", id="map"),
        ],
    )
    def test_converts_every_nested_column_to_jsonb_in_the_boundary_view(
        self, duckdb_type: str
    ) -> None:
        """A client and a JSON path in PostgREST see jsonb, as on a native table."""
        mapping = utils.boundary_view_mapping("app", "t", "t_fn", [("c", duckdb_type)])

        assert mapping["columns"] == ['"c"::jsonb AS "c"']

    @pytest.mark.parametrize(
        ("duckdb_type", "expected"),
        [
            pytest.param("BIGINT", "bigint", id="bigint"),
            pytest.param("INTEGER", "bigint", id="integer"),
            pytest.param("DATE", "date", id="date"),
            pytest.param("BOOLEAN", "boolean", id="boolean"),
            pytest.param("VARCHAR", "text", id="text"),
            pytest.param("DECIMAL(18,2)", "numeric", id="decimal"),
            pytest.param("DECIMAL(38,0)", "numeric", id="wide-decimal"),
            pytest.param("DOUBLE", "double precision", id="double"),
            pytest.param("FLOAT", "double precision", id="float"),
            pytest.param("REAL", "double precision", id="real"),
            pytest.param("TIMESTAMP", "timestamp", id="timestamp"),
            pytest.param("TIMESTAMP WITH TIME ZONE", "timestamptz", id="timestamptz"),
            pytest.param("TIMESTAMPTZ", "timestamptz", id="timestamptz-short-name"),
            pytest.param(
                "TIMESTAMP_NS", "text", id="nanoseconds-would-lose-three-digits"
            ),
            pytest.param("TIMESTAMP_MS", "timestamp", id="milliseconds"),
            pytest.param("TIMESTAMP_S", "timestamp", id="seconds"),
            pytest.param("INTERVAL", "text", id="interval"),
        ],
    )
    def test_keeps_the_type_of_a_scalar_column(
        self, duckdb_type: str, expected: str
    ) -> None:
        """A decimal and a float keep a numeric type, so PostgreSQL compares and sums them as numbers."""
        assert utils.return_type_for(duckdb_type) == expected

    def test_asks_duckdb_for_valid_json_of_every_nested_column(self) -> None:
        """DuckDB prints a STRUCT as {'a': 1} and a LIST as [t1, x], which PostgreSQL rejects as json. to_json prints valid JSON."""
        columns = utils.function_columns(
            [
                ("doc", "STRUCT(a BIGINT)"),
                ("tags", "VARCHAR[]"),
                ("payload", "VARIANT"),
                ("n", "BIGINT"),
            ],
            raw_json=True,
        )

        sql = render_macro("duckdb_query_select", columns, "duckdb_view")

        assert 'CAST(to_json("doc") AS VARCHAR) AS "doc"' in sql
        assert 'CAST(to_json("tags") AS VARCHAR) AS "tags"' in sql
        assert 'CAST(to_json("payload") AS VARCHAR) AS "payload"' in sql
        assert 'to_json("n")' not in sql

    @pytest.mark.parametrize(
        ("duckdb_type", "sortable"),
        [
            pytest.param("BIGINT", True, id="bigint"),
            pytest.param("INTEGER", True, id="integer"),
            pytest.param("DATE", True, id="date"),
            pytest.param("BOOLEAN", True, id="boolean"),
            pytest.param("VARCHAR", False, id="text-sorts-by-collation"),
            pytest.param("DOUBLE", False, id="double-reaches-postgresql-as-text"),
            pytest.param("TIMESTAMP", False, id="timestamp-reaches-postgresql-as-text"),
            pytest.param("STRUCT(id BIGINT)", False, id="json"),
            pytest.param("INTERVAL", False, id="interval"),
        ],
    )
    def test_marks_the_columns_that_both_engines_sort_the_same_way(
        self, duckdb_type: str, sortable: bool
    ) -> None:
        """Mark a column sortable only when PostgreSQL receives a bigint, a date, or a boolean."""
        columns = utils.function_columns([("c", duckdb_type)], raw_json=True)

        assert columns[0]["sortable"] is sortable

    @pytest.mark.parametrize(
        ("table", "fallback_names", "rls_columns"),
        [
            pytest.param(
                FullTable(name="p.d.people", resolved_source="bigquery"),
                [],
                [],
                id="local",
            ),
            pytest.param(
                PartitionedTable(
                    name="p.d.people", resolved_source="bigquery", fallback=True
                ),
                ["bigquery"],
                [],
                id="bq",
            ),
            pytest.param(
                FullTable(
                    name="p.d.people",
                    resolved_source="bigquery",
                    rls=[
                        RlsRule(
                            conditions=[UnitMapping(column="unit_id", unit_type="unit")]
                        )
                    ],
                ),
                [],
                ["unit_id"],
                id="rls",
            ),
        ],
    )
    def test_passes_the_fallback_the_row_rules_and_the_claim_to_the_table_function(
        self,
        table: FullTable | PartitionedTable,
        fallback_names: list[str],
        rls_columns: list[str],
    ) -> None:
        """Name the fallback sources, list the columns of the row rules, and name the claim setting."""
        mapping = utils.table_function_mapping(
            "app", table, [("unit_id", "VARCHAR")], "sub"
        )

        fallbacks_value = mapping["fallback_sources"]
        assert isinstance(fallbacks_value, list)
        assert [
            f["name"] for f in fallbacks_value if isinstance(f, dict)
        ] == fallback_names
        rls_value = mapping["rls_mappings"]
        assert isinstance(rls_value, Literal)
        assert [
            entry["col"]
            for entry in TypeAdapter(list[dict[str, str | int | None]]).validate_json(
                rls_value.as_string(None).strip("'")
            )
        ] == rls_columns
        assert "has_rls" not in mapping
        assert mapping["claim_setting"] == Literal("app.claim_sub")


class TestAggregateFunction:
    """The aggregate function of a table has a name that PostgreSQL keeps whole."""

    @pytest.mark.parametrize(
        ("duckdb_type", "groupable"),
        [
            pytest.param("VARCHAR", True, id="text"),
            pytest.param("BIGINT", True, id="bigint"),
            pytest.param("INTEGER", True, id="integer"),
            pytest.param("DATE", True, id="date"),
            pytest.param("BOOLEAN", True, id="boolean"),
            pytest.param("varchar", True, id="text-in-lower-case"),
            pytest.param("DOUBLE", False, id="double-reaches-postgresql-as-text"),
            pytest.param(
                "DECIMAL(18,3)", False, id="decimal-reaches-postgresql-as-text"
            ),
            pytest.param("SMALLINT", False, id="smallint-reaches-postgresql-as-text"),
            pytest.param("TIMESTAMP", False, id="timestamp-reaches-postgresql-as-text"),
            pytest.param("STRUCT(id BIGINT)", False, id="json"),
        ],
    )
    def test_marks_the_types_that_a_group_by_gives_as_the_table_does(
        self, duckdb_type: str, groupable: bool
    ) -> None:
        """Mark a column groupable only when DuckDB and the table function give the same value."""
        columns = utils.function_columns([("c", duckdb_type)], raw_json=True)

        assert columns[0]["groupable"] is groupable

    def test_maps_the_columns_of_a_table_for_the_generic_functions(self) -> None:
        """Keep the flags that the generic functions read, so they never read a column type again."""
        columns = [
            ("id", "BIGINT"),
            ("name", "VARCHAR"),
            ("amount", "DECIMAL(18,2)"),
            ("ratio", "DOUBLE"),
            ("stamp", "TIMESTAMP"),
            ("doc", "JSON"),
        ]

        meta = {entry["name"]: entry for entry in utils.meta_columns(columns)}

        assert {
            name: (
                entry["groupable"],
                entry["countable"],
                entry["exact_numeric"],
                entry["ordered"],
                entry["timestamp"],
            )
            for name, entry in meta.items()
        } == {
            "id": (True, True, True, True, False),
            "name": (True, True, False, False, False),
            "amount": (False, True, True, True, False),
            "ratio": (False, True, False, True, False),
            "stamp": (False, True, False, True, True),
            "doc": (False, False, False, False, False),
        }

    def test_maps_the_row_of_meta(self) -> None:
        """The row carries the scope, the claim setting, the cap and the rules, as the generic functions read them."""
        table = FullTable(
            name="p.d.people",
            resolved_source="bigquery",
            rls=[RlsRule(conditions=[UnitMapping(column="unit_id", unit_type="unit")])],
        )

        mapping = utils.meta_mapping(
            "p__d", table, [("unit_id", "VARCHAR"), ("qty", "BIGINT")], "email"
        )

        assert mapping["claim_setting"].as_string(None) == "'app.claim_email'"  # type: ignore[union-attr]
        assert mapping["scope_path"].as_string(None) == "'p.d.people'"  # type: ignore[union-attr]
        assert mapping["max_rows"] == str(settings.AGGREGATE_MAX_ROWS)
        assert json.loads(mapping["rls_mappings"].as_string(None).strip("'")) == [  # type: ignore[union-attr]
            {"col": "unit_id", "ut": "unit", "ty": "VARCHAR", "grp": None}
        ]

    @pytest.mark.parametrize(
        ("table", "template", "mapping_function", "as_list"),
        [
            pytest.param(
                FullTable(
                    name="p.d.people",
                    resolved_source="bigquery",
                    rls=[
                        RlsRule(
                            conditions=[UnitMapping(column="unit_id", unit_type="unit")]
                        )
                    ],
                ),
                "postgres/views/create_function",
                utils.table_function_mapping,
                True,
                id="table-without-fallback",
            ),
            pytest.param(
                PartitionedTable(
                    name="p.d.people",
                    resolved_source="bigquery",
                    fallback=True,
                    rls=[
                        RlsRule(
                            conditions=[UnitMapping(column="unit_id", unit_type="unit")]
                        )
                    ],
                ),
                "postgres/views/create_function",
                utils.table_function_mapping,
                False,
                id="table-with-fallback",
            ),
        ],
    )
    def test_passes_the_grants_to_duckdb_as_a_list_when_only_duckdb_reads_them(
        self,
        table: FullTable | PartitionedTable,
        template: str,
        mapping_function: Callable[..., dict[str, TemplateValue] | None],
        as_list: bool,
    ) -> None:
        """A list of 2,000 literals in an IN costs DuckDB about 150 ms, and the same list in a subquery about 40 ms. A fallback source cannot read the list, so its table keeps the literals."""
        columns = [("unit_id", "VARCHAR"), ("qty", "BIGINT")]
        mapping = mapping_function("app", table, columns, "sub")
        assert mapping is not None

        sql = render_template(template, mapping)

        call = re.search(r"rls_where\((?P<arguments>.+?)\n\s*\);", sql, re.DOTALL)
        assert call is not None
        assert call.group("arguments").rstrip().endswith(str(as_list).lower())


@pytest.mark.parametrize("claim", ["sub'", "sub', true); PERFORM pg_sleep(60); --"])
def test_quotes_legacy_claims_without_quoting_json_values(claim: str) -> None:
    """Quoted legacy values remain SQL data, and the JSON mappings keep their original strings."""
    unit_type = "unit'legacy"
    condition = UnitMapping.model_construct(column="unit_id", unit_type=unit_type)
    table = FullTable(
        name="p.d.people",
        resolved_source="bigquery",
        rls=[RlsRule(conditions=[condition])],
    )
    mapping = utils.table_function_mapping(
        "app", table, [("unit_id", "VARCHAR")], claim
    )

    rendered = render_template("postgres/views/create_function", mapping)

    literal = Literal(f"app.claim_{claim}").as_string(None)
    assert f"current_setting({literal}, true)" in rendered
    assert decoded_mappings(mapping) == [
        {"col": "unit_id", "ut": unit_type, "ty": "VARCHAR", "grp": None}
    ]
