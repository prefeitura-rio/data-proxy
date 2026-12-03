"""Constants for the synchronization service."""

from pathlib import Path
from types import MappingProxyType
from typing import Final

SQL_DIR = Path(__file__).parent / "templates"
DUCKDB_VIEW_PREFIX = "source_"
PROTECTED_VIEW_NAMES = frozenset({"access_policy", "access_log", "state"})
DEFAULT_SOURCE: Final = "bigquery"

BIGQUERY_TABLE_REFERENCE_PATTERN = (
    r"^(?P<project>[A-Za-z0-9_-]+)"
    r"\.(?P<dataset>[A-Za-z0-9_]+)"
    r"\.(?P<table>[A-Za-z0-9_$-]+)$"
)

# A claim name or a unit type is a plain word. Migration 00032 checks the same pattern, and
# `data_proxy.pre_request()` keeps only a claim whose name matches it.
SIMPLE_NAME_PATTERN: Final = r"^[A-Za-z_][A-Za-z0-9_]*$"

TIME_GRANULARITY_SPECS = MappingProxyType(
    {
        "HOUR": ("YYYYMMDDhh", "", "hours", "YYYY-MM-DD hh:mm:ss"),
        "DAY": ("YYYYMMDD", "", "days", "YYYY-MM-DD"),
        "MONTH": ("YYYYMMDD", "01", "months", "YYYY-MM-DD"),
        "YEAR": ("YYYYMMDD", "0101", "years", "YYYY-MM-DD"),
    }
)

DUMP_QUEUE = "dump"
SYNC_QUEUE = "sync"
PROXY_QUEUE = "proxy"
PROVISION_QUEUE = "provision"
CONTROL_QUEUE = "control"
SCHEDULES_QUEUE = "schedules"

# Migration 00010 and `data_proxy.guard_schedule` repeat the prefix, because DBOS pickles the context and SQL cannot read it.
SCHEDULE_PREFIX: Final = "sync-"
# The global schedule of the old design. Remove it after every deployment has run one reconcile.
LEGACY_SCHEDULE: Final = "sync"
MAINTENANCE_SCHEDULE: Final = "ducklake-maintenance"

PROJECT_PATH: Final = "/data_proxy/"
LOCATION_FRAMES: Final = 3

PUBLISH_QUEUE: Final = "publish"

# The proxy reads this key: proxy/src/proxy/constants.lua repeats it as `data_generation_prefix`.
CACHE_GENERATION_PREFIX: Final = "cache:generation:"

MAX_IDENTIFIER_BYTES: Final = 63
