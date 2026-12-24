import json
import random
import sys
from datetime import UTC, datetime, timedelta
from pathlib import Path

config = json.loads(Path(sys.argv[1]).read_text())
settings = config["tables"]
expected = {"full_table", "snapshot_table", "partitioned_table", "multi_rls_table", "big_table", "new_schema_table", "load_table"}
if set(config) != {"seed", "tables"} or set(settings) != expected or type(config["seed"]) is not int:
    raise ValueError("Invalid BigQuery seed configuration")
for name, table in settings.items():
    fields = {"rows", "partition_days"} if name in {"big_table", "partitioned_table"} else {"rows"}
    if set(table) != fields or any(type(value) is not int or value <= 0 for value in table.values()):
        raise ValueError(f"Invalid seed settings for {name}")

if len(sys.argv) > 3:
    import ssl
    import time
    import uuid
    from urllib.request import Request, urlopen

    endpoint, ca = sys.argv[3:5]
    context = ssl.create_default_context(cafile=ca)
    def call(path, body=None):
        encoded = None if body is None else json.dumps(body).encode()
        with urlopen(Request(endpoint + "/bigquery/v2/projects/test/" + path,
            data=encoded, headers={"Content-Type": "application/json"}), context=context, timeout=120) as response:
            return json.load(response)
    def query(sql):
        job = call("queries", {"query": sql, "useLegacySql": False,
            "jobReference": {"projectId": "test", "jobId": str(uuid.uuid4())}})
        deadline = time.monotonic() + 120
        while not job.get("jobComplete", False):
            if time.monotonic() > deadline:
                raise TimeoutError("Load seed query did not complete")
            time.sleep(0.1)
            job = call("queries/" + job["jobReference"]["jobId"])
        if job.get("errors"):
            raise RuntimeError(job["errors"])
    target = settings["load_table"]["rows"]
    if int(call("datasets/datasets/tables/load_table").get("numRows", 0)) != target:
        started = time.monotonic()
        query("DELETE FROM `test.datasets.load_table` WHERE TRUE")
        for lower in range(1, target + 1, 10000):
            upper = min(lower + 9999, target)
            query(f"INSERT INTO `test.datasets.load_table` "
                f"SELECT CAST(i AS STRING), CONCAT('Row ', CAST(i AS STRING)), "
                f"CONCAT('unit_', CAST(MOD(i, 5) + 1 AS STRING)), "
                f"STRUCT(CASE MOD(i, 3) WHEN 0 THEN 'active' WHEN 1 THEN 'inactive' ELSE 'pending' END AS status, "
                f"'alpha' AS tags), CURRENT_DATE() FROM UNNEST(GENERATE_ARRAY({lower}, {upper})) AS i")
            print(f"Load source rows: {upper}/{target}", flush=True)
        print(f"Load source seed seconds: {time.monotonic() - started:.3f}", flush=True)
    sys.exit(0)

rng = random.Random(config["seed"])
today = datetime.now(UTC).date()
units = [f"unit_{i}" for i in range(1, 6)]
regions = [f"region_{i}" for i in range(1, 4)]
groups = [f"group_{i}" for i in range(1, 4)]
statuses = ["active", "inactive", "pending"]

def column(name, kind="STRING", **options):
    return {"name": name, "type": kind, "mode": "REQUIRED", **options}

full_columns = [column("id"), column("name"), column("unit_id"),
    column("metadata", "RECORD", mode="NULLABLE", fields=[
        column("status", mode="NULLABLE"), column("tags", mode="NULLABLE")])]

def full_row(i):
    return {"id": str(i + 1), "name": f"Row {rng.getrandbits(32):08x}",
        "unit_id": rng.choice(units), "metadata": {
            "status": rng.choice(statuses), "tags": rng.choice([None, "alpha", "beta", "gamma"])}}

tables = []
for name, table in settings.items():
    n = table["rows"]
    metadata = {}
    if name in {"full_table", "big_table", "load_table"}:
        columns = full_columns
        rows = [] if name == "load_table" else [full_row(i) for i in range(n)]
        if name in {"big_table", "load_table"}:
            columns = [*columns, column("date", "DATE")]
            for row in rows:
                row["date"] = (today - timedelta(days=rng.randrange(table["partition_days"]))).isoformat()
    elif name == "new_schema_table":
        columns = full_columns
        rows = [{"id": str(i + 1), "name": f"Row {i + 1}", "unit_id": units[i % len(units)],
            "metadata": {"status": statuses[i % len(statuses)], "tags": None}} for i in range(n)]
    elif name == "snapshot_table":
        columns = [column("id"), column("version"), column("unit_id")]
        rows = [{"id": "snapshot-row" if i == 0 else f"snapshot-row-{i + 1}",
            "version": "A", "unit_id": "unit_1"} for i in range(n)]
    elif name == "partitioned_table":
        columns = [column("id"), column("date", "DATE"), column("status"), column("unit_id")]
        rows = [{"id": str(i + 1),
            "date": (today - timedelta(days=rng.randrange(table["partition_days"]))).isoformat(),
            "status": rng.choice(statuses), "unit_id": rng.choice(units)} for i in range(n)]
    elif name == "multi_rls_table":
        columns = [column("id"), column("name"), column("region_id"), column("group_id")]
        rows = [{"id": str(i + 1), "name": f"Row {rng.getrandbits(32):08x}",
            "region_id": rng.choice(regions), "group_id": rng.choice(groups)} for i in range(n)]
    if "partition_days" in table:
        metadata["timePartitioning"] = {"type": "DAY", "field": "date"}
    tables.append({"id": name, "columns": columns, "data": rows, "metadata": metadata})
tables.append({"id": "failing_table", "columns": [column("id"), column("date", "DATE"), column("unit_id")],
    "data": [{"id": "1", "date": today.isoformat(), "unit_id": "unit_1"}],
    "metadata": {"timePartitioning": {"type": "DAY", "field": "date"}, "requirePartitionFilter": True}})
document = {"projects": [{"id": "test", "datasets": [{"id": "datasets", "tables": tables}]}]}
destination = Path(sys.argv[2])
temporary = destination.with_suffix(".tmp")
temporary.write_text(json.dumps(document))
temporary.replace(destination)
