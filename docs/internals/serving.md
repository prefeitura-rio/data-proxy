# Serving internals

**Read this when** you change who may read which rows, or you debug a 403 or an empty answer.

| Job                     | Code                                                            |
| ----------------------- | --------------------------------------------------------------- |
| Token and cache check   | `proxy/src/proxy/handler.lua`, `proxy/src/proxy/request.lua`    |
| Role and scope checks   | `migrations/rbac.json`, `migrations/console/00005_rbac.sql`     |
| Pre-request hook        | `migrations/console/00004_pre_request.sql`                      |
| Row policy at read time | `plugin/src/backend.c`, `plugin/extensions/duckdb/src/policy.c` |

> **Watch out**
>
> - An empty answer can mean no access. The API returns no error for a row that the caller may not read.
> - `*` and `<schema>:*` in the token skip the row condition. Use `*` only in staging.
> - The condition columns of one rule use AND. Separate rules use OR.

Implementation references for authorization, request handling and identity fixtures.

## Authorization flow

The plugin switches to the extension owner during a scan. It then restores the caller. The diagram shows the order.

```mermaid
{{#include ../diagrams/owner-execution.mmd}}
```

The gateway checks the token before forwarding a data request. PostgREST selects the user role, and the database checks project scope, schema scope and row access.

The same access policy governs table reads, aggregates and change-feed rows. Cached responses preserve the identity and scope of the caller.

