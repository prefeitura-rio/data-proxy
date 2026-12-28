from datetime import UTC, datetime

import pytest
from hypothesis import given
from hypothesis import strategies as st
from pydantic import ValidationError

from sync.sources.bigquery.models import (
    RangeConfig,
    TimeConfig,
    TimeGranularity,
)
from sync.sources.bigquery.partitions import (
    PartitionMetadata,
    PartitionNormalizer,
    parse_table_reference,
)
from sync.sources.partitions import (
    RangeSelection,
    RemainderSelection,
    TimeRangeSelection,
)
from tests.helpers.core import exactly
from tests.helpers.state import metadata_row


class TestTimeBounds:
    @pytest.mark.parametrize(
        ("granularity", "partition_id", "bounds"),
        [
            pytest.param(
                TimeGranularity.HOUR,
                "2025010112",
                ("2025-01-01 12:00:00", "2025-01-01 13:00:00"),
                id="hour",
            ),
            pytest.param(
                TimeGranularity.DAY, "20251231", ("2025-12-31", "2026-01-01"), id="day"
            ),
            pytest.param(
                TimeGranularity.MONTH,
                "202512",
                ("2025-12-01", "2026-01-01"),
                id="month",
            ),
            pytest.param(
                TimeGranularity.YEAR, "2025", ("2025-01-01", "2026-01-01"), id="year"
            ),
        ],
    )
    def test_returns_the_bounds_of_a_partition(
        self,
        granularity: TimeGranularity,
        partition_id: str,
        bounds: tuple[str, str],
    ) -> None:
        """Return the start and the exclusive end that one partition id covers."""
        normalizer = PartitionNormalizer(
            TimeConfig(field="ts", granularity=granularity), "p.d.t", "signature"
        )

        assert normalizer.time_bounds(partition_id, granularity) == bounds

    @pytest.mark.parametrize(
        ("granularity", "partition_id"),
        [
            pytest.param(TimeGranularity.HOUR, "20250101", id="hour-without-hour"),
            pytest.param(TimeGranularity.DAY, "2025-01-01", id="day-with-dashes"),
            pytest.param(TimeGranularity.MONTH, "202513", id="month-13"),
            pytest.param(TimeGranularity.YEAR, "20x5", id="year-with-letter"),
        ],
    )
    def test_rejects_a_malformed_partition_id(
        self, granularity: TimeGranularity, partition_id: str
    ) -> None:
        """Reject an id that does not match the granularity."""
        normalizer = PartitionNormalizer(
            TimeConfig(field="ts", granularity=granularity), "p.d.t", "signature"
        )

        with pytest.raises(
            ValueError,
            match=exactly(f"Invalid time partition ID {partition_id}: p.d.t"),
        ):
            normalizer.time_bounds(partition_id, granularity)


class TestPartitionMetadata:
    @pytest.mark.parametrize(
        ("values", "field"),
        [
            ((123, datetime(2025, 1, 1, tzinfo=UTC), 128), "partition_id"),
            (("1", "not a timestamp", 128), "last_modified_time"),
            (("1", datetime(2025, 1, 1, tzinfo=UTC), "128"), "logical_bytes"),
        ],
        ids=[
            "partition-id-is-not-text",
            "modified-time-is-not-datetime",
            "bytes-is-not-int",
        ],
    )
    def test_rejects_invalid_partition_metadata(
        self, values: tuple[str | int | datetime, ...], field: str
    ) -> None:
        row = dict(
            zip(
                ("partition_id", "last_modified_time", "logical_bytes"),
                values,
                strict=True,
            )
        )

        with pytest.raises(ValidationError, match=field):
            PartitionMetadata.model_validate(row)

    def test_defaults_missing_logical_bytes_to_zero(self) -> None:
        row = PartitionMetadata(
            partition_id="0",
            last_modified_time=datetime(2025, 1, 1, tzinfo=UTC),
            logical_bytes=None,
        )
        partition = PartitionNormalizer(
            RangeConfig(field="id", start=0, end=10, interval=10),
            "p.d.t",
            "signature",
        ).normalize(row)

        assert partition is not None
        assert partition.logical_bytes == 0

    def test_validates_partition_metadata(self) -> None:
        row = {
            "partition_id": "20250101",
            "last_modified_time": datetime(2025, 1, 1, tzinfo=UTC),
            "logical_bytes": 128,
        }

        assert PartitionMetadata.model_validate(row) == PartitionMetadata(
            partition_id="20250101",
            last_modified_time=datetime(2025, 1, 1, tzinfo=UTC),
            logical_bytes=128,
        )


class TestTableReference:
    def test_parses_project_dataset_and_table(self) -> None:
        """Parse a table reference into named parts."""
        reference = parse_table_reference("project.dataset.table-name")
        assert reference.project == "project"
        assert reference.dataset == "dataset"
        assert reference.table == "table-name"

    @given(
        reference=st.text(min_size=1, max_size=30).filter(
            lambda value: value.count(".") != 2
        )
    )
    def test_rejects_table_reference_with_wrong_component_count(
        self, reference: str
    ) -> None:
        """Reject a table reference without three components."""
        with pytest.raises(ValueError, match="unpack"):
            parse_table_reference(reference)


