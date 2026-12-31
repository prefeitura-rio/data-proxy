"""Seed the local BigQuery emulator.

fixtures CONFIG OUTPUT      Write the emulator data file from the seed configuration.
load CONFIG ENDPOINT CA     Fill the load table through SQL batches.
"""

import json
import random
import ssl
import sys
import time
import uuid
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from pathlib import Path
from urllib.request import Request, urlopen


PARTITIONED = {"big_table", "partitioned_table"}
UNITS = [f"unit_{i}" for i in range(1, 6)]
REGIONS = [f"region_{i}" for i in range(1, 4)]
GROUPS = [f"group_{i}" for i in range(1, 4)]
STATUSES = ["active", "inactive", "pending"]
BATCH_ROWS = 10000
TIMEOUT_SECONDS = 120

TABLES = {
    "full_table",
    "snapshot_table",
    "partitioned_table",
    "multi_rls_table",
    "big_table",
    "new_schema_table",
    "load_table",
}

def load_config(path):
    config = json.loads(Path(path).read_text())
    settings = config["tables"]

    if set(config) != {"seed", "tables"} or set(settings) != TABLES or type(config["seed"]) is not int:
        raise ValueError("Invalid BigQuery seed configuration")

    for name, table in settings.items():
        fields = {"rows", "partition_days"} if name in PARTITIONED else {"rows"}

        if set(table) != fields or any(type(value) is not int or value <= 0 for value in table.values()):
            raise ValueError(f"Invalid seed settings for {name}")

    return config


def column(name, kind="STRING", **options):
    return {"name": name, "type": kind, "mode": "REQUIRED", **options}


def metadata_column():
    return column(
        "metadata",
        "RECORD",
        mode="NULLABLE",
        fields=[column("status", mode="NULLABLE"), column("tags", mode="NULLABLE")],
    )


def full_columns():
    return [column("id"), column("name"), column("unit_id"), metadata_column()]


def random_day(rng, today, days):
    return (today - timedelta(days=rng.randrange(days))).isoformat()


def full_row(rng, i):
    return {
        "id": str(i + 1),
        "name": f"Row {rng.getrandbits(32):08x}",
        "unit_id": rng.choice(UNITS),
        "metadata": {"status": rng.choice(STATUSES), "tags": rng.choice([None, "alpha", "beta", "gamma"])},
    }


def full_table(name, table, rng, today):
    columns = full_columns()
    rows = [] if name == "load_table" else [full_row(rng, i) for i in range(table["rows"])]

    if name in {"big_table", "load_table"}:
        columns.append(column("date", "DATE"))

        for row in rows:
            row["date"] = random_day(rng, today, table["partition_days"])

    return columns, rows


def new_schema_table(table):
    rows = [
        {
            "id": str(i + 1),
            "name": f"Row {i + 1}",
            "unit_id": UNITS[i % len(UNITS)],
            "metadata": {"status": STATUSES[i % len(STATUSES)], "tags": None},
        }
        for i in range(table["rows"])
    ]

    return full_columns(), rows


def snapshot_table(table):
    rows = [
        {"id": "snapshot-row" if i == 0 else f"snapshot-row-{i + 1}", "version": "A", "unit_id": "unit_1"}
        for i in range(table["rows"])
    ]
    return [column("id"), column("version"), column("unit_id")], rows


def partitioned_table(table, rng, today):
    rows = [
        {
            "id": str(i + 1),
            "date": random_day(rng, today, table["partition_days"]),
            "status": rng.choice(STATUSES),
            "unit_id": rng.choice(UNITS),
        }
        for i in range(table["rows"])
    ]
    return [column("id"), column("date", "DATE"), column("status"), column("unit_id")], rows


def multi_rls_table(table, rng):
    rows = [
        {
            "id": str(i + 1),
            "name": f"Row {rng.getrandbits(32):08x}",
            "region_id": rng.choice(REGIONS),
            "group_id": rng.choice(GROUPS),
        }
        for i in range(table["rows"])
    ]
    return [column("id"), column("name"), column("region_id"), column("group_id")], rows


