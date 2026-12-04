from sync import schema
from sync.templates import render_template
from tests.fixtures.types import RecordedConnection


class TestNotifyPostgrest:
    """The reload message goes out after the schema change, and the transaction commits."""

    async def test_sends_the_reload_template_and_commits(self) -> None:
        connection = RecordedConnection()

        await schema.notify_postgrest(connection)  # type: ignore[arg-type]

        assert connection.statements == [
            (
                "execute",
                render_template(
                    "postgres/notify_postgrest", {"schema": schema.schema()}
                ),
                None,
            )
        ]
        assert connection.commits == 1
