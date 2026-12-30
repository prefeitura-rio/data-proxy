# Query pushdown

**Read this when** you ask why a filter, sort, limit or aggregate runs in PostgreSQL or in the backend.

PostgREST translates requests into SQL over `pg_data_proxy` foreign tables.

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

## Conversion transport

The [column conversion table](../using.md#column-conversion) lists native types, text conversion and precision limits.
The DuckDB adapter selects transport from the actual cursor descriptor, not the spelling of `source_type`.
It prepares text projections only for columns without a supported native conversion, before fetching any rows.
PostgreSQL performs checked integer casts and applies scalar type modifiers.

Numeric sources truncate toward zero before an integer cast. Overflow raises SQLSTATE `22003`. PostgreSQL also rejects non-finite values.
Arrays require matching element types and no type modifier.
Native nanosecond timestamps truncate toward the Unix epoch before PostgreSQL applies timestamp precision.

## What pushes down

PostgreSQL pushes work only when the backend can do it exactly. Everything else stays in PostgreSQL.

```mermaid
{{#include ../diagrams/pushdown-decision.mmd}}
```

**Where to look in the code:** `plugin/src/plan.c` (predicates and top-N), `plugin/src/upper.c` (aggregates) and `plugin/extensions/duckdb/src/compose.c` (the SQL that DuckDB runs).

## Parameterized joins

A local equality join can supply an outer-row value to an exact foreign column through a parameterized scan.
The planner uses public row estimates and PostgreSQL parameterized-path selectivity. It does not query source counts.
The executor binds the current outer-row value as the caller on every rescan. PostgreSQL retains the join qualification as a recheck.
Unsupported types, collations and unsafe outer-join movements remain local.

## Synced ranges

`data_proxy.access` aggregates published selections once, then groups synced ranges by column and merges them with PostgreSQL range types and `range_agg`.
Static typed queries handle each range type without dynamic SQL.
`date`, `timestamp` and `timestamptz` columns use their corresponding range types. Integer and numeric columns use `numrange`.

The multirange combines adjacent and overlapping selections and removes empty ranges. Reversed bounds raise an error.
The function emits canonical text bounds before backend composition. Timestamp bounds with time zones retain explicit offsets, independently of the DuckDB session time zone.
Other column types and remainder selections stay unchanged.

## Predicates and ordering

The planner reads each configured backend's capabilities without reading claims, policy or source rows.
It sends only exact operations that every backend declares. Missing capabilities keep work in PostgreSQL.
PostgreSQL retains every base-row predicate recheck.

Supported predicates include comparisons, NULL tests, `= ANY`, `<> ALL`, distinct tests, boolean tests and complete AND/OR/NOT trees.
LIKE accepts escape patterns. ILIKE requires proven C-locale case folding.
Text ordering requires byte semantics. Source metadata proves exact numeric precision before a numeric predicate pushes.
Exact values travel as canonical strings, without floating-point conversion.

PostgreSQL always performs the final sort. Foreign paths never claim pathkeys.
An ordered backend top-N request requires a complete exact order with the declared `unique_key` and no remaining local qualification.

Set `config.tables.unique_key` only for a column that is unique and never NULL. The declaration asserts this property without checking source rows.

The backend fetches limit plus offset candidates. Joins, distinct operations and windows prevent unsafe cuts.
A PostgreSQL sort merges candidates from different backends, so the core needs no k-way merge.

## Unordered limits

A plain single-relation query can push LIMIT plus OFFSET without ORDER BY or a unique key.
Every qualification must be exact. A local qualification, DISTINCT, aggregate, window or set operation prevents the cut.
PostgreSQL still applies the final OFFSET and LIMIT. Ordered cuts retain the complete-order and unique-key requirements.

## Aggregates

Count, sum, average, minimum and maximum push only when one backend can execute every input qualification and grouping key exactly.
Different-backend aggregates remain local. Unsupported expressions, HAVING, grouping sets and aggregate DISTINCT, FILTER or ORDER BY remain local.

The DuckDB backend unions same-backend sources before aggregation or top-N operations.
It returns averages as exact sum/count carriers. PostgreSQL C numeric division preserves `bigint` and decimal precision.
Ordering by an average remains local because its final division occurs outside DuckDB.
PostgreSQL retains final ordering and pagination over groups.

A denied ungrouped aggregate returns count zero and NULL for other measures without invoking a backend.

## Counts

Count semantics follow PostgREST 16.7.

- `count=exact` executes the authorized count query.
- `count=planned` uses the count query's top-level `Plan Rows`. Foreign scans default to the public estimate 1000.
- `count=estimated` counts at most `max-rows + 1` when a cap exists. It returns exact counts up to the cap.
  Above the cap, it returns the larger of that bounded count and the planned estimate.

An estimate and cap of 1000 can report 1001 for 2100 matching rows. Public estimates never measure a caller's authorized cardinality.
Without a `max-rows` cap, estimated mode counts the complete result and returns the larger of that count and the estimate.
The `rows` option of the foreign table sets the public estimate. See [Counts](../using.md#counts) for the user view.

## Execution and authorization

Foreign tables retain PostgreSQL column types. PostgreSQL completes aggregation, ordering and pagination under the caller's authorization. Client headers cannot override predicates, projection, limits or backend selection.

An authorized subject with no visible rows still shares the public planner estimate.
With the default scan estimate, an empty result can return planned status `206` and a range ending in `/1000`.
A below-cap estimated count returns the actual empty total instead. Planned totals are not evidence of authorized data.
Denied ungrouped SQL aggregates retain native empty-input behavior: count zero and NULL sums. Permission failures remain authorization errors.

The DuckDB library backend requires `duckdb.force_execution` off. With it on, a query that selects that backend fails immediately with SQLSTATE `XX000` and the message `duckdb.force_execution is not supported on pg_data_proxy foreign tables`.
The extension checks this setting during ABI inspection and at scan start. The core contains no DuckDB setting checks. The foreign table already pushes supported work to DuckDB, so leave this setting off.

The scoped `snapshot` and `changes` routes call shared functions in `api`.
The internal data-schema `files` helper does not become a public endpoint.

## Startup costs

`startup_cost` configures a foreign table or its server. The table option takes precedence.
The planner charges this public startup estimate for every scan or parameterized rescan, including aggregate paths.
Each returned row also adds 0.14 public transfer-cost units beyond PostgreSQL CPU costs.
See [Public startup costs](plugin.md#public-startup-costs) for calibration and options.

## Planning and operations

The FDW sends typed predicate and aggregate requests, not PostgREST grammar or client SQL.
The core resolves authorization, and the backend renders the row-policy predicate. The planner never derives estimates from the caller's authorized cardinality.
Ordinary EXPLAIN shows a foreign scan with `pg_data_proxy execution: owner backend SPI`.
Compatible aggregate paths report complete DuckDB groups. PostgreSQL handles unsupported shapes and global aggregation.

## Related pages

[Plugins](plugin.md), [Backend registry](backends.md), [Serving](serving.md)
