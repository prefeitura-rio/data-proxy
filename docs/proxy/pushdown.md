# Query pushdown

PostgREST translates requests into SQL over `pg_data_proxy` foreign tables. The proxy forwards query strings and count preferences unchanged.
The proxy does not parse PostgREST syntax or create `X-DuckLake-Filter` headers. Its allowlist discards client filter headers.

The PostgreSQL planner chooses source execution through typed foreign-table callbacks. Execution-time access checks permissions, project scope, schema scope and row policy before each scan.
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

The DuckDB adapter returns nested values as JSON text. PostgreSQL converts that text to the foreign table's `jsonb` type.
JSON paths therefore retain native PostgREST behavior. Non-finite VARIANT numbers fail JSONB conversion instead of silently changing value.

## Predicates and ordering

The planner reads each configured backend's capabilities without reading claims, policy or source rows.
It sends only exact operations that every backend declares. Missing capabilities keep work in PostgreSQL.
PostgreSQL retains every base-row predicate recheck.

Supported predicates include comparisons, NULL tests, `= ANY`, `<> ALL`, distinct tests, boolean tests and complete AND/OR/NOT trees.
LIKE accepts escape patterns. ILIKE requires proven C-locale case folding.
Text ordering requires byte semantics. Source metadata proves exact numeric precision before a numeric predicate pushes.
Exact values travel as canonical strings, without floating-point conversion.

PostgreSQL always performs the final sort. Foreign paths never claim pathkeys.
A backend top-N request requires a complete exact order with the unique key and no remaining local qualification.
It fetches limit plus offset candidates. Joins, distinct operations and windows prevent unsafe cuts.
A PostgreSQL sort merges candidates from different backends, so the core needs no k-way merge.

## Aggregates

Count, sum, average, minimum and maximum push only when one backend can execute every input qualification and grouping key exactly.
Different-backend aggregates remain local. Unsupported expressions, HAVING, grouping sets and aggregate DISTINCT, FILTER or ORDER BY remain local.

The DuckDB backend unions same-backend sources before aggregation or top-N operations.
It returns averages as exact sum/count carriers. PostgreSQL C numeric division preserves bigint and decimal precision.
Ordering by an average remains local because its final division occurs outside DuckDB.
PostgreSQL retains final ordering and pagination over groups.

A denied ungrouped aggregate returns count zero and NULL for other measures without invoking a backend.
The proxy does not rewrite native aggregate selects into RPC calls.

## Counts

Count semantics follow PostgREST 16.7. The proxy preserves `Prefer` and forwards `Content-Range` and `Preference-Applied`, including cache hits.

- `count=exact` executes the authorized count query.
- `count=planned` uses the count query's top-level `Plan Rows`. Foreign scans default to the public estimate 1000.
- `count=estimated` counts at most `max-rows + 1` when a cap exists. It returns exact counts up to the cap.
  Above the cap, it returns the larger of that bounded count and the planned estimate.

An estimate and cap of 1000 can report 1001 for 2100 matching rows. Public estimates never measure a caller's authorized cardinality.
Use `count=exact` when a client needs an exact total.
See [planner estimates](../dev/plugin.md#planned-and-estimated-counts) for native count behavior.

## Execution and authorization

Foreign tables retain PostgreSQL column types. PostgreSQL completes aggregation, ordering and pagination under the caller's authorization. Client headers cannot override predicates, projection, limits or backend selection.

An authorized subject with no visible rows still shares the public planner estimate.
With the default scan estimate, an empty result can return planned status `206` and a range ending in `/1000`.
A below-cap estimated count returns the actual empty total instead. Planned totals are not evidence of authorized data.
Denied ungrouped SQL aggregates retain native empty-input behavior: count zero and NULL sums. Permission failures remain authorization errors.

The DuckDB library backend requires `duckdb.force_execution` off. With it on, a query that selects that backend fails at once with SQLSTATE `XX000` and the message `duckdb.force_execution is not supported on pg_data_proxy foreign tables`.
The extension checks this setting during ABI inspection and at scan start. The core contains no DuckDB setting checks. The foreign table already pushes supported work to DuckDB, so no setting is needed.

The scoped `snapshot` and `changes` routes call shared functions in `api`.
The internal data-schema `files` helper does not become a public endpoint.

Deploy matching sync, proxy and plugin versions together. Apply migrations, reconcile served schemas, reload PostgREST and invalidate cached answers.
