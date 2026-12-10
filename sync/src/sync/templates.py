"""Substitute mapping into a cached SQL template and return the final SQL."""

from collections.abc import Mapping, Sequence
from functools import lru_cache
from hashlib import sha256
from json import dumps
from typing import TYPE_CHECKING, LiteralString, cast

from jinja2 import Environment, FileSystemLoader, StrictUndefined, select_autoescape
from psycopg.sql import Composable

from .constants import DOLLAR_TAG_DIGITS, SQL_DIR

if TYPE_CHECKING:
    from pathlib import Path

    from .types import TemplateValue


@lru_cache
def jinja_environment(root: Path) -> Environment:
    """Return one strict Jinja environment for a SQL template directory."""
    return Environment(
        loader=FileSystemLoader(root),
        undefined=StrictUndefined,
        autoescape=select_autoescape(default=False, default_for_string=False),
        keep_trailing_newline=True,
    )


def to_sql(value: TemplateValue) -> TemplateValue:
    """Convert composables, including those nested in lists and mappings, to SQL."""
    match value:
        case Composable():
            return value.as_string(None)
        case str() | bool():
            return value
        case Mapping():
            return {key: to_sql(item) for key, item in value.items()}
        case Sequence():
            return [to_sql(item) for item in value]


def dollar_tag(values: Mapping[str, TemplateValue]) -> str:
    """Return the tag of the dollar quotes of a template, from the digest of the values that fill it.

    A dollar quote ends at the first copy of its tag, and a name of the config can hold `$$` or any fixed tag.
    A value can't hold the digest of the values that hold it, so no value ends the quote.
    """
    digest = sha256(dumps(values, sort_keys=True).encode()).hexdigest()
    return f"q{digest[:DOLLAR_TAG_DIGITS]}"


def render_template(
    path: str,
    mapping: Mapping[str, TemplateValue],
    *,
    root: Path = SQL_DIR,
) -> LiteralString:
    """Render one strict Jinja SQL template with composable values converted to SQL.

    The template also gets `dollar_tag`, the tag of its dollar quotes.
    """
    rendered = {key: to_sql(value) for key, value in mapping.items()}
    template = (
        jinja_environment(root)
        .get_template(f"{path}.sql")
        .render(rendered | {"dollar_tag": dollar_tag(rendered)})
    )

    return cast("LiteralString", template)
