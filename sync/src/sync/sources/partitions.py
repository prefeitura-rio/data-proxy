"""Neutral physical partition configuration types for ingestion sources."""

from dataclasses import dataclass
from typing import Annotated, Literal

from pydantic import BaseModel, Field, JsonValue, model_validator

from sync.types import NonEmptyString


class AllSelection(BaseModel):
    """Select every row from a source table."""

    type: Literal["all"] = "all"

    def check_id(self, partition_id: str) -> None:
        """Accept every partition ID for a whole-table selection."""


class TimeRangeSelection(BaseModel):
    """Select rows in one time partition's [lower, upper) bounds."""

    type: Literal["time_range"] = "time_range"
    column: NonEmptyString
    lower: NonEmptyString
    upper: NonEmptyString

    @model_validator(mode="after")
    def validate_bounds(self) -> TimeRangeSelection:
        """Require chronological lower and upper bounds."""
        if self.lower >= self.upper:
            raise ValueError("Time selection lower bound must precede upper bound")
        return self

    def check_id(self, partition_id: str) -> None:
        """Accept every partition ID for a time-range selection."""


class RangeSelection(BaseModel):
    """Select rows within one physical integer partition."""

    type: Literal["range"] = "range"
    partition_id: NonEmptyString
    column: NonEmptyString
    lower: int
    upper: int

    @model_validator(mode="after")
    def validate_bounds(self) -> RangeSelection:
        """Require a non-empty integer range."""
        if self.lower >= self.upper:
            raise ValueError("Range selection lower bound must precede upper bound")
        return self

    def check_id(self, partition_id: str) -> None:
        """Require the selection ID to match the physical partition."""
        if self.partition_id != partition_id:
            raise ValueError(
                "Range selection partition ID must match physical partition"
            )


class RemainderSelection(BaseModel):
    """Select rows outside an integer range, including nulls."""

    type: Literal["remainder"] = "remainder"
    column: NonEmptyString
    start: int
    end: int

    @model_validator(mode="after")
    def validate_bounds(self) -> RemainderSelection:
        """Require a non-empty remainder range."""
        if self.start >= self.end:
            raise ValueError("Remainder selection start must precede end")
        return self

    def check_id(self, partition_id: str) -> None:
        """Accept every partition ID for a remainder selection."""


TaskSelection = Annotated[
    AllSelection | TimeRangeSelection | RangeSelection | RemainderSelection,
    Field(discriminator="type"),
]


@dataclass(frozen=True, slots=True)
class PartitionRequest:
    """One source request to discover physical partitions."""

    table: str
    config: dict[str, JsonValue]
    keep_latest: int | None


class PhysicalPartition(BaseModel):
    """Normalized state and extraction selection for one physical partition."""

    partition_id: NonEmptyString
    signature: NonEmptyString
    selection: TimeRangeSelection | RangeSelection | RemainderSelection
    logical_bytes: int = 0
    """Uncompressed source size, used to group extraction batches."""

    @model_validator(mode="after")
    def validate_range_partition_id(self) -> PhysicalPartition:
        """Require range selection IDs to match their physical partition."""
        self.selection.check_id(self.partition_id)
        return self


def partition_sort_key(partition: PhysicalPartition) -> tuple[int, str, int | str]:
    """Order normalized selections by their bounds, with remainder selections last."""
    match partition.selection:
        case RangeSelection(column=column, lower=lower):
            return (0, column, lower)
        case TimeRangeSelection(column=column, lower=lower):
            return (1, column, lower)
        case RemainderSelection(column=column):
            return (2, column, 0)
