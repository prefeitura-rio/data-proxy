# Console layer

The console shows the system to people and changes its configuration. It's a web app with a database as its API. The browser never calls PostgREST, and the SvelteKit server calls it with the token of the user.

## Parts

| Part | Work |
| --- | --- |
| Console server | Signs people in, keeps the session, and calls PostgREST. It also signs the file links of the query tab. |
| Notebook site | A static site on its own origin. It runs the notebook of the query tab in the browser. |
| Identity provider | Signs people in and issues the tokens. |
| PostgREST | Serves the `config`, `console`, `syncs` and `api` schemas as an API. |
| `config` schema | Configuration tables, audit history and the `current` and `rules` RPCs. |
| `syncs` schema | The sync views and the `run` and `schedule` RPCs. The database checks every permission. |
| `api` schema | The views `health` and `synced`, and the `files` RPC. |
| `console` schema | Three wrappers for one release: `health`, `synced` and `permissions`. |
| Sync worker | Takes the workflows that the console queues. A worker that listens to the `control` queue runs the control actions. |
| `ducklake` database | The console reads the file lists, and it stores the sealed storage secrets in `signer.keys`. The catalog reader `duckdb` can also read that table. |
| SeaweedFS | Stores the Parquet files. The console creates one storage identity for each schema. |

## Requests

The diagram shows how the console loads a page, starts a sync run and edits the configuration. [Application](../console/app.md) shows the sign-in, and [Query tab](../console/query.md) shows the query tab.

```mermaid
{{#include ../diagrams/console-requests.mmd}}
```

See [Console](../console/index.md) for the pages of the app and its database views.

## Run control

A console user can cancel a sync run. The same path serves resume and the schedule actions. The console never changes a workflow itself. The database function checks the permission, the schemas and the status, and then it queues a workflow in the `control` queue. A sync worker runs that workflow with the DBOS API.

```mermaid
{{#include ../diagrams/run-control-sequence.mmd}}
```

See [Control a run and a schedule](../console/runs.md) for the allowed statuses and the error codes.
