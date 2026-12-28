"""Named ingestion connections that the source adapters consume."""

from pathlib import Path
from typing import ClassVar

from pydantic import BaseModel, ConfigDict, Field, JsonValue

from sync.types import NonEmptyString


class Connection(BaseModel):
    """One adapter type, its settings and its optional credential directory."""

    model_config: ClassVar[ConfigDict] = ConfigDict(extra="forbid")

    type: NonEmptyString
    settings: dict[str, JsonValue] = Field(default_factory=dict)
    credentials_directory: Path | None = None
