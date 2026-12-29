# Console and notebook internals

**Read this when** you change the sign-in, the signed file links or the notebook site.

| Job                      | Code                                                                                   |
| ------------------------ | -------------------------------------------------------------------------------------- |
| Server hooks and sign-in | `console/ui/src/hooks.server.ts`, `console/ui/src/routes/auth/`                        |
| Pages                    | `console/ui/src/routes/`                                                               |
| Shared code              | `console/ui/src/lib/`                                                                  |
| Notebook site            | `console/notebooks/src/`, `console/notebooks/notebooks/`, `console/notebooks/serve.ts` |
| Chart objects            | `chart/templates/deployment-console.yaml`, `chart/templates/deployment-notebooks.yaml` |

> **Watch out**
>
> - Credentials stay on the server. The browser never gets a storage key, only a signed link.
> - The notebook and the console are two trust boundaries. Check the origin of every message.

The console authorizes file access and gives the notebook temporary signed links. This page describes credential isolation, the notebook runtime and log delivery.

## Notebook usage and file access

Choose a project, a schema and the tables in the Query tab, then open the notebook. Data processing runs in the browser.

### Query helper

The notebook provides `query(sql, limit=100_000)`. It returns a Polars DataFrame and limits the number of returned rows.

```python
await query('select * from "people" limit 15')
```

Use the short names of the selected tables. Keep `await` before the query and use the supplied helper rather than another DuckDB connection.
Limit results to protect browser memory.

### Edit and export

Add Python cells and run them in the notebook. Press Run once, then save with Ctrl+S before choosing Export, Python.

The exported Python file contains the cells. Data Proxy does not insert temporary signed links into the notebook source. The notebook follows the console theme.

### Link refresh and errors

Links last five minutes. The console refreshes them while the notebook stays connected, so keep the console page open.
Reopen the notebook from the console if it reports expired links.

| Result                           | Meaning and action                                     |
| -------------------------------- | ------------------------------------------------------ |
| 403 from the file-access request | Check `read_files` and the requested schema scope.     |
| 409 for encrypted files          | Encrypted schemas do not support browser file queries. |
| No published files               | Sync the table before querying it.                     |

