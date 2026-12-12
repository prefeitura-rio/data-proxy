# Permissions

A token has one `role`, one `project` string and a `schemas` array of short names. The rules live in `chart/files/config/rbac.toml`: it lists the permissions, grouped by object, and the roles with the roles that each one inherits.

The `configure-db` job loads the file into the `rbac` schema. The pre-request function copies the claims into session settings and calls `rbac.load()`, which sets the permissions of the role for the request. `rbac.can('<permission>')` answers whether the role has a permission, and `rbac.mine('<schema>')` answers whether a schema is in the `schemas` claim. Both read settings, so they work inside `SECURITY DEFINER` functions too. A name that the file doesn't list raises an error, so a typo in the code fails loudly.

| Permission | What it opens |
| --- | --- |
| `read_sync` | The views `runs`, `tasks`, `steps`, `logs`, `errors`, `queues`, `schedules`, `health`, `synced`, and `overview`. |
| `read_config` | The `config.projects`, `config.schemas` and `config.tables` tables, `config.catalog`, `config.audit`, `config.rules()` and `config.current()`. A role with it also gets the Config tab of the console. |
| `create_config` | Create projects, schemas and tables. Rule replacement also needs `delete_config`. |
| `edit_config` | Update project, schema and table rows. |
| `delete_config` | Delete configuration rows. Rule replacement also needs `create_config`. |
| `import_config` | `POST /rpc/current`. The import also inserts, updates, and deletes rows, so the role needs the other configuration permissions too. |
| `start_sync` | POST `/rpc/sync` with `action: "start"`. |
| `control_sync` | POST `/rpc/sync` with cancel, resume or retry, and POST `/rpc/schedule` with set, pause or resume. Running a run again also needs `start_sync`. |
| `read_files` | `console.files()`, the Parquet files for the query tab. |
| `read_api` | The synced views of the data API. |
| `read_ducklake` | The table change-feed RPC, `changes`. |
| `grant_all` | Every schema inside the token project. It never grants another project or bypasses row authorization. |
| `read_policy` | Read `access.policy` and `access.log`, in the scopes that the claims reach. |
| `create_policy`, `edit_policy`, `delete_policy` | Insert, update, and delete in `access.policy`, in the scopes that the claims reach. |

`POST /rpc/rules` replaces all rules of one table and requires both `create_config` and `delete_config`. It does not use `edit_config` alone.

A role that edits needs the matching read permission, because an update reads the row first. The roles in `rbac.toml` include it.

The database checks a permission with a row policy or with a check at the start of the function. A role without a permission gets:

- an empty list from a view or a table
- a 403 from a write that a row policy refuses
- a 403 from a function

A delete that the row policy hides removes nothing and answers 200 with an empty list.

Every role stays inside the token project. Ordinary roles reach only the short names in `schemas`. `dp_admin` has `grant_all` and reaches every schema inside that project, but row policies still apply. A project claim alone grants no schema to an ordinary reader. Scope wildcards never escape the bound project.

Project metadata remains visible with `read_config`, including before the project has schemas. Policy management permits only the token project's schema and table scopes. A project-wide policy scope requires `grant_all` or the schema wildcard. No JWT can manage the empty global policy scope. Existing global grants and their history remain unchanged, and require database-operator maintenance rather than the project console.

The database enforces these boundaries, not the console:

- Row-level security filters configuration rows by project and schema scope. Rule RPCs enforce the same scope and permission checks. Direct HTTP access to `config.rls` is unavailable. A claim can name a schema before it exists.
- The views `tasks`, `logs`, `errors`, `health`, `synced` and `overview` show the rows of the schemas in the claim. A log line without a schema is hidden.
- When a sync run starts, the engine records the schemas that it covers, and the schema of each dump task, in `data_proxy.scope`. `data_proxy.sees()` tells the views which workflows a token sees. The views `runs`, `tasks` and `steps` then show only the sync runs and tasks that cover a schema of the user.
- `GET /rpc/current` in the `config` profile returns the projects and schemas that the token can read.
- Queues serve every schema. Any role with `read_sync` reads them, and no token changes a queue. A schedule belongs to one schema, and a token controls the schedules of the schemas in its claim.

`GET /rpc/permissions` returns the permissions of the role of the token, so the console can show only the controls that work. The pre-request function sets a statement timeout of 30 seconds, and the data API has 15 seconds. [Database](../database.md#schemas) lists the schemas.

A token with `start_sync` calls `POST /rpc/sync` with `action: "start"` and with the optional arrays `schemas` and `tables`. Empty arrays mean every schema of the token. The function enqueues `run_sync` in the `sync` queue, and a worker takes it from there.

## Request outcomes

This table lists what a client sees and why. A status can come from the gateway, the proxy, PostgREST or the database.

| Status | Cause | Source |
| --- | --- | --- |
| `200 []` | An ordinary token has an empty schema list, no enabled access policy row matches its subject, or a row policy hides every row. A delete that a row policy hides also returns it. | Database |
| `400` | The claim names an unknown schema, a function gets an unknown action, or the token has an unknown role. | Database or PostgREST |
| `403` | A token has missing or malformed project scope, or requests another project. | Proxy or database |
| `401` | The signature, issuer, audience or expiry of the token isn't valid. | Gateway |
| `403` with `RBAC: access denied` | The request has no token. See [Expected results](./requests.md#expected-results). | Gateway |
| `403` | The role lacks the permission, a row policy refuses a write, or the schema or table is outside the claim (or doesn't exist). | Database |
| `404` | The sync run or the schedule doesn't exist for this token, or the schema profile is unknown. | Database or PostgREST |
| `409` | A sync run is in the wrong status for the action, or the provision job hasn't created the schema yet. | Database |
| `503` | `PROXY_MAX_INFLIGHT` requests already wait for PostgREST. | Proxy |
| `502`, `503` or `504` | PostgREST fails. The proxy retries a `GET` or `HEAD` twice and then returns the last answer. | PostgREST or proxy |
