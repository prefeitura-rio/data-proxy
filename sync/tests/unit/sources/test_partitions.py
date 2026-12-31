from collections.abc import Callable
from datetime import date, timedelta

import pytest
from hypothesis import given
from hypothesis import strategies as st
from pydantic import BaseModel, ValidationError
from whenever import PlainDateTime

from sync.sources.bigquery.models import (
    RangeConfig,
    TimeConfig,
    TimeGranularity,
)
from sync.sources.partitions import (
    PhysicalPartition,
    RangeSelection,
    RemainderSelection,
    TimeRangeSelection,
)
from tests.strategies import (
    identifiers,
    physical_partitions,
)


class TestSelectionValidation:
    @pytest.mark.parametrize(
        "build",
        [
            pytest.param(
                lambda: RangeSelection(partition_id="", column="id", lower=0, upper=1),
                id="range-partition-id",
            ),
            pytest.param(
                lambda: RangeSelection(partition_id="1", column="", lower=0, upper=1),
                id="range-column",
            ),
            pytest.param(
                lambda: TimeRangeSelection(column="", lower="a", upper="b"),
                id="time-range-column",
            ),
        ],
    )
    def test_rejects_an_empty_string_where_text_is_required(
        self, build: Callable[[], BaseModel]
    ) -> None:
        """Reject an empty required string in both the model and partition types."""
        with pytest.raises(ValidationError):
            build()

    @given(lower=st.integers(-100, 100), width=st.integers(0, 100))
    def test_rejects_empty_or_reversed_range(self, lower: int, width: int) -> None:
        with pytest.raises(ValidationError):
            RangeSelection(
                partition_id="1", column="id", lower=lower, upper=lower - width
            )

    @given(
        lower=st.dates(min_value=date(2000, 1, 1), max_value=date(2030, 1, 1)),
        width=st.integers(0, 30),
    )
    def test_rejects_empty_or_reversed_time_range(
        self, lower: date, width: int
    ) -> None:
        upper = lower - timedelta(days=width)
        with pytest.raises(ValidationError):
            TimeRangeSelection(
                column="created_at", lower=lower.isoformat(), upper=upper.isoformat()
            )

    @given(partition=physical_partitions(), other_id=identifiers)
    def test_rejects_mismatched_range_partition_id(
        self, partition: PhysicalPartition, other_id: str
    ) -> None:
        """Reject a range selection with a different partition ID."""
        if other_id == partition.partition_id:
            return
        with pytest.raises(ValidationError):
            PhysicalPartition(
                partition_id=other_id,
                signature=partition.signature,
                selection=partition.selection,
                logical_bytes=partition.logical_bytes,
            )


class TestTimeGranularity:
    @pytest.mark.parametrize(
        ("granularity", "lower", "upper"),
        [
            pytest.param(
                TimeGranularity.HOUR,
                "2025-01-01 12:00:00",
                "2025-01-01 13:00:00",
                id="hour",
            ),
            pytest.param(TimeGranularity.DAY, "2025-01-01", "2025-01-02", id="day"),
            pytest.param(TimeGranularity.MONTH, "2025-01-01", "2025-02-01", id="month"),
            pytest.param(TimeGranularity.YEAR, "2025-01-01", "2026-01-01", id="year"),
        ],
    )
    def test_steps_exact_time_boundary(
        self, granularity: TimeGranularity, lower: str, upper: str
    ) -> None:
        """Step each time granularity to its exact next boundary."""
        start = PlainDateTime(2025, 1, 1, 12)
        spec = granularity.spec()
        assert start.format(spec.output_pattern) == lower
        assert spec.step(start).format(spec.output_pattern) == upper


class TestPartitionConfigurationRules:
    """A partition configuration that cannot work is refused when it is built."""

    @pytest.mark.parametrize(
        ("config", "reason"),
        [
            pytest.param(
                lambda: RangeConfig(field="", start=0, end=10, interval=1),
                "field must not be empty",
                id="range-without-field",
            ),
            pytest.param(
                lambda: RangeConfig(field="cpf", start=0, end=10, interval=0),
                "interval must be positive",
                id="range-with-no-interval",
            ),
            pytest.param(
                lambda: RangeConfig(field="cpf", start=0, end=10, interval=-5),
                "interval must be positive",
                id="range-with-a-negative-interval",
            ),
            pytest.param(
                lambda: RangeConfig(field="cpf", start=10, end=10, interval=1),
                "start must precede end",
                id="range-that-is-empty",
            ),
            pytest.param(
                lambda: RangeConfig(field="cpf", start=20, end=10, interval=1),
                "start must precede end",
                id="range-that-is-reversed",
            ),
            pytest.param(
                lambda: TimeConfig(field=""),
                "field must not be empty",
                id="time-without-field",
            ),
            pytest.param(
                lambda: RemainderSelection(column="cpf", start=5, end=5),
                "start must precede end",
                id="remainder-that-is-empty",
            ),
        ],
    )
    def test_refuses_the_configuration_and_says_why(
        self, config: Callable[[], object], reason: str
    ) -> None:
        """Name the rule that the configuration breaks."""
        with pytest.raises(ValueError, match=reason):
            config()
