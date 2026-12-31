"""BigQuery table references and physical partition configuration."""

from collections.abc import Callable
from dataclasses import dataclass
from enum import StrEnum
from functools import partial
from types import MappingProxyType
from typing import Literal

from whenever import PlainDateTime

BIGQUERY_TABLE_REFERENCE_PATTERN = (
    r"^(?P<project>[A-Za-z0-9_-]+)"
    r"\.(?P<dataset>[A-Za-z0-9_]+)"
    r"\.(?P<table>[A-Za-z0-9_$-]+)$"
)

TIME_GRANULARITY_SPECS = MappingProxyType(
    {
        "HOUR": ("YYYYMMDDhh", "", "hours", "YYYY-MM-DD hh:mm:ss"),
        "DAY": ("YYYYMMDD", "", "days", "YYYY-MM-DD"),
        "MONTH": ("YYYYMMDD", "01", "months", "YYYY-MM-DD"),
        "YEAR": ("YYYYMMDD", "0101", "years", "YYYY-MM-DD"),
    }
)


class TimeGranularity(StrEnum):
    """Supported source time partition granularities."""

    HOUR = "HOUR"
    DAY = "DAY"
    MONTH = "MONTH"
    YEAR = "YEAR"

    def spec(self) -> TimePartitionSpec:
        """Return the parse and step specification for this granularity."""
        parse_pattern, id_suffix, unit, pattern = TIME_GRANULARITY_SPECS[self.value]
        return TimePartitionSpec(
            parse_pattern,
            id_suffix,
            partial(PlainDateTime.add, **{unit: 1}, naive_arithmetic_ok=True),
            pattern,
        )


@dataclass(frozen=True, slots=True)
class TimePartitionSpec:
    """How to parse and step through a time partition granularity."""

    parse_pattern: str
    id_suffix: str
    step: Callable[[PlainDateTime], PlainDateTime]
    output_pattern: str


@dataclass(slots=True)
class RangeConfig:
    """Validated integer-range partition configuration."""

    kind: Literal["range"] = "range"
    field: str = ""
    start: int = 0
    end: int = 0
    interval: int = 0

    def __post_init__(self) -> None:
        """Require a non-empty, increasing range with a positive interval."""
        if len(self.field) == 0:
            raise ValueError("Range partition field must not be empty")
        if self.interval <= 0:
            raise ValueError("Range partition interval must be positive")
        if self.start >= self.end:
            raise ValueError("Range partition start must precede end")


@dataclass(slots=True)
class TimeConfig:
    """Validated time-partition configuration."""

    kind: Literal["time"] = "time"
    field: str = ""
    granularity: TimeGranularity = TimeGranularity.DAY

    def __post_init__(self) -> None:
        """Require an explicit partition field."""
        if len(self.field) == 0:
            raise ValueError("Time partition field must not be empty")


type PartitionKindConfig = RangeConfig | TimeConfig
