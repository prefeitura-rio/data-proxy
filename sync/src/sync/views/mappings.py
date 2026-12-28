"""Column and mapping helpers for source view generation."""

import json
import re
from collections.abc import Mapping, Sequence
from typing import TYPE_CHECKING, Final, cast

from psycopg.sql import Literal
from pydantic import JsonValue

from sync.ducklake import data_path
from sync.executor import Executor
from sync.models import AttributeMapping, RlsRule, TableConfig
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


def flatten_rules(rls: list[RlsRule]) -> list[tuple[AttributeMapping, str]]:
    """Return each condition with the number of its group, or the empty text for a rule of one condition.

    The number is the position of the group among the groups, from 1. Only the template reads it.
    """
    flat: list[tuple[AttributeMapping, str]] = []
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

    A list column matches a grant when one of its values equals the exact value, so only a list of text can work.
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
                "attribute": mapping.attribute,
                "duckdb_type": duckdb_type.upper(),
                "group": group,
            }
        )

    return entries


def rls_mappings_json(
    entries: Sequence[Mapping[str, TemplateValue]],
) -> list[dict[str, str | int | None]]:
    """Return the attribute mappings in the shape that `rls_where` reads: the column, the attribute, the type and the group.

    The table function and the generic functions both pass this list, so the row policy has one input and one function.
    """
    return [
        {
            "col": str(entry["column"]),
            "attr": str(entry["attribute"]),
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


async def column_types_from_duckdb(
    pg_conn: Postgres, table: TableConfig
) -> list[tuple[str, str]]:
    """Return column names and DuckDB types for the configured source table."""
    source = sources.configure(table.resolved_connection)

    executor: Executor[PostgresParams, list[TupleRow]] = Executor(conn=pg_conn)
    try:
        await executor.execute(
            "postgres/load_source",
            mapping={
                "load_statement": Literal(source.prepare(table.name).as_string(None))
            },
        )

        rows = await executor.query(
            "postgres/describe_source",
            mapping={"source_expression": source.scan(table.name)},
            expect=DescribeRow,
        )
        return [(row[0], row[1]) for row in rows]
    finally:
        await source.close()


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
) -> dict[str, str]:
    """Bind the owner-only publication call and its serving signature."""
    definition = publication_definition(schema, table, columns, claim)
    definition["signature"] = json_digest(definition)
    return {
        "schema_name": schema,
        "table_name": table.table_name,
        "definition": json.dumps(definition),
    }
