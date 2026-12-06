# Control a run and a schedule

A user with `control_sync` can cancel a sync run, resume it and run it again, and pause or resume a schedule or change its cron.

The resources `console.sync` and `console.schedule` validate the action and its arguments. Their private helpers check permissions, scope and workflow state. See the [RPC reference](../rpc.md).

Cancel, resume and the schedule actions enqueue a workflow in the queue `control`, and the sync worker runs it with the DBOS API. [Console layer](../architecture/console.md#run-control) shows the sequence. A sync run accepts an action only in the right status. The diagram shows the moves, and the table lists the rules:

```mermaid
%% Run statuses
stateDiagram-v2
  [*] --> ENQUEUED: start_sync
  ENQUEUED --> PENDING: a worker takes it
  PENDING --> SUCCESS
  PENDING --> ERROR
  PENDING --> MAX_RECOVERY_ATTEMPTS_EXCEEDED: the worker is lost too many times
  ENQUEUED --> CANCELLED: cancel
  PENDING --> CANCELLED: cancel
  DELAYED --> CANCELLED: cancel
  CANCELLED --> ENQUEUED: resume
  MAX_RECOVERY_ATTEMPTS_EXCEEDED --> ENQUEUED: resume
  state Ended {
    SUCCESS
    ERROR
    CANCELLED
    MAX_RECOVERY_ATTEMPTS_EXCEEDED
  }
  Ended --> [*]: run again as a new run
```


| Action | Function | Needs | Allowed statuses | Result |
| --- | --- | --- | --- | --- |
| Cancel | `sync`, action `cancel` | `control_sync` | `PENDING`, `ENQUEUED`, `DELAYED` | Stops the sync run at the next step. A dump stops at its next partition. |
| Resume | `sync`, action `resume` | `control_sync` | `CANCELLED`, `MAX_RECOVERY_ATTEMPTS_EXCEEDED` | Puts the sync run back in the `sync` queue, so the concurrency of that queue still applies. |
| Run again | `sync`, action `retry` | `control_sync` and `start_sync` | `SUCCESS`, `ERROR`, `CANCELLED`, `MAX_RECOVERY_ATTEMPTS_EXCEEDED` | Starts a new sync run through the start action, for the schemas of the old sync run that the token reaches. |

| Case | Answer |
| --- | --- |
| The token lacks `control_sync` | 403 |
| The sync run is in another status | 409 |
| The token doesn't see the sync run | 404 |

## Schedules

Each schema has one schedule, named `sync-<schema>`. It starts a sync run for that schema only, at the cron of the schedule. A new schema gets the cron of `SYNC_SCHEDULE` (`0 2 * * *`). The workflow `reconcile_schedules` makes the schedules match the schemas. It runs in its own queue, `schedules`, one at a time.

It runs at the start of a worker, and after each insert, rename or delete in `config.schemas`. A rename is an update of `name`, `project` or `short_name`, which the database refuses today. It also deletes the schedule of a removed schema, and the old global schedule `sync`.

The Sync tab lists the schedules of the schemas in the claim. Its Edit dialog changes the cron, which DBOS parses as a cron expression, including aliases such as `@daily`. The times are UTC. The schedule keeps its paused state, its context and its queue. There is no delete button, because every schema keeps one schedule. Pause the schedule to stop its runs.

A schedule doesn't backfill. A run whose time passes while no sync worker runs is skipped, so start it by hand from the Sync tab.

A schedule action needs the schema of the schedule in the `schemas` claim. A token without that schema gets 404, as for a sync run. The API acknowledges a queued change, not a completed schedule update. DBOS parses the cron in the control workflow. Invalid expressions fail that workflow and preserve the previous schedule, including its paused state. Check the workflow status and logs for asynchronous failures.

The setting `LISTEN_QUEUES` limits the queues that one worker listens to. It contains queue names separated by commas, and an empty value means every queue. The test stack runs a second worker with `LISTEN_QUEUES=control,schedules`. The browser tests therefore run the control workflows and the schedule reconcile, and never a sync run.
