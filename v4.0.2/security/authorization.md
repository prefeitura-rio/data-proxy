# Schema and row authorization

Authorization has two independent conditions. The diagram shows the order of the checks.

```mermaid
%% Authorization checks
flowchart TD
  request["Request"] --> token{"Has a token?"}
  token -->|"no"| denied["403 RBAC: access denied<br/>from the gateway"]
  token -->|"yes"| valid{"Valid token?"}
  valid -->|"no"| refused["401 from the gateway"]
  valid -->|"yes"| role["Switch to the role<br/>of the role claim"]
  role --> schema{"Is the schema in the<br/>schemas claim?"}
  schema -->|"no"| none["200, no rows"]
  schema -->|"yes"| all{"Does the claim have * or<br/>schema:* ?"}
  all -->|"yes"| every["Every row of the table"]
  all -->|"no"| policy{"Does an access policy row<br/>match the subject and the unit?<br/>A grant * and * matches all.<br/>A table with no rules has<br/>no unit to match."}
  policy -->|"yes"| unit["The rows of those units"]
  policy -->|"no"| none
```

## Schema condition

The token must name the project and list the short schema name:

```json
"project": "default",
"schemas": ["test"]
```

The client names the same project and schema in the path:

```http
GET /default/test/participants
```

The entry `*` stands for every schema inside the token project. Use it only for a debugging account in staging. The token then reaches every schema inside that project, and it also reads every row, as the next section describes.

```json
"project": "default",
"schemas": ["*"]
```

The element `<schema>:*` reaches one schema and reads every row of it inside the token project. A token with it needs no grant for that schema, and it reaches no other schema.

```json
"project": "default",
"schemas": ["test:*"]
```

## Row condition

For a table with this configuration:

```json
"rls": [
  {"column": "region_id", "unit_type": "region"}
]
```

an active access policy row must match the user's subject and the row's unit:

```text
subject = the value of the schema's configured JWT identity claim
AND scope covers the requested table
AND unit_type matches the condition
AND (unit_id matches the row OR a compatible range contains its value)
```

A project-bound token whose `schemas` claim has `*`, or `<schema>:*` for the schema of the table, skips this condition and reads every row.

A subject with the grant `unit_type = '*'` and `unit_id = '*'` in `access.policy` reads every row of the tables that the scope of the grant covers. The scope is a project, a schema or a table inside the token project. Existing global scopes require database-operator maintenance. Revoking the grant deletes the row, like any other grant.

### A list column

The column of an `rls` rule can contain a list of text, such as `area_responsavel` with the type `ARRAY<STRING>` in BigQuery. A row is visible when at least one value of the list equals a unit of the grant. A row with an empty list or a NULL list is visible only to a reader of every row. A list of another type stops the sync with an error.

### Groups that need several conditions

A rule has a list of conditions. A reader sees a row when all conditions of one rule match grants. Rules are alternatives, so any one rule is enough. A rule of two conditions or more is a group:

```json
"rls": [
  {"conditions": [
    {"column": "region_id", "unit_type": "region"},
    {"column": "unit_id", "unit_type": "unit"}
  ]},
  {"conditions": [{"column": "area", "unit_type": "area"}]}
]
```

A reader sees a row when its `region_id` and its `unit_id` match grants, or when its `area` matches a grant.

A rule needs a grant for each of its conditions. A reader who lacks one grant gets no row from that rule. A missing grant never widens the filter.

The short form `{"column": "area", "unit_type": "area"}` means a rule of one condition. The database stores and returns the full form. Nobody writes a number for a group, and no API shows one.

A schema `claim` uses letters, digits and underscores, with no digit first, so it can select a request setting. A `unit_type` is a non-empty data label. SQL quoting preserves labels with hyphens, Unicode or quotes.

### A table with no rules

The default is to deny. A table with no `rls` rules has no unit column to match, so it returns no row to a token that lists the schema. Only two cases read it: a token with `*` or `<schema>:*`, and a subject with the grant `*` and `*`. To give a user the rows, grant `*` and `*`, or add `rls` rules to the table and grant its units.

The same rule applies to the table function, the aggregate function and the change feed of the table.

An access policy row exists only while the grant is active. Revoking access deletes the row. A missing schema claim or access policy grant normally returns `200 []`. It isn't an authentication error.

## Seed access policy

Create one confidential client for the service that manages the access policy, and give its token the role `dp_policy` for the schemas that it manages. Its token looks like this:

```json
{
  "role": "dp_policy",
  "project": "default",
  "schemas": ["test"],
  "preferred_username": "test_policy"
}
```

The token reads and writes `access.policy` for the scopes that its claim reaches. `dp_policy` has the four policy permissions `read_policy`, `create_policy`, `edit_policy` and `delete_policy`, and `read_config`. `read_config` shows the token the schemas and tables of its claim, and `config.config()`, so a service can list its own scopes. The token can't change the configuration. Deleting a row revokes the grant. The database records the change in `access.log`.


A condition can match an exact unit grant or a compatible typed numeric or temporal range grant. See [range grants](ranges.md) for boundary rules and cache isolation.
