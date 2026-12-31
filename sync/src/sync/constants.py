"""Constants for the synchronization service."""

from pathlib import Path
from typing import Final

SQL_DIR = Path(__file__).parent / "templates"
PROTECTED_VIEW_NAMES = frozenset({"access_policy", "access_log", "state"})

SIMPLE_NAME_PATTERN: Final = r"^[A-Za-z_][A-Za-z0-9_]*$"

DUMP_QUEUE = "dump"
SYNC_QUEUE = "sync"
PROXY_QUEUE = "proxy"
PROVISION_QUEUE = "provision"
CONTROL_QUEUE = "control"
SCHEDULES_QUEUE = "schedules"

# Keep this prefix aligned with syncs.guard_schedule.
# SQL cannot read the pickled DBOS context.
SCHEDULE_PREFIX: Final = "sync-"
MAINTENANCE_SCHEDULE: Final = "ducklake-maintenance"

PROJECT_PATH: Final = "/data_proxy/"
LOCATION_FRAMES: Final = 3

PUBLISH_QUEUE: Final = "publish"

# The proxy reads this key: proxy/src/proxy/constants.lua repeats it as `data_generation_prefix`.
CACHE_GENERATION_PREFIX: Final = "cache:generation:"
