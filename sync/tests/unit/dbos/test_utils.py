import asyncio

import pytest
from psycopg import OperationalError

from dbos import error as dbos_error
from sync.dbos import utils
from sync.utils import RemovalLimitError
from tests.helpers.core import exactly
from tests.helpers.dbos import (
    catalog_commit_error,
)


class TestTransientRetryClassification:
    @pytest.mark.parametrize(
        ("error", "expected"),
        [
            pytest.param(RuntimeError("temporary"), True, id="a-runtime-error"),
            pytest.param(ConnectionError("reset"), True, id="a-lost-connection"),
            pytest.param(OperationalError("closed"), True, id="a-database-error"),
            pytest.param(ValueError("invalid"), False, id="invalid-input"),
            pytest.param(KeyError("app"), False, id="a-missing-key-is-a-bug"),
            pytest.param(TypeError("bad"), False, id="a-wrong-type-is-a-bug"),
            pytest.param(AttributeError("bad"), False, id="a-missing-attribute"),
            pytest.param(
                RemovalLimitError("too many"), False, id="a-removal-above-the-limit"
            ),
        ],
    )
    def test_retries_a_backend_failure_and_not_a_bug(
        self, error: Exception, expected: bool
    ) -> None:
        """Retry what can pass at the next attempt, and fail at once on what cannot."""
        assert utils.retry_transient(error) is expected

    def test_classifies_cancellation_as_permanent(self) -> None:
        assert not utils.retry_transient(asyncio.CancelledError())


class TestFailureReason:
    @pytest.mark.parametrize(
        ("error", "expected"),
        [
            pytest.param(ValueError("a  b"), "ValueError: a b", id="a-plain-error"),
            pytest.param(
                dbos_error.DBOSMaxStepRetriesExceeded(
                    "extract_task", 3, [KeyError("a"), OSError("b")]
                ),
                "OSError: b",
                id="the-last-error-of-the-retries",
            ),
            pytest.param(
                dbos_error.DBOSMaxStepRetriesExceeded("extract_task", 3, []),
                "DBOSMaxStepRetriesExceeded: DBOS Error 7: Step extract_task has exceeded its maximum of 3 retries",
                id="retries-with-no-recorded-error",
            ),
        ],
    )
    def test_returns_the_error_that_the_retries_hid(
        self, error: Exception, expected: str
    ) -> None:
        """Show the cause of a failed step and not the DBOS message that wraps it."""
        assert utils.failure_reason(error) == expected


class TestCatalogLockRetryClassification:
    """retry_catalog_locked retries only the DuckLake catalog lock error."""

    @pytest.mark.parametrize(
        ("error", "expected"),
        [
            pytest.param(
                catalog_commit_error("database is locked"),
                True,
                id="the lock error of a DuckLake commit",
            ),
            pytest.param(
                catalog_commit_error("UNIQUE constraint failed"),
                False,
                id="another DuckLake commit error",
            ),
            pytest.param(RuntimeError("temporary"), False, id="a runtime error"),
            pytest.param(
                RuntimeError("database is locked"),
                False,
                id="the same message from another error type",
            ),
            pytest.param(asyncio.CancelledError(), False, id="a cancellation"),
        ],
    )
    def test_retries_only_the_catalog_lock_error(
        self, error: BaseException, expected: bool
    ) -> None:
        assert utils.retry_catalog_locked(error) is expected


class TestListenedQueues:
    """The setting LISTEN_QUEUES picks the queues that one worker listens to."""

    @pytest.mark.parametrize(
        ("configured", "expected"),
        [
            pytest.param("", ["a", "b", "c"], id="empty means every queue"),
            pytest.param("  ", ["a", "b", "c"], id="blank means every queue"),
            pytest.param("b", ["b"], id="one queue"),
            pytest.param(
                "c, a", ["a", "c"], id="the order of the queues, not of the setting"
            ),
        ],
    )
    def test_picks_the_queues(self, configured: str, expected: list[str]) -> None:
        """Pick the queues that the setting names."""
        assert utils.listened_queues(["a", "b", "c"], configured) == expected

    def test_refuses_an_unknown_queue(self) -> None:
        """A typo must stop the worker, not leave work in a queue that nobody reads."""
        with pytest.raises(ValueError, match=exactly("Unknown queues: z")):
            utils.listened_queues(["a", "b"], "a,z")