See [What scopes the links](#what-scopes-the-links) for authorization checks and GET-only links, including why a HEAD request can return 403.
See [Kubernetes ingress](../k8s.md#ingress) for browser connectivity to storage.

## How a grant works

The grant that the console server builds for one schema has four steps, which the diagram shows:

```mermaid
{{#include ../diagrams/query-tab-grant.mmd}}
```

1. **Authorize.** The server calls `GET /rpc/files?schema=<schema>&table=<source table>` with the token of the user. `api.files` needs `read_files` and checks the schemas of the token.
   - It answers 403 for unknown names, objects outside the token scope and tokens without the required permission.
   - It answers 409 for a schema with encrypted files, because the browser has no key.
2. **List.** The server connects to the catalog database with the `console_signer` login and runs `SET LOCAL ROLE schema_<name>` for the schema that step 1 authorized. That role reads the metadata of its schema only. The server reads the data files and the delete files of each table at the latest snapshot.
3. **Sign.** The server signs a `GET` link for each listed path, valid for 5 minutes. PostgREST returns paths, not signing credentials. The catalog stores sealed credential secrets.
   - The credential is the identity of that schema. It is a user in the storage with a policy that allows `s3:GetObject` on the folder of the schema and nothing else.
   - The console makes the identity on the first query of the schema, through the IAM API of the storage, with an admin credential (`S3_ADMIN_ACCESS_KEY`, `S3_ADMIN_SECRET_KEY`).
   - The storage shows the secret of a key only once, so the console seals it and stores it in `signer.keys` in the catalog database.
   - An advisory lock keeps two replicas from making two keys.
   - Without the admin credential, every schema signs with one read-only credential. A storage that cannot limit a credential to a prefix, such as GCS, does the same.
4. **Send.** The page sends `{ schema, tables, expiresAt }` to the notebook with `postMessage` and the exact origin of the notebook. It sends a new grant every 4 minutes. The notebook builds one view for each table. A data file with a delete file becomes an anti join that removes the deleted rows, so the counts match the database.

## What scopes the links

Three layers scope the links to one schema:

| Layer                | What it checks                                                                                                                              | What it stops                                                               |
| -------------------- | ------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------- |
| Application database | `read_files`, the schema in the `schemas` claim, that the table exists, and that the schema is not encrypted. PostgREST verifies the token. | A user who asks for a schema outside the claim.                             |
| Catalog role         | The role `schema_<name>` reads the metadata of its schema only.                                                                             | The console server that lists the files of another schema by mistake.       |
| Signed links         | A link works for one object and one signature. A credential limited to the prefix of a schema cannot sign a key outside it.                 | A path that is not in the list, a changed key, and a link for another file. |

The layers protect against a partial bug, such as a wrong table name or a path that a user supplies. They do not protect against a stolen console server, which stores the catalog login and the signing credentials. PostgREST verifies the token, and the application database checks permissions and scope. The server must therefore call `files` first, and use the schema that it authorizes for the other two layers.

Row-level security does not apply to the files. A user with `read_files` reads every row of the tables of their schemas, and roles with `read_files` can use it.

Every link is a `GET`. A `HEAD` request on a link signed for `GET` answers 403, and so does a changed signature. With one read-only credential, the first two layers are the only scope.

## Objects behind the grant

- `provision` creates the role `schema_<name>` with the schema and drops it with the schema. The role has no login. It reads the metadata schema of its schema, now and for the tables that DuckLake creates later.
- The bootstrap migration creates the `console_signer` login without inheritance, with its password in the Secret `<release>-signer`. The login is a member of every `schema_<name>` role and must switch into one.
- Goose[^goose] creates `signer.keys` in the catalog database. Only that login reads and writes it, and the drop of a schema deletes its row.
- The step `cleanup_s3_credentials` deletes the identity `sig_<schema>` of a schema that left the configuration. It runs in `provision_schemas` and `cleanup_tables`, only when `S3_IDENTITIES` is `true`. The chart sets that with `console.storage.perSchemaIdentities`.

## Storage setup

The bucket needs a cross-origin resource sharing (CORS) rule for the notebook origin. The rule allows `GET`, `HEAD` and the `Range` header, and it exposes `Content-Length`, `Content-Range`, `ETag` and `Accept-Ranges`. Without `Content-Range`, DuckDB fails with the message No magic bytes found. Set `s3.bootstrap.corsOrigins`, and the bootstrap Job sets the rule through the S3 API. It skips a GCS endpoint, which needs its own command.

The notebook origin sends a Content Security Policy that allows only its own files and the storage host. [Notebook runtime](#notebook-runtime) describes the build of the site.

## Notebook runtime

The console sends signed file links to the isolated notebook. DuckDB-WASM uses those links to read Parquet files directly from object storage.

```mermaid
{{#include ../diagrams/notebook-flow.mmd}}
```

## What the site contains

The site is static and loads its runtime dependencies from its own origin. It has these parts:

- **A marimo notebook** (`notebooks/query.py`), exported with `marimo export html-wasm --offline`. Python runs in Pyodide. The notebook is in edit mode, so the user can write cells. The user presses Run once, and presses Ctrl+S before Export, Python, because marimo exports an empty file without the save. The file has the cells and no link, because a grant never enters the code. The page hides the SQL button of marimo. A SQL cell runs on the DuckDB of Pyodide, which cannot see the signed links, so use `query` in a Python cell.
- **DuckDB-WASM**, with the Parquet extension on the same site. The policy of the site blocks the public repository, so the helper points `custom_extension_repository` to this site.
- **`src/helper.ts`**, in the Python worker. For each table it registers the signed links and creates a view. A data file with a delete file becomes an anti join on the row number, so a count matches the database. A new grant replaces the files, so an open notebook keeps working after the first links expire.
- **`src/bridge.ts`**, in the page. It accepts a grant only from the console that embeds the page, and it passes it to the worker. Both scripts check a grant with the valibot schema of `src/messages.ts`. They report `ready`, `applied`, `error` and a policy violation to the console.

The notebook follows the theme of the console. The console sends the message `theme` (`light` or `dark`) when the notebook is ready and each time the user switches the theme. The notebook starts in the light theme until the first message arrives.

## Build and serve

Run `console:build:nb` to build the site into `console/notebooks/site`. The header of `build.nu` lists its inputs. The console image contains the site. The chart starts that image a second time with `node notebooks/serve.ts`, as its own Deployment on its own host.

The server sends a Content Security Policy. The page can send data only to itself and to the storage host, and only the console can embed the page. `console/notebooks/serve.ts` builds the policy, and the chart builds the same string. The header of `serve.ts` explains the policy and the cells.

## Log delivery

The run page streams the log. The route `/sync/runs/<id>/logs` sends server-sent events. Each second it reads `GET /rpc/run?id=<id>` for the status and `GET /logs?run_id=eq.<id>&logged_at=gte.<last>&order=logged_at.asc` for the lines. It sends each line once, using the pair of `workflow_id` and `position`.

The page has a Live logs switch, which is on while the sync run is active. Turn it off to stop the stream and the scrolling, and turn it on again to continue from the last line. The stream ends when the sync run finishes.

It reads `GET /rpc/run?id=<id>` and `GET /tasks?run_id=eq.<id>` for the status. `GET /overview` returns the dashboard in one request.

## Configuration imports

The scenario "The exported document imports again" in `console/ui/tests/features/config.feature` exports the document, previews it with no change and applies it.

## Sessions and routes

```mermaid
{{#include ../diagrams/console-sign-in.mmd}}
```

The app signs in people with OpenID Connect: the authorization code flow with PKCE and a `state` value. The server keeps the access token and the refresh token in an encrypted cookie. The cookie is `httpOnly`, `SameSite=Lax` and host-only.

The token is too long for one cookie, so the server splits the sealed value into pieces of 3500 characters. The server refreshes the token 60 seconds before it expires, and a failed refresh sends the user back to the sign-in page. Every request that changes data must come from the origin of the console, or the server answers 403.

`GET /rpc/permissions` decides which tabs and buttons the user sees, and the database still checks every call. A token with no `role` claim shows the no-access page. The database takes it for an anonymous request, and a new sign-in would give the same token. The routes are `/sync`, `/sync/runs/<id>`, `/config`, `/access` and `/query`.

The app has these routes besides the tab pages. Every route sits under the path `/console` of the API host, so `/healthz` is `/console/healthz`. Every request that changes data also needs the console origin, as described above.

| Route                  | Method | Sign-in | Work                                                                                                                                                                                                                                                                                                                                                                                                             |
| ---------------------- | ------ | ------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `/auth/login`          | GET    | No      | Makes a PKCE pair and a `state`, stores them in a cookie for ten minutes, and redirects to the identity provider. The query `next` names the page to open after the sign-in. The default is `/sync`.                                                                                                                                                                                                             |
| `/auth/callback`       | GET    | No      | Checks the `state`, exchanges the code, writes the session cookie, and redirects to `next`. The cookies use the path `/console`, so the browser does not send them to the API. It accepts only a path on the console. It answers 400 when the answer does not match the request.                                                                                                                                 |
| `/auth/logout`         | POST   | No      | Deletes the session cookie. It redirects to the end-session address of the identity provider, or to `/auth/login` when the provider has none.                                                                                                                                                                                                                                                                    |
| `/config/export`       | GET    | Yes     | Downloads `data-proxy-config.json`, which `config.current()` builds from the rows that the user may read.                                                                                                                                                                                                                                                                                                                     |
| `/query/grant`         | POST   | Yes     | Takes `{schema, tables}` and returns the signed links for the files of those tables. It needs `read_files` and the schema, which `api.files()` checks. It answers 503 when the query tab lacks configuration.                                                                                                                                                                                                    |
| `/sync/runs/<id>/logs` | GET    | Yes     | Streams the status and the new log lines of the run as server-sent events. It reads each second until the sync run finishes or the page leaves. The query `after`, or the header `Last-Event-ID` of a reconnect, limits the lines to a later time. The query `settle` keeps the stream open for 30 seconds after the status finishes, because a resume or a retry may follow. It answers 404 for an unknown run. |
| `/healthz`             | GET    | No      | Answers `ok`. The probes of the Deployment use it.                                                                                                                                                                                                                                                                                                                                                               |

The code of the app is in `console/ui/src`:

- `lib/server/` contains the session, the OpenID Connect client, the PostgREST client, the catalog reader and the signer.
- `lib/types.ts` contains the types of the rows. Write the types by hand. Update them in the same commit that changes a view.

## Database and storage

| Part                | Work                                                                                                                                               |
| ------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------- |
| PostgREST           | Serves the `config`, `syncs` and `api` schemas as an API.                                                                                          |
| `config` schema     | Configuration tables, audit history and the `current` and `rules` RPCs.                                                                            |
| `syncs` schema      | The sync views and the `run` and `schedule` RPCs. The database checks every permission.                                                            |
| `api` schema        | The views `health` and `synced`, and the `files` RPC.                                                                                              |
| `ducklake` database | The console reads the file lists, and it stores the sealed storage secrets in `signer.keys`. The catalog reader `duckdb` can also read that table. |
| SeaweedFS           | Stores the Parquet files. The console creates one storage identity for each schema.                                                                |

## Database views

The console reads the database through views and a few functions. This page lists the views, the views of the logs and of the sync runs and the HTTP interface.

### Views

The `syncs` schema contains the sync views that the console reads through PostgREST, and the `api` schema keeps `health` and `synced`. The `operations` journey in `k6/scenarios/operations.js` tests them.

| View        | Content                                                                                                                                 |
| ----------- | --------------------------------------------------------------------------------------------------------------------------------------- |
| `runs`      | Sync runs, with the status, queue, schedule, starter, times, task counts and token schemas.                                             |
| `tasks`     | The dump and publish workflows of a sync run.                                                                                           |
| `steps`     | The steps of a sync run and its tasks, with the times and a `failed` flag.                                                              |
| `logs`      | The log lines of a sync run and its tasks.                                                                                              |
| `queues`    | The queue settings and the number of enqueued, pending, and delayed workflows.                                                          |
| `schedules` | The schedules with their cron expression and status.                                                                                    |
| `errors`    | The errors that the sync recorded, newest first.                                                                                        |
| `overview`  | One row for each schema, with its tables, its last sync run and the counts of the last 24 hours. The dashboard reads it in one request. |

`config.catalog` belongs to the `config` profile, not `syncs`. It lists readable schemas and tables with their projects, physical names and `ltree` paths. An unsupported `ltree` name has an empty path. See [Configuration](console.md#configuration-tables).

The maintenance job deletes a sync run with its tasks and logs after it finishes and `jobs.maintenance.workflowRetentionDays` days pass (90 by default). The views then no longer show it. A sync run that is not finished stays. The job also deletes an error after the same number of days.

### Reading logs and runs

The run page displays its status, tasks and log lines. Live logs update while the run is active and stop when the run finishes.

Use the Live logs switch to pause updates and scrolling, or enable it to continue.

### HTTP interface

The console talks to PostgREST only. The k6[^k6] user journeys test this contract against the cluster.

- Send `Authorization: Bearer <JWT>` with a role from `rbac.json` and scope claims for the requested objects.
- Select the profile with `Accept-Profile` on reads and `Content-Profile` on writes. The [RPC reference](../rpc.md#endpoints) lists the profiles and endpoints.
- Send `Prefer: return=representation` to get the written row back.
- In `syncs`, read sync runs through `GET /rpc/run` and schedules through `GET /rpc/schedule`. The `runs` and `schedules` views remain available. Control them through the action overloads of the same RPC resources. Queues remain read-only.
- In `config`, create, update and delete rows through `/projects`, `/schemas` and `/tables`. Read or replace table rules through `/rpc/rules`, not `/rls`.
- Read deployment connection names and adapter types through `/connections?select=name,type`. Request roles cannot modify this registry.
- The app reads the configuration through `/rpc/current` and shows only the controls that `/rpc/permissions` allows.

| Status   | Meaning                                                                                                                                                                                 |
| -------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 200, 201 | Done, with the row or the value in the body.                                                                                                                                            |
| 204      | Done, and there is nothing to return. Rule replacement answers this way.                                                                                                                |
| 400      | The value is wrong: a rule that the configuration tables enforce, a bad queue limit, or an unknown time zone. The body has the reason.                                                  |
| 401      | No token, or an anonymous one.                                                                                                                                                          |
| 409      | The row clashes with another row: a duplicate key, a table in two schemas, or a schema that does not exist. The start action also answers 409 for a schema that is not provisioned yet. |
| 403      | The token lacks the permission, or a row-level security policy refuses the row.                                                                                                                        |

## Configuration tables

The sync configuration is data in four tables of the `config` profile. The deployment supplies a separate read-only connection registry.

| Table      | Contains                                                                                                                        |
| ---------- | ------------------------------------------------------------------------------------------------------------------------------- |
| `projects` | One row per project: `name`. A project has schemas.                                                                             |
| `schemas`  | One row per synced schema: `project`, `short_name`, `name`, required `connection`, `claim`, `encrypted`.                        |
| `tables`   | One row per source table: `name`, its `schema`, `strategy`, `n`, `backends`, `cache_ttl`, `unique_key`, `partitioning`, `sort`. |
| `rls`      | The rules of a table: each rule has one condition or more, and all must match. Use GET and POST `/rpc/rules`.                   |

`config.connections(name, type)` lists deployment connections. Only the owner provisions these rows from the complete deployment document.
The registry contains no settings or credentials. The console selects connection names but cannot create connections.

Every configuration row records `updated_at` and `updated_by`. The database sets both. The name comes from the `preferred_username` claim of the token, then from `sub`.

The configuration follows these rules:

- A project name uses lowercase letters and digits. The project `default` always exists. The database refuses to delete a project with schemas. A new name follows [the name rules](../terraform.md#names).
- A schema has one project. Its `name` is the physical name that the sync, the proxy and the roles use: `<project>__<short_name>`, also in `default`.
- A physical name uses lowercase letters, digits and underscores, and it starts with a letter. It has at most 56 characters. Two schemas cannot share one.
- A schema cannot change its project or its short name. Delete it and add it again to rename it.
- A table name is unique in the whole configuration, and unique in its schema by its last part.
- `n` needs the `partitioned` strategy and a positive value.
- `connection` must name an entry in `config.connections`. The API and configuration document require it and supply no default.
- `backends` selects read sources independently of the schema ingestion `connection`.
- A backend entry with `coverage: "synced"` uses published synced coverage. The remaining entries serve uncovered selections.
- A table needs a schema that exists, and an `rls` rule needs a schema with a `claim`.
- A schema cannot lose its `claim` while one of its tables has a rule.

Column mappings also accept typed interval grants in the access policy. See [interval grants](../intervals.md).

The engine checks the rules of a source, such as the form of a table name, when a sync run starts.

Two read-only views compare the configuration with the system. `health` shows, for each schema, whether the PostgreSQL schema exists and how many tables it serves. `synced` shows, for each table, whether a sync committed its state, with the signature and the number of partitions.

## The configuration endpoint

`GET /rpc/current` returns the database configuration as JSON. A token with `read_config` gets the schemas in its scope. Send `Accept-Profile: config` for configuration reads and `Content-Profile: config` for writes.

Queries can restrict projects and schemas without widening the caller's scope. The response omits optional null values.

There is no `claim` without a claim or `rls` without rules. The default DuckLake-only backend list needs no explicit export field. The export sorts tables by name and preserves rule order.

A new setup has no configured schemas or tables. Add them through the API, Terraform or console, or import an existing configuration document.

A token needs `import_config` and permissions for the changes it applies. Send the JSON from `data-proxy-config.json` in the `document` field of `POST /rpc/current`.

The function inserts or updates the schemas and tables of the document, and it replaces the rules of each table in the document. It never deletes a schema or a table, and it never moves a table to another schema. The call is one transaction, so a row the constraints refuse leaves nothing behind.

Console exports and sync runs use the same project-grouped representation. Sync workers read it from the database, and exports include empty projects.

The proxy requests `GET /rpc/current` with `query={"view":"proxy"}`. This restricted document contains table cache settings, policy revision and cache-sharing scopes. Only this explicit proxy query permits anonymous reads, and the proxy refuses the `config`, `console` and `access` profiles from outside, so only the cluster can call it.

Configuration changes queue a proxy settings refresh. A burst of edits can share one refresh, and a later edit queues another. See [Sync](../sync.md#queues).

## Changes

This section explains how the console records each change of the configuration, and how it previews an import before it applies it.

### History of the configuration

`config.audit` records every insert, update and delete in `projects`, `schemas`, `tables` and `rls`. The audit of a project has an empty schema name, and its key is the name of the project. A row contains the time, the user name, the schema, the key and the old and the new row. The trigger `record_change` writes it, and nobody else can. The database refuses an update, a delete and a truncate of the history, also for the owner of the table, as it does for `access.audit`. Nothing prunes the history, so it grows without a limit.

A token with `read_config` reads the rows of the schemas in its claim, and the Config tab shows them.

The history does not record a rule that the database deletes together with its table. The history row of the table delete already shows the change.

### Import preview

POST `/rpc/current` with `preview: true` runs the configuration import in a sub-transaction. It reads only the audit rows of that call and rolls the import back. Concurrent edits do not enter its change list.

The `changes` array contains one entry for each project, schema, table and rule with the action `insert`, `update`, `delete` or `unchanged`. A token needs `import_config`.

The Config tab shows the preview before it imports. The import applies only after you choose Apply import.

## Console headers

The console sends a content security policy on each page. The policy allows only scripts, styles, images and connections of the console itself. SvelteKit adds a hash or a nonce for its own inline script.

The hook of the console adds two sources that only the settings know. The notebook address joins `frame-src`, and the address of the identity provider joins `form-action`, because the sign-out form leads there. The hook also sets `X-Content-Type-Options`, `Referrer-Policy: same-origin` and `Cache-Control: no-store`. A route that sets its own `Cache-Control` keeps it.

Every browser scenario fails if the browser reports a refusal under the policy.

[^goose]: <https://github.com/pressly/goose>

[^k6]: <https://grafana.com/docs/k6/latest/>

## Related pages

[Serving](serving.md), [Chart](chart.md)
