from os import environ
from pathlib import Path

environ.setdefault(
    "PLUGINS_CONFIG_DIR", str(Path(__file__).parent / "files" / "plugins")
)

pytest_plugins = [
    "tests.fixtures.api",
    "tests.fixtures.console",
    "tests.fixtures.db",
    "tests.fixtures.dbos",
    "tests.fixtures.pipeline",
    "tests.fixtures.rbac",
]
