# Query pushdown

PostgREST translates requests into SQL over `pg_data_proxy` foreign tables. The proxy forwards query strings and count preferences unchanged.
The proxy does not parse PostgREST syntax or create `X-DuckLake-Filter` headers. Its allowlist discards client filter headers.

The PostgreSQL planner chooses source execution through typed foreign-table callbacks. Private readers check permissions, project scope, schema scope and row policy before each scan.
PostgreSQL retains predicate rechecks. Unsupported expressions execute locally and retain native SQL semantics.

## Column types

| DuckDB type | PostgreSQL type |
| --- | --- |
| `INTEGER`, `BIGINT` | `bigint` |
| `DECIMAL(p,s)` | `numeric` |
| `FLOAT`, `DOUBLE` | `double precision` |
| `DATE`, `BOOLEAN` | `date`, `boolean` |
| `JSON`, `VARIANT`, `STRUCT`, `MAP`, `UNION`, lists and arrays | `jsonb` |
| `TIMESTAMP`, `TIMESTAMP_MS`, `TIMESTAMP_S` | `timestamp` |
| `TIMESTAMPTZ`, `TIMESTAMP WITH TIME ZONE` | `timestamptz` |
| `TIMESTAMP_NS` and other types | `text` |

Private readers return nested values as JSON text. PostgreSQL converts that text to the foreign table's `jsonb` type.
JSON paths therefore retain native PostgREST behavior. Non-finite VARIANT numbers fail JSONB conversion instead of silently changing value.

## Predicates and ordering

Pushdown supports exact bigint and Boolean comparisons, NULL tests, `= ANY` and `<> ALL`.
Integer values travel as decimal strings in private requests, without floating-point precision loss.

Single-source tables enable compatible bigint and Boolean ordering with explicit direction and NULL placement.
PostgreSQL handles other orderings, `LIMIT` and `OFFSET`. Foreign scans retain all columns for local rechecks and expressions.

Fallback tables merge the DuckLake and BigQuery row streams in PostgreSQL. Their coverage segments remain disjoint through source planning.
Ordering and aggregation remain local for fallback tables, so neither source can truncate a global result.

## Aggregates

Single-source tables support compatible bigint and Boolean groups, `count(*)`, `count(column)` and bigint `sum`, `avg`, `min` and `max`.
Pushdown requires complete predicate support and excludes joins, HAVING, grouping sets and aggregate DISTINCT, FILTER or ORDER BY.
DuckDB returns complete groups. PostgreSQL retains final ordering and pagination.

Other aggregate shapes execute in PostgreSQL over authorized foreign rows. This includes JSON-path aggregates and fallback-table aggregates.
The proxy never rewrites aggregate requests into RPC calls.

## Counts

Count semantics follow PostgREST 16.7. The proxy preserves `Prefer` and forwards `Content-Range` and `Preference-Applied`, including cache hits.

- `count=exact` executes the authorized count query.
- `count=planned` uses the count query's top-level `Plan Rows`. Foreign scans default to the public estimate 1000.
- `count=estimated` counts at most `max-rows + 1` when a cap exists. It returns exact counts up to the cap.
  Above the cap, it returns the larger of that bounded count and the planned estimate.

An estimate and cap of 1000 can report 1001 for 2100 matching rows. Public estimates never measure a caller's authorized cardinality.
Use `count=exact` when a client needs an exact total.
See [planner estimates](../dev/plugin.md#planned-and-estimated-counts) for the pinned-source analysis.

## Breaking changes

| Surface | New contract | Client action |
| --- | --- | --- |
| Serving relations | Foreign tables replace views at the same API names. Column types retain their PostgreSQL contract. | Update SQL introspection and review dependencies on relation row types. |
| `/rpc/agg` | The route no longer exists. | Use native PostgREST aggregate selects on the table endpoint. |
| `/rpc/hll` | The approximate distinct-count RPC no longer exists. | There is no replacement approximate-count RPC in this release. |
| `/rpc/<table>_fn` | Per-table backing RPCs no longer exist. | Read the table endpoint. |
| Planned and estimated counts | PostgREST handles these preferences without an exact-count rewrite. | Use `count=exact` when an exact total is necessary. |
| Aggregate pagination | Complete groups reach PostgreSQL before final ordering and the API page cap. PostgREST supplies status and count headers. | Follow native `Content-Range` and `Preference-Applied` semantics. |
| `X-Source` response header | Private readers no longer synthesize it. | Do not use it to select or verify the source path. |
| `X-DuckLake-Snapshot` response header | Private readers no longer synthesize it. Snapshot input headers remain supported. | Call the scoped `snapshot` RPC before the first page and reuse that cursor on every request. |
| `X-DuckLake-Filter` | The proxy discards this client header. Private readers ignore legacy filter documents. | Express filters through normal PostgREST query syntax. |

An authorized subject with no visible rows still shares the public planner estimate.
With the default scan estimate, an empty result can return planned status `206` and a range ending in `/1000`.
A below-cap estimated count returns the actual empty total instead. Planned totals are not evidence of authorized data.
Denied ungrouped SQL aggregates retain native empty-input behavior: count zero and NULL sums. Permission failures remain authorization errors.

Serving sessions must keep `duckdb.force_execution` off. With it on, a query over a foreign table fails at once with SQLSTATE `XX000` and the message `duckdb.force_execution is not supported on pg_data_proxy foreign tables`.
Before this check, the forced query hung and ignored cancellation. The foreign table already pushes supported work to DuckDB, so no setting is needed.

The scoped `snapshot` and `changes` RPCs remain. Management RPCs and the checked console `files` RPC remain unchanged.
The internal data-schema `files` helper does not become a public endpoint.

Deploy the matching sync and proxy versions together. Apply migrations, reconcile all served schemas, reload PostgREST and invalidate existing cache entries during cutover.
Do not route requests through a mixture of legacy views and foreign tables. The rollback needs the matching previous proxy and sync versions.
Follow the [rollout and SQL restoration runbook](../operations/plugin-rollout.md). This cutover does not migrate the DuckLake catalog format.
