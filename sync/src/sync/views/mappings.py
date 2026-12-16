"""Column and mapping helpers for source view generation."""

import json
import re
from collections.abc import Mapping, Sequence
from typing import TYPE_CHECKING, Final, cast

from psycopg.sql import Identifier, Literal
from pydantic import JsonValue

from sync.ducklake import data_path
from sync.executor import Executor
from sync.models import RlsRule, TableConfig, UnitMapping
from sync.schema import schema as app_schema
from sync.sources.registry import sources
from sync.types import DescribeRow
from sync.utils import json_digest

if TYPE_CHECKING:
    from psycopg.rows import TupleRow

    from sync.postgres import Postgres
    from sync.types import PostgresParams, TemplateValue


def is_nested_or_json(duckdb_type: str) -> bool:
    """Return true for JSON, VARIANT and nested values: structs, maps, unions and lists.

    DuckDB names a list `BIGINT[]` and a fixed-size array `INTEGER[3]`, so a type that ends in `]` is nested too.
    """
    upper = duckdb_type.strip().upper()
    return upper.startswith(
        ("STRUCT", "MAP", "UNION", "ARRAY", "LIST", "JSON", "VARIANT")
    ) or upper.endswith("]")


def is_list(duckdb_type: str) -> bool:
    """Return true when the DuckDB type is a list, such as `VARCHAR[]`."""
    return duckdb_type.endswith("[]")


def flatten_rules(rls: list[RlsRule]) -> list[tuple[UnitMapping, str]]:
    """Return each condition with the number of its group, or the empty text for a rule of one condition.

    The number is the position of the group among the groups, from 1. Only the template reads it.
    """
    flat: list[tuple[UnitMapping, str]] = []
    number = 0

    for rule in rls:
        if len(rule.conditions) > 1:
            number += 1
            flat.extend((condition, str(number)) for condition in rule.conditions)
        else:
            flat.append((rule.conditions[0], ""))

    return flat


def rls_mapping_entries(
    rls: list[RlsRule], columns: list[tuple[str, str]]
) -> list[dict[str, TemplateValue]]:
    """Return the rls mappings with the DuckDB type of each column, which the macro uses to choose the predicate.

    A list column matches a grant when one of its values equals the unit id, so only a list of text can work.
    """
    types = dict(columns)
    entries: list[dict[str, TemplateValue]] = []

    for mapping, group in flatten_rules(rls):
        if mapping.column not in types:
            raise ValueError(
                f"The rls column {mapping.column!r} is not a column of the source table"
            )

        duckdb_type = types[mapping.column]

        if is_list(duckdb_type) and duckdb_type.upper() != "VARCHAR[]":
            raise ValueError(
                f"Column {mapping.column!r} has type {duckdb_type}, but a list column with an rls rule must be VARCHAR[]"
            )

        entries.append(
            {
                "column": mapping.column,
                "unit_type": mapping.unit_type,
                "duckdb_type": duckdb_type.upper(),
                "group": group,
            }
        )

    return entries


def rls_mappings_json(
    entries: Sequence[Mapping[str, TemplateValue]],
) -> list[dict[str, str | int | None]]:
    """Return the unit mappings in the shape that `rls_where` reads: the column, the unit type, the type and the group.

    The table function and the generic functions both pass this list, so the row policy has one input and one function.
    """
    return [
        {
            "col": str(entry["column"]),
            "ut": str(entry["unit_type"]),
            "ty": str(entry["duckdb_type"]),
            "grp": None if entry["group"] == "" else int(str(entry["group"])),
        }
        for entry in entries
    ]


WHOLE_NUMBER_TYPES: Final = frozenset({"INTEGER", "INT", "BIGINT"})
FLOATING_POINT_TYPES: Final = frozenset({"DOUBLE", "FLOAT", "REAL"})
TIMESTAMP_TYPES: Final = frozenset({"TIMESTAMP", "TIMESTAMP_MS", "TIMESTAMP_S"})
TIMESTAMP_TZ_TYPES: Final = frozenset({"TIMESTAMPTZ", "TIMESTAMP WITH TIME ZONE"})


def pg_scalar_type(duckdb_type: str) -> str:
    """Return the PostgreSQL scalar type for one DuckDB column type.

    A decimal and a floating point value keep a numeric type, so PostgreSQL compares, sums and orders them as numbers.
    A timestamp keeps a timestamp type, so PostgreSQL orders it by time and not by the text of the time.
    A nanosecond timestamp stays text, because PostgreSQL keeps microseconds and a cast would merge two values
    that differ in the last three digits.
    """
    upper = duckdb_type.upper()
    base = upper.split("(")[0].strip()
    match base:
        case "DATE" | "BOOLEAN":
            return base.lower()
        case t if t in WHOLE_NUMBER_TYPES:
            return "bigint"
        case "DECIMAL" | "NUMERIC":
            return "numeric"
        case t if t in FLOATING_POINT_TYPES:
            return "double precision"
        case t if t in TIMESTAMP_TYPES:
            return "timestamp"
        case t if t in TIMESTAMP_TZ_TYPES:
            return "timestamptz"
        case _:
            return "text"


EXACT_NUMERIC_TYPES: Final = frozenset(
    {"TINYINT", "SMALLINT", "INTEGER", "INT", "BIGINT", "DECIMAL"}
)


def is_exact_numeric(duckdb_type: str) -> bool:
    """Return true when DuckDB sums the type to the same digits that PostgreSQL gives.

    A whole number and a decimal sum exactly in both engines, so DuckDB runs the sum, and the average as a sum
    divided by a count. A double and a float differ in the last digits, because the sum depends on the order of the
    rows and on the version of DuckDB. A hugeint and a decimal of 20 digits or more overflow in DuckDB where
    PostgreSQL keeps going. Those columns use the table, which PostgreSQL sums.
    """
    base = duckdb_type.upper().split("(")[0].strip()
    if base not in EXACT_NUMERIC_TYPES:
        return False
    match = re.search(r"\((\d+)", duckdb_type)
    return base != "DECIMAL" or match is None or int(match.group(1)) <= MAX_EXACT_DIGITS


