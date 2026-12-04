# Using the API

Data Proxy exposes synced tables through [PostgREST](https://docs.postgrest.org/). Use a JSON Web Token (JWT) and name the project and the schema in the path: `/<project>/<schema>/<table>`.

```bash
curl \
  --header "Authorization: Bearer ${TOKEN}" \
  "${BASE_URL}/myproject/my_schema/participants?select=region_id,name&limit=20"
```

## Request routing

The proxy reads the first two segments of the path as the project and the schema. The project must match the token’s single `project` claim, even for administrators. The `schemas` claim contains short names, not qualified paths. It answers 404 when the configuration has no such schema. The segments `access`, `config`, `console`, `rbac`, `dbos`, `public`, `duckdb`, `rpc`, `docs` and `v1` never name a project. The proxy replaces any `Accept-Profile` header that the client sends.

The proxy sends every request to the `postgrest` Deployment, which connects through PgDog. PgDog sends a `GET` to a standby and every write to the primary. See [Topology](operations/topology.md).

Sync tells PostgREST to reload its schema once when generated serving PostgreSQL objects change. The database waits until every standby replayed the change, then sends a `NOTIFY` on the `pgrst` channel. No pod restarts. The workflow requires its sync metric checkpoints. A failure to record a metric fails the related workflow, so operators never treat an unobserved run as successful.

## OpenAPI

When `swaggerUi.enabled` is true, the OpenAPI page is available at:

```text
${BASE_URL}/docs
```

The page can list table and column names without exposing data. Use its Authorize control with the token value only. The page adds `Bearer `.

The schema selector lists the schemas of the console as `<project>__<schema>`. The page calls the path `/<project>/<schema>/` of the chosen schema. A sync worker updates the list after each schema change and at the start of every sync run. Reload the page to see the change, which takes about a minute.

## Querying

| Need           | Example                                     |
| -------------- | ------------------------------------------- |
| Columns        | `?select=id,name`                           |
| Equality       | `?id=eq.1`                                  |
| Range          | `?updated_at=gte.2025-01-01`                |
| List           | `?id=in.(1,2,3)`                            |
| Order and page | `?order=updated_at.desc&limit=20&offset=40` |

Combine filters with `&`. PostgREST applies them with AND. row-level security (RLS) filters rows in the DuckDB scan. The proxy also pushes the filters, the selected columns and the `limit` into the scan, so they reduce the data that DuckDB reads. See [Query pushdown](proxy/pushdown.md).

A `select` with `sum()`, `avg()`, `count()`, `min()` or `max()` and a group runs inside DuckDB, so it stays fast on large tables. See [Query pushdown](proxy/pushdown.md#aggregates).

## Distinct count estimate

Each schema has a read-only RPC named `hll`. It estimates the number of distinct values of a column with a HyperLogLog sketch, in DuckDB. It takes the table in `table` and the column in `column`. The optional `group_by` gives one estimate for each value of another column, and `lg_k` sets the precision from 4 to 21. The default is 12, which gives a mean error of about 1 percent.

```bash
curl \
  --header "Authorization: Bearer ${TOKEN}" \
  --get "${BASE_URL}/myproject/my_schema/rpc/hll" \
  --data-urlencode "table=participants" \
  --data-urlencode "column=cpf" \
  --data-urlencode "group_by=city"
```

The answer is `[{"city": "Rio", "estimate": 18211}]`, or `[{"estimate": 18211}]` without `group_by`. The column and the `group_by` column must be a text, a whole number, a date or a true-or-false column. The estimate applies the row policy of the table. The function answers `409` for a table with a fallback source, because it reads only DuckLake.

Use `Prefer: count=exact` to request a total. Read the total from `Content-Range`. A count reads every row, so the proxy doesn't push the `limit` for it.

## DuckLake change feed

Each schema has a read-only RPC named `changes`. It takes the table in the argument `table`, and it accepts `start` and an optional `end`. It returns the DuckLake change type, the snapshot ID, the row ID and the row. The row is the object `data`, with one key for each column of the table.

```bash
curl \
  --header "Authorization: Bearer ${TOKEN}" \
  --get "${BASE_URL}/myproject/my_schema/rpc/changes" \
  --data-urlencode "table=participants" \
  --data-urlencode "start=12" \
  --data-urlencode "end=15" \
  --data-urlencode "select=change_type,cpf:data->>cpf"
```

A client reads a column with a JSON path, for example `data->>cpf`, and filters with `data->>cpf=eq.1`. The function replaces `<table>_dl_chg`, which gave one typed column for each column. A client of that function reads `data->>column` now.

Use the schema RPC `snapshot` to get the current cursor before or after reading a range:

```bash
curl \
  --header "Authorization: Bearer ${TOKEN}" \
  --request POST \
  "${BASE_URL}/myproject/my_schema/rpc/snapshot"
```

Snapshot bounds are inclusive. The feed returns deleted rows as preimages. The same schema scope and row policy apply to change rows, including deleted preimages. The default retention keeps at most five snapshots per schema catalog and expires snapshots older than seven days. The current snapshot always remains. Consumers must advance within the retained window, which can be shorter than seven days. Snapshot expiration removes history that references expired snapshots. A cursor names an actual retained snapshot, not snapshot zero or an arithmetic offset. An expired change-feed cursor returns 404. Rebuild the consumer state from current rows and obtain a new cursor with `snapshot`.

## Renamed functions

A release renamed three functions of each data schema and one function of the `rbac` schema. The old names no longer exist, and a request to an old name answers 404. Use the new names.

| Old name | New name |
| --- | --- |
| `/rpc/dl_latest_snapshot` | `/rpc/snapshot` |
| `/rpc/dl_table_files` | `/rpc/files` |
| `/rpc/dl_chg` | `/rpc/changes` |
| `rbac.all_rows(schema)` | `rbac.whole(schema)` |

The internal table `data_proxy.table_meta` is now `data_proxy.meta`, and its column `dl_view` is now `view`. Only the sync and the generic functions read it.

Deploy the migration and the sync first, and the proxy after. Until the sync runs, `changes` and `files` refuse every table.

## The configuration schema

The configuration moved from the schema `console` to the schema `config`. The console and the Terraform provider use the same endpoints now. The schema `console` keeps the run views, the schedules and their controls. Send `Accept-Profile: config` and `Content-Profile: config` for these objects:

| Object | Old place | New place |
| --- | --- | --- |
| tables `projects`, `schemas`, `tables`, `rls` | `console` | `config` |
| view `catalog` | `console` | `config` |
| table `config_history` | `console` | `config.audit` |
| configuration RPC | `console` | `GET /rpc/config` and `POST /rpc/config` |
| row-rule RPC | `console` | GET and POST `/rpc/rules` |
| data source `data_proxy_config_history` of the Terraform provider | none | `data_proxy_audit` |

The audit also records the projects now, with an empty schema name. Update the console and the Terraform provider together, because an old client sends the profile `console` and gets 404 for these objects. The project name `config` is reserved.

Deploy the database migrations before the new clients. Coordinate the proxy, sync, console and Terraform provider updates during a maintenance window. Old clients cannot use the moved endpoints.

Before upgrading, check for a project named `config`:

```sql
SELECT name FROM config.projects WHERE name = 'config';
```

Before migration 20, query `console.projects` instead.

Migration 23 stops with an error if that project exists, even when it has no schemas. It never renames or deletes project data. Stop the deployment and create backups of the configuration and data. Resolve the conflict through a reviewed migration before retrying. Schema names, claims and storage paths depend on project names, so do not rename a project through an isolated SQL update.

### One configuration resource

Internal PostgREST serves `GET /rpc/config` and `POST /rpc/config` with the `config` profile. The public data proxy refuses this profile.

| Request | Result |
| --- | --- |
| GET with no query | Full configuration grouped by project, within the caller's scope. Includes empty projects. |
| GET with `query={"view":"full","project":"sales","schema":"orders"}` | The same document restricted to the named project and short schema name. |
| GET with `query={"view":"proxy"}` | Cache settings, policy revision and cache-sharing scopes. No source settings or row rules. |
| POST with `{"document": {"projects": {}}}` | Import the document in one transaction. |

URL-encode the JSON query:

```bash
curl --get "${POSTGREST_URL}/rpc/config" \
  --header 'Accept-Profile: config' \
  --data-urlencode 'query={"view":"proxy"}'
```

Queries accept only `view`, `project` and `schema`, with string values. The proxy view accepts no project or schema filter. Unknown keys, invalid types and unknown views fail. Filters never expand a token's scope.

Full reads require `read_config`. Anonymous requests must explicitly select the restricted proxy view. Imports require `import_config` and the existing configuration write permissions. Imports reject queries, cache metadata and unknown top-level fields. Existing project-grouped and legacy `schemas` import documents remain supported. Imports never delete omitted schemas or tables.

`/console/config/export` calls this GET endpoint with the user's token and downloads its response as `sync.json`. Set `preview: true` on POST `/rpc/config` to preview the import. Both modes return `{preview, changes}`. Preview leaves configuration, audit rows and queued workflows unchanged.

The migration chain removes the old `/rpc/sync_config`, `/rpc/export_config` and `/rpc/import_config` endpoints. Those paths return 404. Update all callers during the coordinated deployment.

See the [RPC reference](rpc.md) for resource names, commands, arguments and the migration from the old endpoints.

## Response source and cache

Read responses include:

| Header                | Values                                           |
| --------------------- | ------------------------------------------------ |
| `X-Source`            | `ducklake`, `<adapter>`, `ducklake+<adapter>`    |
| `X-DuckLake-Snapshot` | The DuckLake snapshot the response was read from |
| `X-Cache`             | `HIT`, `MISS`                                    |

`X-Source` lists the sources the request queried, not the sources that returned rows. `<adapter>` is the name of the source adapter, such as `bigquery`. A response that access control stopped has neither `X-Source` nor `X-DuckLake-Snapshot`. `X-DuckLake-Snapshot` is absent when only the source was queried. Rows from the source are always current, so they carry no snapshot.

A cache hit returns the headers of the answer it stored. Use `X-Cache` to tell a hit from a miss.

The proxy compresses a JSON answer with gzip when the request has `Accept-Encoding: gzip`. Browsers and the usual HTTP libraries send this header and decode the answer without a setting. A client that doesn't send it, such as `curl` without `--compressed`, gets the plain body. A partial answer with the status `206` isn't compressed.

### Pin a snapshot

Send `X-DuckLake-Snapshot` to read DuckLake as of one snapshot. A pinned request reads DuckLake only and never the source:

```bash
curl \
  --header "Authorization: Bearer ${TOKEN}" \
  --header "X-DuckLake-Snapshot: 42" \
  "${BASE_URL}/myproject/my_schema/my_table?limit=20"
```

An unknown or expired snapshot returns `404`, and a value that's not a whole number returns `400`. The default retention keeps at most five snapshots per schema catalog, with a seven-day age limit. A table that has no published data and no fallback also returns `404`.

Use these headers for troubleshooting, not authorization.

See [Security](security/index.md) for token and access-policy setup.

---

## Try it locally

Add this entry to `/etc/hosts`:

```text
127.0.0.1 data-proxy.local
```

Run each port-forward command in a separate terminal. Select the local kubeconfig and context explicitly:

```bash
kubectl --kubeconfig k3d/.kubeconfig --context k3d-data-proxy -n istio-ingress port-forward svc/istio-ingressgateway 3111:80
kubectl --kubeconfig k3d/.kubeconfig --context k3d-data-proxy -n keycloak port-forward svc/keycloak 8180:8080
```

Request a token in Nushell. The Host header preserves the issuer that the local gateway expects. The credentials below belong only to the test realm:

```nu
let url = "http://127.0.0.1:8180/realms/dev/protocol/openid-connect/token"
$env.TOKEN = (http post
    --content-type application/x-www-form-urlencoded
    --headers {Host: "keycloak.keycloak.svc.cluster.local:8080"}
    $url
    {grant_type: client_credentials, client_id: api, client_secret: test-secret}
    | get access_token)
```

Use the token to query the local API:

```nu
http get --headers {Host: "data-proxy.local", Authorization: $"Bearer ($env.TOKEN)"} "http://data-proxy.local:3111/default/test/full_table?limit=1"
```

For another realm, supply `OIDC_ISSUER`, `OIDC_CLIENT_ID` and `OIDC_CLIENT_SECRET` through your environment. Use HTTPS outside the local test realm. Native HTTP requests keep credentials out of process and Pod arguments:

```nu
let url = $"($env.OIDC_ISSUER | str trim --right --char /)/protocol/openid-connect/token"
let form = {
    grant_type: client_credentials
    client_id: $env.OIDC_CLIENT_ID
    client_secret: $env.OIDC_CLIENT_SECRET
}
$env.TOKEN = (http post --content-type application/x-www-form-urlencoded $url $form | get access_token)
```

Add a `scope` field to request specific scopes. For a public client, omit `client_secret` from the form. If the client permits password grants, supply `OIDC_USERNAME` and `OIDC_PASSWORD` through your environment. Replace the previous token request with:

```nu
let password_form = ($form | merge {
    grant_type: password
    username: $env.OIDC_USERNAME
    password: $env.OIDC_PASSWORD
})
$env.TOKEN = (http post --content-type application/x-www-form-urlencoded $url $password_form | get access_token)
```
