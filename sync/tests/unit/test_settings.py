from pathlib import Path

import pytest
from pydantic import ValidationError

from sync.settings import Settings

ROOT = Path(__file__).resolve().parents[3]

SECRETS = {
    "PG_DATABASE_URL": "postgresql://app:pg-p4ss@db.test/app",
    "DBOS_SYSTEM_DATABASE_URL": "postgresql://dbos:dbos-p4ss@db.test/dbos",  # pragma: allowlist secret
    "DUCKLAKE_CATALOG_URL": "postgresql://lake:lake-p4ss@db.test/lake",
    "S3_ACCESS_KEY": "s3-key-id",
    "S3_SECRET_KEY": "s3-s3cret",
    "REDIS_WRITE": "redis://writer:write-p4ss@cache.test:6379/0",
}


PASSWORDS = [
    "pg-p4ss",
    "dbos-p4ss",
    "lake-p4ss",
    "s3-s3cret",
    "write-p4ss",
]


class TestSnapshotExpiration:
    """DUCKLAKE_SNAPSHOT_EXPIRATION is a number of days, and nothing else."""

    @pytest.mark.parametrize("value", ["7d", "30d", "1d"])
    def test_accepts_a_positive_number_of_days(self, value: str) -> None:
        """Keep the text that DuckLake reads."""
        assert (
            value
            == Settings(DUCKLAKE_SNAPSHOT_EXPIRATION=value).DUCKLAKE_SNAPSHOT_EXPIRATION
        )

    @pytest.mark.parametrize(
        "value",
        [
            pytest.param("7", id="no-unit"),
            pytest.param("7h", id="hours"),
            pytest.param("0d", id="zero"),
            pytest.param("d", id="no-number"),
            pytest.param("-3d", id="negative"),
            pytest.param("1.5d", id="fraction"),
        ],
    )
    def test_refuses_anything_else(self, value: str) -> None:
        """Name the setting and the form that it needs."""
        with pytest.raises(ValidationError, match="must be like '7d'"):
            Settings(DUCKLAKE_SNAPSHOT_EXPIRATION=value)


class TestDumpBatchBytes:
    """A dump batch holds about 256 MB of source data, and the size must be positive."""

    def test_refuses_zero(self) -> None:
        with pytest.raises(ValidationError):
            Settings.model_validate({"DUMP_BATCH_BYTES": 0})


class TestDumpQueueLimiter:
    """The rate limit of the dump queue is off at zero."""

    def test_has_no_limiter_by_default(self) -> None:
        """Let the queue run as fast as its workers go."""
        assert Settings().dump_queue_limiter is None

    def test_limits_the_dumps_for_each_minute(self) -> None:
        """Give DBOS the number and a period of 60 seconds."""
        assert Settings(DUMP_QUEUE_RATE_LIMIT=5).dump_queue_limiter == {
            "limit": 5,
            "period": 60.0,
        }


class TestRedisClient:
    """Settings.redis() builds a client for the write address, on the database that the caller picks."""

    @staticmethod
    def kwargs(settings: Settings, db: int = 1) -> dict[str, object]:
        """Return the connection arguments of the client that the settings build."""
        return dict(settings.redis(db).connection_pool.connection_kwargs)

    def test_takes_the_host_the_port_and_the_login_of_the_address(self) -> None:
        """Read each part of the URL."""
        settings = Settings(REDIS_WRITE="redis://ana:secret@cache.test:6380/3")

        found = self.kwargs(settings)

        assert (found["host"], found["port"], found["username"], found["password"]) == (
            "cache.test",
            6380,
            "ana",
            "secret",
        )

    def test_the_database_of_the_caller_wins_over_the_one_of_the_address(self) -> None:
        """Let the cache use its own database on the same server."""
        settings = Settings(REDIS_WRITE="redis://cache.test:6379/3")

        assert self.kwargs(settings, db=7)["db"] == 7

    def test_asks_for_a_tls_connection_only_for_the_rediss_scheme(self) -> None:
        """Encrypt the connection when the address says so."""
        plain = Settings(REDIS_WRITE="redis://cache.test:6379/0").redis(1)
        secure = Settings(REDIS_WRITE="rediss://cache.test:6379/0").redis(1)

        assert plain.connection_pool.connection_class.__name__ == "Connection"
        assert secure.connection_pool.connection_class.__name__ == "SSLConnection"


class TestSecrets:
    """A password never reaches a log line or a traceback through the settings."""

    def test_shows_no_secret_in_the_text_of_the_settings(self) -> None:
        """Hide every password and key from repr and str."""
        settings = Settings.model_validate(SECRETS)

        shown = repr(settings) + str(settings)

        assert [word for word in PASSWORDS if word in shown] == []

    @pytest.mark.parametrize(
        "name",
        ["PG_DATABASE_URL", "DUCKLAKE_CATALOG_URL", "S3_ACCESS_KEY", "S3_SECRET_KEY"],
    )
    def test_has_no_default_for_a_credential(
        self, name: str, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Fail at start if the environment lacks the credential."""
        for key, value in SECRETS.items():
            monkeypatch.setenv(key, value)
        monkeypatch.delenv(name)

        with pytest.raises(ValidationError, match=name):
            Settings(_env_file=None)

    def test_gives_the_clear_value_only_on_request(self) -> None:
        """Unwrap a secret where the code connects."""
        settings = Settings.model_validate(SECRETS)

        assert settings.PG_DATABASE_URL.get_secret_value() == SECRETS["PG_DATABASE_URL"]


class TestApplicationVersion:
    """The chart and the settings start the workers on one DBOS application version."""

    def test_keeps_the_chart_and_the_setting_on_one_version(self) -> None:
        """A pod with another version than the chart value cannot continue the queued workflows."""
        values = (ROOT / "helm" / "values.yaml").read_text()
        chart_version = next(
            line.split(":", maxsplit=1)[1].strip()
            for line in values.splitlines()
            if line.strip().startswith("applicationVersion:")
        )

        assert chart_version == Settings().DBOS_APPLICATION_VERSION


class TestSnapshotLimit:
    """Snapshot retention has a positive count cap as well as an age cap."""

    def test_keeps_five_snapshots_by_default(self) -> None:
        assert Settings().DUCKLAKE_MAX_SNAPSHOTS == 5

    @pytest.mark.parametrize("value", [0, -1])
    def test_rejects_a_nonpositive_limit(self, value: int) -> None:
        with pytest.raises(ValidationError):
            Settings(DUCKLAKE_MAX_SNAPSHOTS=value)
