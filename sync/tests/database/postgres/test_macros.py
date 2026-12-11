import pytest

from tests.helpers.core import render_macro


class TestListMacros:
    """The macro gives one array for a list of any length."""

    @pytest.mark.parametrize(
        ("names", "expected"),
        [
            pytest.param([], "ARRAY[]::text[]", id="empty-list"),
            pytest.param(["bigint"], "ARRAY['bigint']::text[]", id="one-item"),
            pytest.param(
                ["bigint", "text"], "ARRAY['bigint', 'text']::text[]", id="two-items"
            ),
        ],
    )
    def test_name_array_puts_each_name_in_quotes(
        self, names: list[str], expected: str
    ) -> None:
        """Renders each name as a text literal."""
        assert render_macro("{{ name_array(names) }}", names=names) == expected


pytestmark = pytest.mark.postgres