MAX_EXACT_DIGITS: Final = 18


LTREE_LABEL = re.compile(r"[A-Za-z0-9_-]+")


def scope_path(schema: str, table: str | None = None) -> str:
    """Return the ltree path of a schema or of one of its tables, as `<project>.<schema>[.<table>]`.

    A name that ltree can't hold as a label gives the path of the schema, so a grant on the schema still covers
    the table and no grant can name the table alone.
    """
    path = schema.replace("__", ".", 1)
    if table is not None and LTREE_LABEL.fullmatch(table) is not None:
        return f"{path}.{table}"

    return path


def return_type_for(duckdb_type: str) -> str:
    """Return the PostgreSQL type for one DuckDB column."""
    if is_nested_or_json(duckdb_type):
        return "text"

    return pg_scalar_type(duckdb_type)


def function_columns(
    columns: list[tuple[str, str]], *, raw_json: bool
) -> list[dict[str, TemplateValue]]:
    """Build the column metadata used by query-function templates."""
    return [
        {
            "name": Identifier(column).as_string(None),
            "key": Literal(column).as_string(None),
            "is_json": is_nested_or_json(duckdb_type),
            "raw_json": raw_json,
            "pg_type": pg_scalar_type(duckdb_type),
            "return_type": return_type_for(duckdb_type),
        }
        for column, duckdb_type in columns
    ]


async def column_types_from_duckdb(
    pg_conn: Postgres, table: TableConfig
) -> list[tuple[str, str]]:
    """Return column names and DuckDB types for the configured source table."""
    source = sources.configure(table.resolved_source, table.resolved_source_settings)

    executor: Executor[PostgresParams, list[TupleRow]] = Executor(conn=pg_conn)
    try:
        await executor.execute(
            "postgres/load_source",
            mapping={"load_statement": Literal(f"{source.load};")},
        )

        rows = await executor.query(
            "postgres/describe_source",
            mapping={"source_expression": source.scan(table.name)},
            expect=DescribeRow,
        )
        return [(row[0], row[1]) for row in rows]
    finally:
        await source.close()


MICROSECOND_PREDICATE_TYPES: Final = frozenset(
    {"DATE", "TIMESTAMP", "TIMESTAMPTZ", "TIMESTAMP WITH TIME ZONE"}
)
EXACT_PREDICATE_KINDS: Final = frozenset(
    {"bigint", "boolean", "date", "timestamp", "timestamptz", "text", "numeric"}
)
TEXT_PREDICATE_TYPES: Final = frozenset({"VARCHAR", "TEXT", "STRING"})


def predicate_type(duckdb_type: str) -> str | None:
    """Allow pushdown only when the source keeps exact semantics under the protocol.

    A whole number, a flag, a date and a timestamp with microseconds are exact in both engines. A second or
    millisecond timestamp reaches PostgreSQL as a timestamp, but its source keeps less precision, and a nanosecond
    timestamp reaches it as text, so those columns keep filtering in PostgreSQL. A text column pushes, and the plugin
    decides by collation. A decimal of 18 digits or less is exact, and a wider decimal stays local.
    """
    kind = pg_scalar_type(duckdb_type)
    if kind not in EXACT_PREDICATE_KINDS:
        return None
    base = duckdb_type.upper().split("(")[0].strip()
    if kind == "text":
        return kind if base in TEXT_PREDICATE_TYPES else None
    if kind == "numeric":
        return kind if base == "DECIMAL" and is_exact_numeric(duckdb_type) else None
    exact_source = kind in {"bigint", "boolean"} or base in MICROSECOND_PREDICATE_TYPES
    return kind if exact_source else None


def serving_definition_signature(
    schema: str,
    table: TableConfig,
    columns: list[tuple[str, str]],
    claim: str | None,
) -> str:
    """Return the hash of the generated serving PostgreSQL definitions."""
    return json_digest(publication_definition(schema, table, columns, claim))


def publication_definition(
    schema: str,
    table: TableConfig,
    columns: list[tuple[str, str]],
    claim: str | None,
) -> dict[str, JsonValue]:
    """Describe the foreign table, metadata and read backends as JSON data."""
    return {
        "source": table.name,
        "scope": scope_path(schema, table.table_name),
        "claim": f"app.claim_{claim if claim is not None and len(claim) > 0 else 'sub'}",
        "settings": {"data_path": data_path(schema)},
        "columns": [
            {
                "name": name,
                "type": "jsonb" if is_nested_or_json(kind) else pg_scalar_type(kind),
                "source_type": kind,
            }
            for name, kind in columns
        ],
        "rls": cast(
            JsonValue,
            rls_mappings_json(
                rls_mapping_entries(table.rls if table.rls is not None else [], columns)
            ),
        ),
        "backends": [entry.model_dump(exclude_none=True) for entry in table.backends],
        "unique_key": table.unique_key,
    }


def publication_mapping(
    schema: str,
    table: TableConfig,
    columns: list[tuple[str, str]],
    claim: str | None,
) -> dict[str, TemplateValue]:
    """Bind the owner-only publication call and its serving signature."""
    definition = publication_definition(schema, table, columns, claim)
    definition["signature"] = json_digest(definition)
    return {
        "app_schema": app_schema(),
        "schema_name": Literal(schema),
        "table_name": Literal(table.table_name),
        "definition": Literal(json.dumps(definition)),
    }
