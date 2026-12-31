"""The closed vocabulary of backend capabilities and the refusal of an invalid registration."""

import json
from typing import Final

import pytest

from tests.fixtures.console import refusal
from tests.fixtures.types import Postgres
from tests.helpers.core import scalar

INVALID_PARAMETER: Final = "22023"

CAPABILITIES: Final = [
    pytest.param({}, True, id="empty"),
    pytest.param({"limit": True}, True, id="limit"),
    pytest.param({"limit": "yes"}, False, id="limit-not-boolean"),
    pytest.param({"aggregates": ["sum", "count_distinct"]}, True, id="aggregates"),
    pytest.param({"aggregates": ["Sum"]}, False, id="aggregate-upper-case"),
    pytest.param({"aggregates": "sum"}, False, id="aggregates-not-array"),
    pytest.param({"aggregates": [1]}, False, id="aggregate-not-string"),
    pytest.param({"source_types": {"bigint": ["int8"]}}, True, id="source-type"),
    pytest.param(
        {"source_types": {"numeric": ["numeric({p},{s})"]}},
        True,
        id="numeric-modifiers",
    ),
    pytest.param(
        {"source_types": {"bigint": ["int{p}"]}}, False, id="braces-outside-numeric"
    ),
    pytest.param(
        {"source_types": {"numeric": ["numeric({p})"]}},
        False,
        id="numeric-without-scale",
    ),
    pytest.param(
        {"source_types": {"numeric": ["{p}{p}{s}"]}},
        False,
        id="numeric-twice-precision",
    ),
    pytest.param(
        {"source_types": {"numeric": ["numeric({p},{s}){"]}}, False, id="stray-brace"
    ),
    pytest.param({"source_types": {"text": [""]}}, False, id="empty-source-type"),
    pytest.param({"source_types": {"json": ["x"]}}, False, id="unknown-kind"),
    pytest.param({"source_types": {"text": "x"}}, False, id="source-types-not-array"),
    pytest.param({"source_types": []}, False, id="source-types-not-object"),
    pytest.param({"source_types": {"text": [1]}}, False, id="source-type-not-string"),
    pytest.param({"predicates": {"bigint": ["eq", "lt"]}}, True, id="predicates"),
    pytest.param({"predicates": {"bigint": ["bogus"]}}, False, id="unknown-predicate"),
    pytest.param({"predicates": {"bigint": [1]}}, False, id="predicate-not-string"),
    pytest.param({"order": {"text": ["C"]}}, True, id="order"),
    pytest.param({"order": {"text": ["POSIX"]}}, False, id="unused-collation"),
    pytest.param({"order": {"text": ["en_US"]}}, False, id="unknown-collation"),
    pytest.param({"order": {"json": ["C"]}}, False, id="order-unknown-kind"),
    pytest.param({"unknown": 1}, False, id="unknown-category"),
    pytest.param([], False, id="document-not-object"),
]


class TestValidCapabilities:
    """Each category of the vocabulary accepts its closed set and refuses the rest."""

    @pytest.mark.parametrize(("document", "expected"), CAPABILITIES)
    async def test_the_vocabulary_is_closed(
        self, console_api: Postgres, document: object, expected: bool
    ) -> None:
        """Accept only a document that stays inside the vocabulary."""
        assert (
            await scalar(
                console_api,
                "SELECT backends.valid_capabilities(%s::jsonb)",
                json.dumps(document),
            )
            is expected
        )

    async def test_a_null_document_is_refused(self, console_api: Postgres) -> None:
        """A missing document declares nothing, so it is not valid."""
        assert (
            await scalar(console_api, "SELECT backends.valid_capabilities(NULL)")
            is False
        )


class TestRegister:
    """A registration needs an owner-controlled handler and declared capabilities."""

    @pytest.mark.parametrize(
        ("name", "capabilities", "handler"),
        [
            pytest.param(
                "Bad", "{}", "backends.duckdb(internal)", id="name-upper-case"
            ),
            pytest.param(
                "a__b", "{}", "backends.duckdb(internal)", id="name-double-underscore"
            ),
            pytest.param(
                "register", "{}", "backends.duckdb(internal)", id="name-reserved"
            ),
            pytest.param(
                "probe", '{"unknown":1}', "backends.duckdb(internal)", id="capabilities"
            ),
            pytest.param(
                "probe", "{}", "pg_catalog.now()", id="handler-outside-backends"
            ),
        ],
    )
    async def test_an_invalid_registration_is_refused(
        self, console_api: Postgres, name: str, capabilities: str, handler: str
    ) -> None:
        """Every case changes one field of an otherwise valid registration."""
        state = await refusal(
            console_api,
            "SELECT backends.register(%s, %s::regprocedure, %s::jsonb)",
            name,
            handler,
            capabilities,
        )

        assert state == INVALID_PARAMETER
