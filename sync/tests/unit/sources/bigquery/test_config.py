import pytest
from google.cloud.bigquery import (
    PartitionRange,
    RangePartitioning,
    Table,
    TimePartitioning,
)
from hypothesis import given
from hypothesis import strategies as st

from sync.sources.bigquery.config import (
    partition_kind_config,
    partitioned_table_signature,
    range_config,
    time_config,
)
from sync.sources.bigquery.models import (
    RangeConfig,
    TimeConfig,
    TimeGranularity,
)
from tests.helpers.core import exactly
from tests.strategies import identifiers, ordered_bounds

table_from_api = Table.from_api_repr


class TestRangeConfiguration:
    @given(field=identifiers, bounds=ordered_bounds(), interval=st.integers(1, 100))
    def test_converts_valid_range_metadata(
        self, field: str, bounds: tuple[int, int], interval: int
    ) -> None:
        start, end = bounds
        metadata = RangePartitioning(
            field=field,
            range_=PartitionRange(start=start, end=end, interval=interval),
        )
        config = range_config(metadata, "p.d.t")
        assert config == RangeConfig(
            field=field, start=start, end=end, interval=interval
        )

    @given(field=identifiers, start=st.integers(-10, 10))
    def test_rejects_incomplete_range_metadata(self, field: str, start: int) -> None:
        """Reject range metadata without an end or interval."""
        metadata = RangePartitioning(
            field=field, range_=PartitionRange(start=start, end=None, interval=None)
        )
        with pytest.raises(
            ValueError, match=exactly("Incomplete range partition metadata: p.d.t")
        ):
            range_config(metadata, "p.d.t")

    def test_rejects_non_string_range_field(self) -> None:
        """Reject non-string partition fields returned by the SDK."""
        metadata = RangePartitioning(
            field=123,
            range_=PartitionRange(start=0, end=10, interval=1),
        )

        with pytest.raises(
            ValueError, match=exactly("Incomplete range partition metadata: p.d.t")
        ):
            range_config(metadata, "p.d.t")

    @pytest.mark.parametrize(
        ("start", "end", "interval"),
        [
            pytest.param(0, 10, 0, id="zero-interval"),
            pytest.param(0, 10, -1, id="negative-interval"),
            pytest.param(10, 10, 1, id="empty-range"),
            pytest.param(10, 0, 1, id="reversed-range"),
        ],
    )
    def test_rejects_invalid_range_metadata(
        self, start: int, end: int, interval: int
    ) -> None:
        """Reject range metadata with an invalid interval or bounds, and name the table."""
        metadata = RangePartitioning(
            field="id", range_=PartitionRange(start=start, end=end, interval=interval)
        )

        with pytest.raises(
            ValueError, match=exactly("Invalid range partition metadata: p.d.t")
        ):
            range_config(metadata, "p.d.t")


class TestTimeConfiguration:
    @pytest.mark.parametrize("granularity", list(TimeGranularity), ids=str)
    def test_converts_valid_time_metadata(self, granularity: TimeGranularity) -> None:
        metadata = TimePartitioning(type_=granularity.value, field="created_at")
        assert time_config(metadata, "p.d.t") == TimeConfig(
            field="created_at", granularity=granularity
        )

    def test_defaults_missing_time_granularity_to_day(self) -> None:
        assert time_config(
            TimePartitioning(type_=None, field="created_at"), "p.d.t"
        ) == TimeConfig(field="created_at", granularity=TimeGranularity.DAY)

    def test_rejects_ingestion_time_metadata(self) -> None:
        """Reject time metadata without an explicit field."""
        with pytest.raises(
            ValueError,
            match=exactly(
                "Ingestion-time partitioning without an explicit field is unsupported: p.d.t"
            ),
        ):
            time_config(TimePartitioning(field=None), "p.d.t")

    def test_rejects_non_string_time_field(self) -> None:
        """Reject a non-string time field returned by the SDK."""
        with pytest.raises(
            ValueError, match=exactly("Invalid time partition field: p.d.t")
        ):
            time_config(TimePartitioning(field=123), "p.d.t")

    @pytest.mark.parametrize("granularity", ["WEEK", "MINUTE", "UNKNOWN"])
    def test_rejects_unsupported_time_granularity(self, granularity: str) -> None:
        with pytest.raises(
            ValueError,
            match=exactly(
                f"Unsupported time partition granularity {granularity}: p.d.t"
            ),
        ):
            time_config(
                TimePartitioning(type_=granularity, field="created_at"), "p.d.t"
            )


class TestPartitionKindConfiguration:
    def test_selects_range_partition_configuration(self) -> None:
        """Select the range configuration for a range-partitioned table."""
        metadata = table_from_api(
            {
                "tableReference": {"projectId": "p", "datasetId": "d", "tableId": "t"},
                "type": "TABLE",
                "rangePartitioning": {
                    "field": "id",
                    "range": {"start": 0, "end": 100, "interval": 10},
                },
            }
        )
        assert partition_kind_config(metadata, "p.d.t").kind == "range"

    def test_selects_time_partition_configuration(self) -> None:
        """Select the time configuration for a time-partitioned table."""
        metadata = table_from_api(
            {
                "tableReference": {"projectId": "p", "datasetId": "d", "tableId": "t"},
                "type": "TABLE",
                "timePartitioning": {"type": "DAY", "field": "created_at"},
            }
        )
        assert partition_kind_config(metadata, "p.d.t").kind == "time"

    def test_rejects_unpartitioned_table(self) -> None:
        """Reject an unpartitioned table for partitioned synchronization."""
        metadata = table_from_api(
            {
                "tableReference": {"projectId": "p", "datasetId": "d", "tableId": "t"},
                "type": "TABLE",
            }
        )
        with pytest.raises(
            ValueError,
            match=exactly(
                "partitioned requires a time- or range-partitioned table: p.d.t"
            ),
        ):
            partition_kind_config(metadata, "p.d.t")

    def test_rejects_nonphysical_table(self) -> None:
        metadata = table_from_api(
            {
                "tableReference": {"projectId": "p", "datasetId": "d", "tableId": "t"},
                "type": "VIEW",
            }
        )
        with pytest.raises(
            ValueError,
            match=exactly("partitioned requires a physically partitioned table: p.d.t"),
        ):
            partition_kind_config(metadata, "p.d.t")


def test_preserves_the_partition_signature_vector() -> None:
    metadata = Table("test.dataset.time_day")
    config = TimeConfig(field="data_particao", granularity=TimeGranularity.DAY)

    assert partitioned_table_signature(metadata, "{}", config) == (
        "bc77326b756fb34943a572b0fd2722497d8f20365cc522b66f44c9b0d826f890"
    )
