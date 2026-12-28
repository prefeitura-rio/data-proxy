# Sync

Sync copies selected source data into the copy that Data Proxy serves. The source owns the original rows, and sync never changes them.

You choose the tables, their copy strategy and their access rules through the console or API. A schedule or a user request starts a run.

A [schema](glossary.md#schema) groups synced tables under one API path within a project.

## How sync works

Workers inspect the source, extract changed data into temporary files and publish the new copy. The API reads the published data while workers prepare later updates.

```mermaid
{{#include diagrams/sync-overview.mmd}}
```

The first sync has no previous copy, so it extracts all selected data. Later runs compare source metadata with the last successful publication.

## Steps of a run

### 1. Start

A run waits in the sync queue until a worker takes it. The worker prepares the configured schemas and reads the configuration once for that run.

```mermaid
{{#include diagrams/sync-step-start.mmd}}
```

New schema schedules default to 02:00 UTC each day. You can change the schedule or start a run manually through the [console](console.md#runs-and-schedules).

### 2. Plan

The worker compares source metadata with stored progress and decides what needs another copy. It creates extraction tasks only for changed data.

```mermaid
{{#include diagrams/sync-step-plan.mmd}}
```

| Strategy      | How the plan treats changes                                                         |
| ------------- | ----------------------------------------------------------------------------------- |
| `full`        | Replaces the whole table when its source version or relevant configuration changes. |
| `partitioned` | Copies changed partitions and preserves unchanged partitions.                       |

If no data needs a copy, the run still checks the API definitions, then completes without publication or cache refresh.

### 3. Dump

Dump workers read the selected rows and write temporary Parquet files. Tasks run in parallel, and the parent run waits for their results.

```mermaid
{{#include diagrams/sync-step-dump.mmd}}
```

A failed task reports its output paths. Publication excludes the affected tables and can continue with other tables.

### 4. Prepare the API

The sync worker checks source columns and updates the definitions that expose the data through the API. It also updates the row rules used by API reads.

```mermaid
{{#include diagrams/sync-step-reconcile.mmd}}
```

This step also runs when source rows have not changed. A configuration change can therefore update API definitions without another data extraction.

### 5. Publish

A [publisher](glossary.md#terms) reads temporary files and writes [DuckLake](glossary.md#tools) data files. It commits their [catalog](glossary.md#terms) references. It records table progress after each commit.

```mermaid
{{#include diagrams/sync-step-publish.mmd}}
```

Schemas can publish concurrently, but each schema has one [schema writer](glossary.md#terms). Tables commit separately, so a run does not replace every table in one transaction.

### 6. Maintain

Maintenance compacts files and expires old [snapshots](glossary.md#terms) after publication. Publication and maintenance share the same schema writer, so they cannot overlap within that schema.

```mermaid
{{#include diagrams/sync-step-maintain.mmd}}
```

A separate schedule also requests maintenance every 30 minutes, including for idle catalogs. A maintenance failure does not undo the table data that publication already committed.

### 7. Finish

When definitions change, the service waits for [reader replicas](glossary.md#terms) before requesting an API reload. It removes temporary files and refreshes the cache for the schemas of the run.

```mermaid
{{#include diagrams/sync-step-finish.mmd}}
```

A new data snapshot alone needs no API schema reload. Other schemas keep their cached responses.

## Queues

A waiting run has not failed. Workers can already be busy, or another publication can still use the schema writer.
If work stays queued, ask an operator to check worker availability. The [Sync tab](console.md#runs-and-schedules) shows progress.
See [queue internals](internals/sync.md#queues) for concurrency and scheduling details.

## What you configure

Configuration lives in the database. The console and Terraform edit that state through the API, and exports show its JSON representation.

| Choice               | Effect                                                |
| -------------------- | ----------------------------------------------------- |
| Source tables        | Selects which source tables to copy.                  |
| Strategy             | Chooses whole-table replacement or partition updates. |
| Partition window     | Keeps the selected newest time partitions.            |
| Schedule             | Chooses when a schema starts a run.                   |
| Row rules and grants | Control which rows each caller can read.              |
| Cache lifetime       | Controls how long the proxy can reuse a response.     |

A running sync keeps the configuration it read at its start. Later configuration edits apply to subsequent runs.

Source column removals and type changes can affect API clients. Review those changes before starting a sync.

Use [Configuration](internals/console.md#configuration-tables) and [Terraform](terraform.md) to manage these choices.

## Observe and control a run

Use the Sync tab or the API to read progress, tasks, logs, errors and publication state. These statuses describe the run:

| Status                           | Meaning                                   | What to do                                                                    |
| -------------------------------- | ----------------------------------------- | ----------------------------------------------------------------------------- |
| `ENQUEUED`                       | The run waits for a worker.               | Wait. Ask an operator to check workers if the queue does not advance.         |
| `PENDING`                        | Execution started.                        | Inspect progress and logs. The status alone does not confirm worker activity. |
| `DELAYED`                        | The run waits for a later execution time. | Wait for that time, then check progress.                                      |
| `SUCCESS`                        | The workflow completed.                   | Check recorded errors for tables that did not refresh.                        |
| `ERROR`                          | The workflow failed.                      | Read errors and logs. Correct the cause, then retry as a new run.             |
| `CANCELLED`                      | Cancellation stopped the workflow.        | Resume the existing run or retry as a new run when needed.                    |
| `MAX_RECOVERY_ATTEMPTS_EXCEEDED` | Automatic recovery stopped.               | Read errors and logs. Correct the cause, then resume or retry.                |

Start a run for one table, one schema or every schema in scope. Cancel and resume an existing run, or retry it as a new run.

A successful control request means the action entered the queue, not that it finished. Check the run status after a worker executes the action.

See [Run controls](console.md#runs-and-schedules) and [Metrics](internals/metrics.md).

## Failures and recovery

An extraction failure can leave one table unchanged while other tables publish. Inspect recorded errors and each table's publication state, even when the run completes successfully.

A publisher failure stops the run before final cleanup and cache refresh. Neither failure nor cancellation undoes table commits that already completed.

Resume continues an existing run from its saved progress. Retry creates a new run, which reads the current configuration.

Removing a configured table or schema queues deletion of its stored copy, not its source table. Let active runs finish before removing their schemas. See [Configuration removal](console.md#remove-a-table-or-a-schema).

## What readers see

Source changes reach readers after extraction and publication. Catalog replication and cached responses can add delay, so a source write is not immediately visible through the API.

New tables have no synced rows before their first successful publication. Readers of existing tables can continue using the previously published copy while extraction runs.

Access rules still govern every API read. A successful sync grants no new access by itself.

## Snapshot retention

The default policy keeps at most five snapshots per schema catalog and expires snapshots older than seven days. It always keeps the current snapshot.

Each catalog commit creates a snapshot. One sync run can create several snapshots, so the five-snapshot limit can retain less than one day of history.

An expired [change-feed cursor](glossary.md#terms) returns 404. Rebuild the consumer state from current rows before obtaining a new cursor. See [Change feed](using.md#ducklake-change-feed).