See [Request path](../architecture.md#request-path) for the components and [Permissions](../roles.md#permissions) for the checks on each operation.

## Schema and row authorization

Authorization has two independent conditions. The diagram shows the order of the checks.

```mermaid
{{#include ../diagrams/authorization-checks.mmd}}
```

### Schema condition

The token must name the project and list the short schema name:

```json
"project": "default",
"schemas": ["test"]
```

The client names the same project and schema in the path:

```http
GET /default/test/participants
```

Two wildcard entries change the checks. See [Required JWT claims](../tokens.md#required-jwt-claims) for the rules of the claims.

| Entry        | Schema condition                                               | Row condition                       |
| ------------ | -------------------------------------------------------------- | ----------------------------------- |
| `*`          | Every schema inside the token project. Use it only in staging. | Skipped. The token reads every row. |
| `<schema>:*` | That one schema.                                               | Skipped for that schema.            |

### Row condition

For a table with this configuration:

```json
"rls": [
  {"column": "region_id", "attribute": "region"}
]
```

an active access policy row must match the user's subject and the row's value:

```text
subject = the value of the schema's configured JWT identity claim
AND scope covers the requested table
AND attribute matches the condition
AND (value matches the row OR a compatible interval contains its value)
```

A project-bound token whose `schemas` claim has `*`, or `<schema>:*` for the schema of the table, skips this condition and reads every row.

A subject with the grant `attribute = '*'` and `value = '*'` in `access.policies` reads every row of the tables that the scope of the grant covers. The scope is a project, a schema or a table inside the token project. Existing global scopes require database-operator maintenance. Revoking the grant deletes the row, like any other grant.

#### A list column

The column of an `rls` rule can contain a list of text, such as `area_responsavel` with the type `ARRAY<STRING>` in BigQuery. A row is visible when at least one value of the list equals a unit of the grant. A row with an empty list or a NULL list is visible only to a reader of every row. A list of another type stops the sync with an error.

#### Groups that need several conditions

A rule has a list of conditions. A reader sees a row when all conditions of one rule match grants. Rules are alternatives, so any one rule is enough. A rule of two conditions or more is a group:

```json
"rls": [
  {"conditions": [
    {"column": "region_id", "attribute": "region"},
    {"column": "unit_id", "attribute": "unit"}
  ]},
  {"conditions": [{"column": "area", "attribute": "area"}]}
]
```

A reader sees a row when its `region_id` and its `unit_id` match grants, or when its `area` matches a grant.

A rule needs a grant for each of its conditions. A reader who lacks one grant gets no row from that rule. A missing grant never widens the filter.

The short form `{"column": "area", "attribute": "area"}` means a rule of one condition. The database stores and returns the full form. Nobody writes a number for a group, and no API shows one.

A schema `claim` uses letters, digits and underscores, with no digit first, so it can select a request setting. An `attribute` is a non-empty data label. SQL quoting preserves labels with hyphens, Unicode or quotes.

#### A table with no rules

The default is to deny. A table with no `rls` rules has no unit column to match, so it returns no row to a token that lists the schema. Only two cases read it: a token with `*` or `<schema>:*`, and a subject with the grant `*` and `*`. To give a user the rows, grant `*` and `*`, or add `rls` rules to the table and grant its units.

The same visibility rule applies to the scan reader, aggregate reader and change feed.

An access policy row exists only while the grant is active. Revoking access deletes the row. A missing schema claim or access policy grant returns no visible source rows, not an authentication error.
Status and totals follow the [native count mode](pushdown.md#counts). Ungrouped aggregates retain their native empty-input row.

### Seed access policy

Create one confidential client for the service that manages the access policy, and give its token the role `dp_policy` for the schemas that it manages. Its token looks like this:

```json
{
  "role": "dp_policy",
  "project": "default",
  "schemas": ["test"],
  "preferred_username": "test_policy"
}
```

The token reads and writes `access.policies` for the scopes that its claim reaches. `dp_policy` has the four policy permissions `read_policy`, `create_policy`, `edit_policy` and `delete_policy`, and `read_config`. `read_config` shows the token the schemas and tables of its claim, and `config.current()`, so a service can list its own scopes. The token cannot change the configuration. Deleting a row revokes the grant. The database records the change in `access.audit`.

A condition can match an exact-value grant or a compatible typed numeric or temporal interval grant. See [interval grants](../intervals.md) for boundary rules and cache isolation.

## Requests

This page shows how the system authorizes a read request, and what each result of a request means.

### Read requests

Use a normal end-user token:

```bash
curl \
  --header "Authorization: Bearer ${USER_TOKEN}" \
  "${BASE_URL}/default/test/participants?limit=20"
```

Rows from the source follow the same authentication and row-level security (RLS) rules as DuckLake rows. [Request path](../architecture.md#request-path) shows the serving components.

See [Proxy](proxy.md) for the routing and cache rules. The proxy never serves the schemas `config`, `syncs`, `api` and `access`.

## Permission enforcement

The database checks a permission through a row-level security policy or a check at the start of a function. A role without a permission gets:

- an empty list from a view or a table
- a 403 from a write that a row-level security policy refuses
- a 403 from a function

A delete that the row-level security policy hides removes nothing and answers 200 with an empty list.

Every role stays inside the token project. The [Roles](../roles.md) page lists what each role reaches. Row policies still apply to `dp_admin`, and scope wildcards never escape the bound project.

Project metadata remains visible with `read_config`, including before the project has schemas. Policy management permits only the token project's schema and table scopes. A project-wide policy scope requires `grant_all` or the schema wildcard. No JWT can manage the empty global policy scope. Only database operators can maintain global grants and their history.

The database enforces these boundaries, not the console:

- Row-level security filters configuration rows by project and schema scope. Rule RPCs enforce the same scope and permission checks. Direct HTTP access to `config.rls` is unavailable. A claim can name a schema before it exists.
- The views `tasks`, `logs`, `errors`, `health`, `synced` and `overview` show the rows of the schemas in the claim. The views omit log lines without a schema.
- When a sync run starts, the engine records the schemas that it covers, and the schema of each dump task, in `syncs.scope`. `syncs.sees()` tells the views which workflows a token sees. The views `runs`, `tasks` and `steps` then show only the sync runs and tasks that cover a schema of the user.
- `GET /rpc/current` in the `config` profile returns the projects and schemas that the token can read.
- Queues serve every schema. Any role with `read_sync` reads them, and no token changes a queue. A schedule belongs to one schema, and a token controls the schedules of the schemas in its claim.

`GET /rpc/permissions` returns the permissions of the role of the token, so the console can show only the controls that work. Management requests have a 30-second statement timeout, and data requests have 15 seconds. [Database](database.md#schemas) lists the schemas.

A token with `start_sync` calls `POST /rpc/run` with `action: "start"` and with the optional arrays `schemas` and `tables`. Empty arrays mean every schema of the token. The function enqueues `run_sync` in the `sync` queue, and a worker takes it from there.

## Identity provider fixtures

The `k3d`[^k3d] test realm configures its `idp` client with:

- the client roles `dp_api` and `dp_console`
- a _User Client Role_ mapper for `role`
- a _User Attribute_ mapper with several values for `schemas`
- the users `idp_viewer` and `idp_console` that authenticate with a password

The `idp` scenario of the end-to-end suite reads their tokens and uses them on the data API and on the console. The other test clients carry a fixed `role` claim.

Use that token and the profile `access`. Send the request to the address of PostgREST, because the data proxy refuses the profile `access`:

```bash
curl --request POST \
  --header "Authorization: Bearer ${POLICY_WRITER_TOKEN}" \
  --header "Content-Type: application/json" \
  --header "Accept-Profile: access" \
  --header "Content-Profile: access" \
  --header "Prefer: resolution=merge-duplicates" \
  --data '[
    {"scope": "default.test", "subject": "test_user_1", "attribute": "region", "value": "region_1"}
  ]' \
  "${POSTGREST_URL}/policies"
```

The access policy subject must equal the configured identity claim in the end-user JSON Web Token (JWT).

## Grant revocation

The database removes the row from `access.policies` and writes its previous state to `access.audit` with `action = 'delete'`. Every change of an access policy row makes the cached answers outdated, whether it passed the proxy or not. See [Revoke access](../tokens.md#revoke-access) for the user steps.

## Interval rendering

Routing emits canonical temporal literals for DuckDB and uses UTC for timezone-aware values.

## Internal helper RPCs

| Profile or scope | Method | Endpoint                 | Arguments                   | Result                                                                      |
| ---------------- | ------ | ------------------------ | --------------------------- | --------------------------------------------------------------------------- |
| `access`         | GET    | `/rpc/reaches`           | `p_scope`                   | Whether the token reaches the requested project and schema scope.           |
| `access`         | POST   | `/rpc/validate_interval` | `value`                     | Normalized typed interval JSON.                                             |
| `syncs`          | GET    | `/rpc/sees`              | `workflow`, `partition_key` | Whether the token reaches the partition or a schema in the workflow scope.  |
| `syncs`          | GET    | `/rpc/username`          | None                        | Identity label: `preferred_username`, then `sub`, then the database role.   |
| `syncs`          | GET    | `/rpc/schedule_schema`   | `schedule_name`             | The schema name from `sync-<schema>`, or null for an invalid schedule name. |

`access.reaches` checks token scope, not row grants. `schedule_schema` extracts a name without checking whether that schema exists or belongs to the caller.

[^k3d]: <https://k3d.io/>

## Related pages

[Proxy](proxy.md), [Plugins](plugin.md), [Database](database.md)
