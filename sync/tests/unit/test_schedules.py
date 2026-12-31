import pytest

from sync.schedules import (
    SchedulePlan,
    plan_schedules,
    schedule_name,
)


class TestScheduleName:
    """A schedule is named after its schema."""

    def test_the_name_has_the_prefix(self) -> None:
        """Keep the prefix that the console views and functions read."""
        assert schedule_name("hr") == "sync-hr"


class TestPlanSchedules:
    """The plan makes the schedules of DBOS match the schemas of the console."""

    @pytest.mark.parametrize(
        ("schemas", "existing", "expected"),
        [
            pytest.param(
                {"hr", "sales"},
                set[str](),
                SchedulePlan(create=["hr", "sales"], delete=[]),
                id="a-new-deployment-gets-one-schedule-for-each-schema",
            ),
            pytest.param(
                {"hr", "sales"},
                {"sync-hr", "sync-sales"},
                SchedulePlan(create=[], delete=[]),
                id="nothing-to-do",
            ),
            pytest.param(
                {"hr", "sales"},
                {"sync-hr"},
                SchedulePlan(create=["sales"], delete=[]),
                id="a-new-schema-gets-a-schedule",
            ),
            pytest.param(
                {"hr"},
                {"sync-hr", "sync-gone"},
                SchedulePlan(create=[], delete=["sync-gone"]),
                id="a-removed-schema-loses-its-schedule",
            ),
            pytest.param(
                {"hr", "sales_orders"},
                {"sync-hr", "sync-orders"},
                SchedulePlan(create=["sales_orders"], delete=["sync-orders"]),
                id="a-renamed-schema-moves-its-schedule-to-the-new-name",
            ),
            pytest.param(
                {"hr"},
                {"sync", "sync-hr"},
                SchedulePlan(create=[], delete=[]),
                id="the-unprefixed-sync-schedule-stays",
            ),
            pytest.param(
                {"hr"},
                {"nightly", "sync-hr"},
                SchedulePlan(create=[], delete=[]),
                id="a-schedule-of-no-schema-stays",
            ),
            pytest.param(
                {"hr"},
                {"nightly", "sync-hr", "sync-gone"},
                SchedulePlan(create=[], delete=["sync-gone"]),
                id="a-schedule-of-no-schema-stays-beside-a-removed-one",
            ),
            pytest.param(
                {"b", "a"},
                {"sync-z", "sync-y"},
                SchedulePlan(create=["a", "b"], delete=["sync-y", "sync-z"]),
                id="the-lists-are-sorted",
            ),
            pytest.param(
                set[str](),
                {"sync", "sync-hr"},
                SchedulePlan(create=[], delete=["sync-hr"]),
                id="no-schema-removes-only-prefixed-schedules",
            ),
        ],
    )
    def test_creates_and_deletes_what_differs(
        self, schemas: set[str], existing: set[str], expected: SchedulePlan
    ) -> None:
        """Return the schemas to create and the schedules to delete."""
        assert plan_schedules(schemas, existing) == expected