def build_table(name, table, rng, today):
    match name:
        case "full_table" | "big_table" | "load_table":
            columns, rows = full_table(name, table, rng, today)
        case "new_schema_table":
            columns, rows = new_schema_table(table)
        case "snapshot_table":
            columns, rows = snapshot_table(table)
        case "partitioned_table":
            columns, rows = partitioned_table(table, rng, today)
        case _:
            columns, rows = multi_rls_table(table, rng)

    metadata = {"timePartitioning": {"type": "DAY", "field": "date"}} if "partition_days" in table else {}

    return {"id": name, "columns": columns, "data": rows, "metadata": metadata}


def failing_table(today):
    return {
        "id": "failing_table",
        "columns": [column("id"), column("date", "DATE"), column("unit_id")],
        "data": [{"id": "1", "date": today.isoformat(), "unit_id": "unit_1"}],
        "metadata": {"timePartitioning": {"type": "DAY", "field": "date"}, "requirePartitionFilter": True},
    }


def write_fixtures(config_path, output):
    config = load_config(config_path)
    rng = random.Random(config["seed"])
    today = datetime.now(UTC).date()
    tables = [build_table(name, table, rng, today) for name, table in config["tables"].items()]
    tables.append(failing_table(today))
    document = {"projects": [{"id": "test", "datasets": [{"id": "datasets", "tables": tables}]}]}
    destination = Path(output)
    temporary = destination.with_suffix(".tmp")
    temporary.write_text(json.dumps(document))
    temporary.replace(destination)


@dataclass(frozen=True)
class Emulator:
    endpoint: str
    context: ssl.SSLContext

    def call(self, path, body=None):
        encoded = None if body is None else json.dumps(body).encode()
        request = Request(
            f"{self.endpoint}/bigquery/v2/projects/test/{path}",
            data=encoded,
            headers={"Content-Type": "application/json"},
        )

        with urlopen(request, context=self.context, timeout=TIMEOUT_SECONDS) as response:
            return json.load(response)

    def query(self, sql):
        reference = {"projectId": "test", "jobId": str(uuid.uuid4())}
        job = self.call("queries", {"query": sql, "useLegacySql": False, "jobReference": reference})
        deadline = time.monotonic() + TIMEOUT_SECONDS

        while not job.get("jobComplete", False):
            if time.monotonic() > deadline:
                raise TimeoutError("The load query did not complete")

            time.sleep(0.1)
            job = self.call("queries/" + reference["jobId"])

        if job.get("errors"):
            raise RuntimeError(job["errors"])


def insert_statement(lower, upper):
    return (
        "INSERT INTO `test.datasets.load_table` "
        "SELECT CAST(i AS STRING), CONCAT('Row ', CAST(i AS STRING)), "
        "CONCAT('unit_', CAST(MOD(i, 5) + 1 AS STRING)), "
        "STRUCT(CASE MOD(i, 3) WHEN 0 THEN 'active' WHEN 1 THEN 'inactive' ELSE 'pending' END AS status, "
        "'alpha' AS tags), CURRENT_DATE() "
        f"FROM UNNEST(GENERATE_ARRAY({lower}, {upper})) AS i"
    )


def load_rows(config_path, endpoint, ca):
    target = load_config(config_path)["tables"]["load_table"]["rows"]
    emulator = Emulator(endpoint, ssl.create_default_context(cafile=ca))

    if int(emulator.call("datasets/datasets/tables/load_table").get("numRows", 0)) == target:
        return

    started = time.monotonic()
    emulator.query("DELETE FROM `test.datasets.load_table` WHERE TRUE")

    for lower in range(1, target + 1, BATCH_ROWS):
        upper = min(lower + BATCH_ROWS - 1, target)
        emulator.query(insert_statement(lower, upper))
        print(f"Load source rows: {upper}/{target}", flush=True)

    print(f"Load source seed seconds: {time.monotonic() - started:.3f}", flush=True)


def main(arguments):
    command, *rest = arguments or [""]
    match command, rest:
        case "fixtures", [config, output]:
            write_fixtures(config, output)
        case "load", [config, endpoint, ca]:
            load_rows(config, endpoint, ca)
        case _:
            sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
