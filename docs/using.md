# Using the API

Data Proxy exposes synced tables through [PostgREST](https://docs.postgrest.org/). Use a JSON Web Token (JWT) and name the project and the schema in the path: `/<project>/<schema>/<table>`.

```bash
curl \
  --header "Authorization: Bearer ${TOKEN}" \
  "${BASE_URL}/myproject/my_schema/participants?select=region_id,name&limit=20"
```

## Request routing

The proxy reads the first two path segments as the project and the schema. For project-bound tokens, the project must match the single `project` claim, even for administrators. A platform token with project `*` can reach other projects. The `schemas` claim contains short names, not qualified paths.

- The proxy returns 404 when the configuration has no such schema.
- The reserved project names are `access`, `config`, `console`, `rbac`, `dbos`, `schemas`, `syncs`, `postgrest`, `api`, `public`, `duckdb`, `rpc`, `docs` and `v1`.
- The proxy replaces any `Accept-Profile` header that the client sends.

Reads can reach a replica before recent changes arrive. See [visibility delays](behaviors.md#2-a-read-can-precede-replication-of-a-write).

API definitions refresh after a sync changes the served tables or columns. No application restart is necessary.

## OpenAPI

When `swaggerUi.enabled` is true, the OpenAPI page is available at:

```text
${BASE_URL}/docs/<project>/<schema>/
```

The page loads the document of each schema without a token. The document lists table and column names and exposes no data. Use the Authorize control with the token value only to send test requests. The page adds `Bearer `.

Select a Project, then a Schema within that project. The selectors navigate to `/docs/<project>/<schema>/`. Direct links and page refreshes retain the selection. The page groups table operations and RPCs within the selected schema. Operation paths include the project and schema, such as `/myproject/my_schema/participants` and `/myproject/my_schema/rpc/approx_count_distinct`. The page calls `/<project>/<schema>/` for the OpenAPI document.

The page requires a project and schema in its path. An unknown project or schema shows an error.

A sync worker updates the schema list at startup, after each schema change and at the start of every sync run. Reload the page after the ConfigMap update reaches the Swagger pod, which can take about a minute.

## Querying

| Need           | Example                                     |
| -------------- | ------------------------------------------- |
| Columns        | `?select=id,name`                           |
| Equality       | `?id=eq.1`                                  |
| Range          | `?updated_at=gte.2025-01-01`                |
| List           | `?id=in.(1,2,3)`                            |
| Order and page | `?order=updated_at.desc&limit=20&offset=40` |

Combine filters with `&`. PostgREST applies them with AND, and row policies limit which rows the caller can read.

Aggregates use the rows that the caller can read. See [Aggregates and totals](#aggregates-and-totals).

## Column conversion

Conversion is automatic for each column. Supported source and PostgreSQL types use native values. Other combinations use PostgreSQL text input.
Invalid values still fail the request.

| PostgreSQL type | Transport | Limitations |
| --- | --- | --- |
| `smallint`, `integer`, `bigint` | Native | Integer widening and narrowing use checked PostgreSQL casts. Overflow raises SQLSTATE `22003`. |
| `numeric` | Native | Integer sources also convert natively. PostgreSQL applies numeric precision and scale. |
| `real`, `double precision` | Native | Matching floating-point types and `real` to `double precision` avoid text. Other combinations use text. |
| `boolean`, `uuid`, `date` | Native | Native date bounds failures raise SQLSTATE `XX000` through pg_duckdb. |
| `timestamp`, `timestamptz` | Native | PostgreSQL rounds the declared precision. Native bounds failures raise SQLSTATE `XX000`. |
| `time`, `timetz`, `interval` | Native | PostgreSQL applies the declared precision. Source storage limits still apply. |
| `bytea` | Native | Binary sources retain their bytes without text interpretation. |
| `text` | Native | DuckDB produces text, and PostgreSQL receives that value directly. |
| Arrays of these scalar types | Native | Element types must match. Array type modifiers require text conversion. Arrays must remain rectangular and cannot contain NULL nested arrays. |
| `json`, `jsonb` | Text | PostgreSQL parses JSON. Nested source values first become JSON text. |
| Other types or source combinations | Text | The source text must satisfy the PostgreSQL type and its constraints. |

`TIMESTAMP_NS` sources truncate toward the Unix epoch when the declared PostgreSQL type is `timestamp`.
PostgreSQL then applies any precision modifier. This order can differ from text input, which first rounds to microseconds.
Values that differ only in discarded digits can become equal.
Keep the column as `text` when a client needs all nine fractional digits.
The automatic schema mapping already keeps `TIMESTAMP_NS` as `text`.

Numeric sources truncate toward zero before conversion into integer columns: `1.9` becomes `1`, and `-1.9` becomes `-1`.
PostgreSQL checks the truncated value against the integer bounds. Overflow raises SQLSTATE `22003`. PostgreSQL also rejects non-finite values.

JSON conversion still rejects non-finite numbers instead of silently changing them.
Native transport does not widen predicate pushdown. Backend capabilities and source representations still determine which operations execute remotely.

Sync stores scalar `INTERVAL` values as text before writing Parquet. This preserves negative components and microseconds through DuckLake.
The automatic schema mapping exposes these columns as `text`.
Nested interval values use JSON, which preserves negative components and nested NULL values. Their automatic schema mapping is `jsonb`.

DuckLake cannot directly change an existing `INTERVAL` column to `VARCHAR`.
Sync names the table and column in an error and requires table recreation before any schema alteration.

Synced selections on `date`, `timestamp`, `timestamptz`, integer and numeric columns merge before the backend call.
PostgreSQL combines adjacent and overlapping ranges, removes empty ranges and rejects reversed bounds.
Other column types keep their original ranges. Remainder selections stay unchanged.

## Aggregates and totals

Use native aggregate selects on the table endpoint:

```bash
curl \
  --header "Authorization: Bearer ${TOKEN}" \
  --get "${BASE_URL}/myproject/my_schema/participants" \
  --data-urlencode "select=city,total:count()" \
  --data-urlencode "order=city"
```

Use the DuckDB extension's `approx_count_distinct` function for approximate distinct counts.
Supply the physical schema name and a JSONB filter array. See the [function arguments](rpc.md#shared-serving-rpcs).
Use the `Prefer` header to request a row total. Distinct counts and pagination totals answer different questions.

## Counts

Send `Prefer: count=exact`, `Prefer: count=planned` or `Prefer: count=estimated` with a table request. The total appears in the `Content-Range` response header.

| Mode        | Result                                                                    |
| ----------- | ------------------------------------------------------------------------- |
| `exact`     | Counts the rows that match the request and its access policy.             |
| `planned`   | Returns a planner estimate without counting every matching row.           |
| `estimated` | Uses an exact count for small results and an estimate for larger results. |

Planned totals can differ from the number of visible rows. The default foreign-table estimate is 1000 rows, so use `exact` when the client needs an exact total.

Approximate distinct counts estimate the different values of a column, not the number of rows for pagination. See [API examples](examples.md#read-exact-planned-and-estimated-totals) for count headers and [RPC reference](rpc.md#shared-serving-rpcs) for distinct counts.

## DuckLake change feed

The change feed requires `read_ducklake`, which the built-in administrator roles provide. The [API examples](examples.md) cover ordinary table reads instead.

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

A client reads a column with a JSON path, for example `data->>cpf`, and filters with `data->>cpf=eq.1`.

Use the schema RPC `snapshot` to get the current cursor before or after reading an interval:

```bash
curl \
  --header "Authorization: Bearer ${TOKEN}" \
  --request POST \
  "${BASE_URL}/myproject/my_schema/rpc/snapshot"
```

Snapshot bounds are inclusive. The feed returns deleted rows as preimages. The same schema scope and row policy apply to change rows, including deleted preimages.

Consumers must advance within the [snapshot retention window](sync.md#snapshot-retention). A busy catalog can shorten that window.

Snapshot expiration removes history that references expired snapshots. A cursor names an actual retained snapshot, not snapshot zero or an arithmetic offset. An expired change-feed cursor returns 404.

Rebuild the consumer state from current rows and obtain a new cursor with `snapshot`.

## The configuration schema

Manage configuration through the console, [Terraform](terraform.md) or [configuration RPCs](rpc.md#configuration).
Management requests use PostgREST rather than the public data endpoint.

### One configuration resource

GET `/rpc/current` reads the configuration that your token can access. POST `/rpc/current` previews or imports a project-grouped document.
Use the `config` profile and the required configuration permissions. Imports do not delete omitted schemas or tables.
Preview lists the proposed changes without saving them. See the [RPC reference](rpc.md#configuration) for fields and responses.

## Response source and cache

Read responses include `X-Cache: HIT` or `X-Cache: MISS`.
Table reads do not synthesize source or snapshot response headers.

The proxy compresses a JSON answer with gzip when the request has `Accept-Encoding: gzip`. Browsers and the usual HTTP libraries send this header and decode the answer without a setting. A client that does not send it, such as `curl` without `--compressed`, gets the plain body. A partial answer with the status `206` is not compressed.

Use the `snapshot` and `changes` RPCs for the change feed, not historical table reads.

See [Security](security.md) for token and access-policy setup.
