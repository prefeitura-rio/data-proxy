import asyncio
import importlib
import signal
from collections.abc import Callable
from typing import override

import pytest

from sync.dbos import main as dbos_main
from sync.settings import settings
from tests.fixtures.types import (
    RecordedOptions,
    RecordingDbos,
)

STOPPING = [signal.SIGTERM, signal.SIGINT]


@pytest.mark.usefixtures("recording_dbos")
class TestServe:
    """Startup creates the queues and the schedule when they are missing, and never overwrites them."""

    @pytest.mark.asyncio
    async def test_leaves_the_stored_queues_alone(self) -> None:
        """Seed each queue once, so a limit that the console changed survives a restart."""
        await dbos_main.serve()

        assert RecordingDbos.queues == [
            ("sync", "never_update"),
            ("dump", "never_update"),
            ("publish", "never_update"),
            ("proxy", "never_update"),
            ("provision", "never_update"),
            ("control", "never_update"),
            ("schedules", "never_update"),
        ]

    @pytest.mark.asyncio
    async def test_listens_to_every_queue_by_default(self) -> None:
        """A worker of the chart runs every kind of work."""
        await dbos_main.serve()

        assert RecordingDbos.listened == [
            "sync",
            "dump",
            "publish",
            "proxy",
            "provision",
            "control",
            "schedules",
        ]

    @pytest.mark.asyncio
    async def test_listens_only_to_the_queues_that_the_setting_names(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """The test stack runs a worker that only controls runs and schedules."""
        monkeypatch.setattr(settings, "LISTEN_QUEUES", "control")

        await dbos_main.serve()

        assert RecordingDbos.listened == ["control"]

    @pytest.mark.asyncio
    async def test_runs_one_provision_at_a_time(self) -> None:
        """A change during a run queues the next run, which must wait for the running one to end."""
        await dbos_main.serve()

        assert RecordingDbos.concurrency["provision"] == 1

    @pytest.mark.asyncio
    async def test_runs_one_reconcile_of_the_schedules_at_a_time(self) -> None:
        """Two reconciles at once would both create the schedule of a new schema."""
        await dbos_main.serve()

        assert RecordingDbos.concurrency["schedules"] == 1

    @pytest.mark.asyncio
    async def test_queues_one_reconcile_of_the_schedules(self) -> None:
        """Make one schedule for each schema, and drop the old global one, in a queue that runs one reconcile at a time."""
        await dbos_main.serve()

        assert RecordingDbos.enqueued == [("schedules", "reconcile_schedules")]

    @pytest.mark.asyncio
    async def test_asks_dbos_to_queue_one_reconcile_at_a_time(self) -> None:
        """The deduplication id lets DBOS refuse a second reconcile while the first waits."""
        await dbos_main.serve()

        assert RecordingDbos.options == [{"deduplication_id": "reconcile_schedules"}]

    @pytest.mark.asyncio
    async def test_starts_when_dbos_refuses_the_reconcile_because_one_waits(
        self,
    ) -> None:
        """Two workers that start together queue one reconcile, and the second one goes on."""
        RecordingDbos.deduplicated = True

        await dbos_main.serve()

        assert RecordingDbos.enqueued == []


class TestShutdown:
    """A worker that gets SIGTERM stops taking work and gives the running workflows time to end."""

    @pytest.mark.asyncio
    @pytest.mark.parametrize("stopping", STOPPING)
    async def test_waits_for_the_running_workflows_when_a_signal_comes(
        self, monkeypatch: pytest.MonkeyPatch, stopping: signal.Signals
    ) -> None:
        """Kubernetes sends SIGTERM at a rollout. DBOS stops its queues in destroy, and waits for the workflows that it holds."""
        RecordingDbos.destroyed = []
        handlers: dict[signal.Signals, Callable[[], None]] = {}
        registered = asyncio.Event()

        class Loop:
            def add_signal_handler(
                self, sent: signal.Signals, callback: Callable[[], None]
            ) -> None:
                handlers[sent] = callback
                if len(handlers) == len(STOPPING):
                    registered.set()

        monkeypatch.setattr(dbos_main, "DBOS", RecordingDbos)
        monkeypatch.setattr(dbos_main, "SetEnqueueOptions", RecordedOptions)
        monkeypatch.setattr(dbos_main, "get_running_loop", Loop)
        monkeypatch.setattr(settings, "DBOS_SHUTDOWN_TIMEOUT_SECONDS", 42)
        serving = asyncio.create_task(dbos_main.serve())
        async with asyncio.timeout(2):
            await registered.wait()

        assert RecordingDbos.destroyed == []

        handlers[stopping]()
        await serving

        assert RecordingDbos.destroyed == [42]

    @pytest.mark.asyncio
    async def test_installs_the_handlers_before_it_launches_dbos(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """A SIGTERM that comes while DBOS starts must not meet the default action, which kills the worker at once."""
        events: list[str] = []

        class Dbos(RecordingDbos):
            @classmethod
            @override
            def launch(cls) -> None:
                events.append("launch")

        class Loop:
            def add_signal_handler(
                self, _: signal.Signals, callback: Callable[[], None]
            ) -> None:
                events.append("handler")
                callback()

        monkeypatch.setattr(dbos_main, "DBOS", Dbos)
        monkeypatch.setattr(dbos_main, "SetEnqueueOptions", RecordedOptions)
        monkeypatch.setattr(dbos_main, "get_running_loop", Loop)

        await dbos_main.serve()

        assert events.index("launch") > max(
            i for i, event in enumerate(events) if event == "handler"
        )


class TestMain:
    def test_runs_the_application_on_uvloop(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Run the application on uvloop, so DBOS adopts it as its main loop."""
        loops: list[str] = []

        async def serve() -> None:
            loops.append(type(asyncio.get_running_loop()).__module__)

        monkeypatch.setattr(dbos_main, "serve", serve)

        dbos_main.main()

        assert loops == ["uvloop"]


def test_dbos_can_send_logs_to_otlp() -> None:
    """DBOS imports this module when OTLP is on, and the sync image starts only with it."""
    importlib.import_module("opentelemetry.instrumentation.logging.handler")
