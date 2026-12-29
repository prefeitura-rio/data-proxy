# Interval grants

An exact grant matches a value. An interval grant compares a scalar column with numeric or temporal endpoints. Both use the existing column and attribute mappings. Attributes are non-empty data labels, not SQL identifiers. The subject identifies a person through the configured claim of the schema.

For example, map `account_id` to attribute `account` in the table's row rules. Then add this row to `access.policies` through the `access` profile:

```json
{
  "subject": "ana",
  "scope": "sales.orders",
  "attribute": "account",
  "interval": {
    "type": "number",
    "lower": "1",
    "upper": "1000",
    "bounds": "[)"
  }
}
```

Ana can read rows where `account_id >= 1 AND account_id < 1000`, within that scope. The interval does not expand the subject's schema access.

## Values and boundaries

Set exactly one of `value` and `interval`. Use `value` for an exact match. An interval has these fields:

| Field    | Meaning                                         |
| -------- | ----------------------------------------------- |
| `type`   | `number`, `date`, `timestamp` or `timestamptz`. |
| `lower`  | Optional lower endpoint, as a string.           |
| `upper`  | Optional upper endpoint, as a string.           |
| `bounds` | `[]`, `[)`, `(]` or `()`. The default is `[]`.  |

`[` and `]` include the endpoint. `(` and `)` exclude it. Omit one endpoint for an open-ended interval. At least one endpoint must exist. Empty or reversed intervals fail validation. The database removes null endpoint fields and supplies the default boundary style.

Numbers remain strings in JSON to preserve large integers and decimal precision. Endpoints must be finite decimal values within 38 decimal digits. The comparison preserves supported integer and decimal precision. FLOAT and DOUBLE follow native floating-point comparison semantics. Use DECIMAL columns when exact monetary comparisons matter.

Dates use `YYYY-MM-DD`. Timestamps use ISO date and time, with seconds and at most six fractional digits. `timestamp` endpoints have no timezone offset. `timestamptz` endpoints require `Z` or an explicit offset, such as `-03:00`. The comparison uses instants, not the text order of timezone offsets.

The API stores numeric endpoints in their shortest form. `10`, `10.0`, `+10` and `1e1` all become `10`, so the same interval is one row. Dates and timestamps keep the spelling that you send, because they have only one valid spelling.

Interval grants apply only to compatible numeric or temporal scalar columns. They do not convert numeric-looking text into numbers. Interval grants reject arrays, text ordering and boolean bounds. NULL and non-finite values do not match an interval. An unsupported precision comparison fails rather than rounding an endpoint.

## Combining grants

Exact grants and intervals of one attribute are alternatives. A condition matches any of its applicable exact values or intervals. Conditions within a group still combine with AND. Groups remain alternatives.

A missing or incompatible grant never removes a required condition. The existing wildcard grant, attribute `*` and value `*`, retains its meaning. An interval cannot use attribute `*`.

The same row predicate protects table reads, backend requests, aggregates, approximate distinct counts and change-feed preimages. Privileged raw-file access through `read_files` does not apply row filters. Do not grant raw-file access to users who must remain interval-restricted.

## Management, history and caches

The Access tab supports interval creation, edits and deletion. Keep exact-value bulk entry for lists of values. Searches include interval endpoints. Rule explanations display the available intervals without reading or counting data rows.

`access.audit` records the interval of each grant. The database enforces append-only history and controlled retention pruning. A grant without an interval has a null interval field. Backups include the interval field.

Cached responses preserve interval restrictions. Grant changes invalidate cached access decisions after propagation.

For Terraform, use the optional `interval` object instead of `value`. See [the provider reference](terraform.md). Exact-grant IDs use `scope/subject/attribute/value`. Interval IDs use the `interval:` namespace.

Preserve grants and append-only audit history during database recovery. See [Backups](internals/backups.md).
