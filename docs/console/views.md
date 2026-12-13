# Database views

The console reads the database through views and a few functions. This page lists the views, the views of the logs and of the sync runs and the HTTP interface.

## Views

The `syncs` schema contains the sync views that the console reads through PostgREST, and the `api` schema keeps `health` and `synced`. The `console` scenario of the end-to-end suite (`k6/scenarios/console.js`) tests them.

| View | Content |
| --- | --- |
| `runs` | Sync runs, with the status, queue, schedule, starter, times, task counts and token schemas. |
| `tasks` | The dump and publish workflows of a sync run. |
| `steps` | The steps of a sync run and its tasks, with the times and a `failed` flag. |
| `logs` | The log lines of a sync run and its tasks, read from the portable DBOS log stream. |
| `queues` | The queue settings and the number of enqueued, pending, and delayed workflows. |
| `schedules` | The schedules with their cron expression and status. |
| `errors` | The errors that the sync recorded, newest first. |
| `overview` | One row for each schema, with its tables, its last sync run and the counts of the last 24 hours. The dashboard reads it in one request. |

`config.catalog` belongs to the `config` profile, not `syncs`. It lists readable schemas and tables with their projects, physical names and `ltree` paths. An unsupported `ltree` name has an empty path. See [Configuration](configuration.md).

The maintenance job deletes a sync run with its tasks and logs after it finishes and `jobs.maintenance.workflowRetentionDays` days pass (90 by default). The views then no longer show it. A sync run that isn't finished stays. The job also deletes an error after the same number of days.

## Reading logs and runs

The run page streams the log. The route `/sync/runs/<id>/logs` sends server-sent events. Each second it reads `GET /rpc/run?id=<id>` for the status and `GET /logs?run_id=eq.<id>&logged_at=gte.<last>&order=logged_at.asc` for the lines. It sends each line once, using the pair of `workflow_id` and `position`.

The page has a Live logs switch, which is on while the sync run is active. Turn it off to stop the stream and the scrolling, and turn it on again to continue from the last line. The stream ends when the sync run finishes.

It reads `GET /rpc/run?id=<id>` and `GET /tasks?run_id=eq.<id>` for the status. `GET /overview` returns the dashboard in one request.

## HTTP interface

The console talks to PostgREST only. The `console` scenario in `k6/scenarios/console.js` tests this contract against the cluster.

- Send `Authorization: Bearer <JWT>` with a role from `rbac.toml` and scope claims for the requested objects.
- Select the profile with `Accept-Profile` on reads and `Content-Profile` on writes. Use `syncs` for sync operations, `config` for configuration, `access` for access policies and `api` for `health`, `synced` and `files`. `permissions` is in `config`.
- Send `Prefer: return=representation` to get the written row back.
- In `syncs`, read sync runs through `GET /rpc/run` and schedules through `GET /rpc/schedule`. The `runs` and `schedules` views remain available. Control them through the action overloads of the same RPC resources. Queues remain read-only.
- In `config`, create, update and delete rows through `/projects`, `/schemas` and `/tables`. Read or replace table rules through `/rpc/rules`, not `/rls`.
- `GET /rpc/current` reads the configuration document. `POST /rpc/current` previews or applies a document. Both use the `config` profile.
- `GET /rpc/permissions` in `config` tells the app which controls to show. See the [RPC reference](../rpc.md) for arguments and permissions.

| Status | Meaning |
| --- | --- |
| 200, 201 | Done, with the row or the value in the body. |
| 204 | Done, and there is nothing to return. Rule replacement answers this way. |
| 400 | The value is wrong: a rule that the configuration tables enforce, a bad queue limit, or an unknown time zone. The body has the reason. |
| 401 | No token, or an anonymous one. |
| 409 | The row clashes with another row: a duplicate key, a table in two schemas, or a schema that doesn't exist. The start action also answers 409 for a schema that isn't provisioned yet. |
| 403 | The token lacks the permission, or a row policy refuses the row. |