class TestRangePartitionNormalization:
    @given(bucket=st.integers(0, 9), logical_bytes=st.integers(0, 1000000))
    def test_normalizes_aligned_range_bucket(
        self, bucket: int, logical_bytes: int
    ) -> None:
        """Normalize an aligned range bucket into integer bounds."""
        config = RangeConfig(field="id", start=0, end=100, interval=10)
        partition = PartitionNormalizer(config, "p.d.t", "signature").normalize(
            metadata_row(str(bucket * 10), logical_bytes)
        )
        assert partition is not None
        assert isinstance(partition.selection, RangeSelection)
        assert partition.selection.lower == bucket * 10
        assert partition.selection.upper == min(bucket * 10 + 10, 100)
        assert partition.logical_bytes == logical_bytes

    @given(
        partition_id=st.one_of(
            st.integers(-100, -1),
            st.integers(100, 200),
            st.integers(0, 99).filter(lambda value: value % 10 != 0),
        )
    )
    def test_rejects_invalid_range_bucket(self, partition_id: int) -> None:
        """Reject an out-of-range or unaligned bucket."""
        with pytest.raises(
            ValueError,
            match=exactly(f"Invalid range partition ID {partition_id}: p.d.t"),
        ):
            PartitionNormalizer(
                RangeConfig(field="id", start=0, end=100, interval=10),
                "p.d.t",
                "signature",
            ).normalize(metadata_row(str(partition_id), 0))

    def test_accepts_alignment_with_nonzero_start(self) -> None:
        """Accept an interval-aligned bucket after a nonzero start."""
        partition = PartitionNormalizer(
            RangeConfig(field="id", start=3, end=103, interval=10),
            "p.d.t",
            "signature",
        ).normalize(metadata_row("13", 0))
        assert partition is not None
        assert isinstance(partition.selection, RangeSelection)
        assert partition.selection.lower == 13
        assert partition.selection.upper == 23

    def test_rejects_aligned_upper_boundary_with_nonzero_start(self) -> None:
        """Reject an aligned bucket at a nonzero exclusive upper bound."""
        with pytest.raises(
            ValueError, match=exactly("Invalid range partition ID 103: p.d.t")
        ):
            PartitionNormalizer(
                RangeConfig(field="id", start=3, end=103, interval=10),
                "p.d.t",
                "signature",
            ).normalize(metadata_row("103", 0))

    def test_normalizes_null_range_bucket_as_remainder(self) -> None:
        partition = PartitionNormalizer(
            RangeConfig(field="id", start=0, end=100, interval=10), "p.d.t", "signature"
        ).normalize(metadata_row("__NULL__", 0))
        assert partition is not None
        assert isinstance(partition.selection, RemainderSelection)
        assert partition.selection.start == 0
        assert partition.selection.end == 100


class TestTimePartitionNormalization:
    @pytest.mark.parametrize(
        ("granularity", "partition_id", "lower", "upper"),
        [
            (
                TimeGranularity.HOUR,
                "2025010112",
                "2025-01-01 12:00:00",
                "2025-01-01 13:00:00",
            ),
            (TimeGranularity.DAY, "20250101", "2025-01-01", "2025-01-02"),
            (TimeGranularity.MONTH, "202501", "2025-01-01", "2025-02-01"),
            (TimeGranularity.YEAR, "2025", "2025-01-01", "2026-01-01"),
        ],
        ids=["hour", "day", "month", "year"],
    )
    def test_normalizes_time_partition_to_exact_bounds(
        self, granularity: TimeGranularity, partition_id: str, lower: str, upper: str
    ) -> None:
        """Normalize a time partition ID into its exact half-open range."""
        partition = PartitionNormalizer(
            TimeConfig(field="created_at", granularity=granularity),
            "p.d.t",
            "signature",
        ).normalize(metadata_row(partition_id, 0))
        assert partition is not None
        assert isinstance(partition.selection, TimeRangeSelection)
        assert (partition.selection.lower, partition.selection.upper) == (lower, upper)

    @given(day=st.integers(1, 28), hour=st.integers(0, 23))
    def test_changes_signature_when_metadata_changes(self, day: int, hour: int) -> None:
        """Change the partition signature when modification time changes."""
        first = PartitionNormalizer(
            RangeConfig(field="id", start=0, end=100, interval=10), "p.d.t", "signature"
        ).normalize(metadata_row("0", 0, datetime(2025, 1, day, hour, tzinfo=UTC)))
        second = PartitionNormalizer(
            RangeConfig(field="id", start=0, end=100, interval=10), "p.d.t", "signature"
        ).normalize(metadata_row("0", 0, datetime(2025, 2, day, hour, tzinfo=UTC)))
        assert first is not None
        assert second is not None
        assert first.signature != second.signature

    def test_rejects_missing_modification_time(self) -> None:
        """Reject metadata without a modification timestamp."""
        with pytest.raises(
            TypeError, match=exactly("Missing partition modification time 0: p.d.t")
        ):
            PartitionNormalizer(
                RangeConfig(field="id", start=0, end=100, interval=10),
                "p.d.t",
                "signature",
            ).normalize(metadata_row("0", 0, None))

    def test_skips_null_time_bucket(self) -> None:
        partition = PartitionNormalizer(
            TimeConfig(field="created_at", granularity=TimeGranularity.DAY),
            "p.d.t",
            "signature",
        ).normalize(metadata_row("__NULL__", 0))
        assert partition is None
