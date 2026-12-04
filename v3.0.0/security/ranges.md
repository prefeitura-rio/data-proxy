# Range grants

An exact grant matches a unit ID. A range grant compares a scalar column with numeric or temporal endpoints. Both use the existing column and unit-type mappings. Unit types are non-empty data labels, not SQL identifiers. The subject identifies a person through the configured claim of the schema.

For example, map `account_id` to unit type `account` in the table's row rules. Then add this row to `access.policy` through the `access` profile:

```json
{
  "subject": "ana",
  "scope": "sales.orders",
  "unit_type": "account",
  "range": {
    "type": "number",
    "lower": "1",
    "upper": "1000",
    "bounds": "[)"
  }
}
```

Ana can read rows where `account_id >= 1 AND account_id < 1000`, within that scope. The range does not expand the subject's schema access.

## Values and boundaries

Set exactly one of `unit_id` and `range`. Exact grants keep their existing shape. A range has these fields:

| Field | Meaning |
| --- | --- |
| `type` | `number`, `date`, `timestamp` or `timestamptz`. |
| `lower` | Optional lower endpoint, as a string. |
| `upper` | Optional upper endpoint, as a string. |
| `bounds` | `[]`, `[)`, `(]` or `()`. The default is `[]`. |

`[` and `]` include the endpoint. `(` and `)` exclude it. Omit one endpoint for an open-ended range. At least one endpoint must exist. Empty or reversed intervals fail validation. The database removes null endpoint fields and supplies the default boundary style.

Numbers remain strings in JSON to preserve large integers and decimal precision. Endpoints must be finite decimal values within 38 decimal digits. The comparison preserves supported integer and decimal precision. FLOAT and DOUBLE follow native floating-point comparison semantics. Use DECIMAL columns when exact monetary comparisons matter.

Dates use `YYYY-MM-DD`. Timestamps use ISO date and time, with seconds and at most six fractional digits. `timestamp` endpoints have no timezone offset. `timestamptz` endpoints require `Z` or an explicit offset, such as `-03:00`. The comparison uses instants, not the text order of timezone offsets.

PostgreSQL parses endpoints before storage. Endpoint spelling stays unchanged, so grant identities remain stable. Routing emits canonical temporal literals for DuckDB and uses UTC for timezone-aware values.

Range grants apply only to compatible numeric or temporal scalar columns. They do not convert numeric-looking text into numbers. Arrays, text ordering and boolean ranges are unsupported. NULL and non-finite values do not match a range. An unsupported precision comparison fails rather than rounding an endpoint.

## Combining grants

Exact grants and ranges of one unit type are alternatives. A condition matches any of its applicable exact values or ranges. Conditions within a group still combine with AND. Groups remain alternatives.

A missing or incompatible grant never removes a required condition. The existing wildcard grant, unit type `*` and unit ID `*`, retains its meaning. A range cannot use unit type `*`.

The same row predicate protects ordinary reads, fallback reads, aggregates, HLL estimates and change-feed preimages. Privileged raw-file access through `read_files` does not apply row filters. Do not grant raw-file access to users who must remain range-restricted.

## Management, history and caches

The Access tab supports range creation, edits and deletion. Keep exact-value bulk entry for lists of unit IDs. Searches include range endpoints. Rule explanations display the available intervals without reading or counting data rows.

`access.log` records each grant's range alongside its other fields. Existing append-only protections and controlled retention pruning stay in place. Old history has a null range field. Backups include the new field.

Cache-sharing identities include the grant kind, type, endpoints and boundary flags. A canonical structured SHA-256 digest distinguishes exact grants from ranges. Different intervals cannot reuse another subject's authorized cached answer. Grant changes also advance the policy revision and queue the existing proxy reload workflow.

For Terraform, use the optional `range` object instead of `unit_id`. See [the provider reference](../terraform.md). Existing exact-grant IDs and imports remain unchanged. Range IDs use the separate `range:` namespace.

## Deployment

Apply the new migration and update clients together. Refresh PostgREST's schema cache after the migration commits with `SELECT data_proxy.reload_postgrest();` as the database owner.

Rollback refuses to remove range support while access grants or access history contain ranges. It never deletes those grants or rewrites append-only history to force a downgrade.
