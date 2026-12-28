# Terraform provider

The Data Proxy Terraform provider manages projects, schemas, tables, row policies and access grants through PostgREST.
It authenticates with the OAuth 2.0 client credentials grant.

To contribute to the provider, see [provider development](internals/terraform.md).

## Configuration

The provider source address is `<host>/<namespace>/data-proxy`. Use the registry address from your deployment.
Use `data-proxy` as the local provider name and set `provider = data-proxy` on resources and data sources.

Configure credentials in the provider block or environment variables. Block values take precedence, including empty strings.

| Attribute       | Variable                   | Type                        | Content                                                                                  |
| --------------- | -------------------------- | --------------------------- | ---------------------------------------------------------------------------------------- |
| `endpoint`      | `DATA_PROXY_ENDPOINT`      | string, required            | The address where Terraform reaches PostgREST.                                           |
| `token_url`     | `DATA_PROXY_TOKEN_URL`     | string, required            | The address of the token endpoint of the identity provider.                              |
| `client_id`     | `DATA_PROXY_CLIENT_ID`     | string, required            | The client ID for the client credentials grant.                                          |
| `client_secret` | `DATA_PROXY_CLIENT_SECRET` | string, required, sensitive | The client secret for the client credentials grant. Terraform hides it in the output.    |
| `scopes`        | `DATA_PROXY_SCOPES`        | list of strings             | The scopes to request with the token. The variable separates them with commas or spaces. |

A required value must come from the block or from its variable. The provider fails with one error for each value that is missing.

The chart keeps PostgREST inside the cluster by default. You decide whether to keep it private or expose it through a separate endpoint. Point Terraform at the PostgREST address you provide. The public data proxy refuses configuration and grant management requests.

Use TLS and appropriate access controls if you expose PostgREST.

The credentials need `read_config` and the write permissions for the resources that Terraform manages.
A refused request names the permission that it needs. See [roles](roles.md) for each role's permissions.

```hcl
terraform {
  required_providers {
    data-proxy = {
      source = "registry.example.com/example/data-proxy"
    }
  }
}

provider "data-proxy" {
  endpoint  = "https://postgrest.example.com"
  token_url = "https://id.example.com/realms/example/protocol/openid-connect/token"
  client_id = "terraform"
  scopes    = ["openid"]
}
```

`terraform init` downloads the archive and checks the signature and the checksum. Do not write the client secret in a `.tf` file. Set `DATA_PROXY_CLIENT_SECRET`, or give it to Terraform as a variable from your secret store.

## Resources

Every resource of the provider needs `provider = data-proxy`. A refused write names the permission that it needed, such as `create_config`.

A provider credential belongs to one project. Only a `dp_platform` credential can carry the project `*`, and the provider does not use it. Resource project fields must match its JWT `project`. Use provider aliases with distinct credentials to manage different projects. The token uses short schema names, while resource IDs retain physical `project__schema` names.

### `data_proxy_project`

A project groups schemas. The project `default` exists already, so the resource refuses that name.

```hcl
resource "data_proxy_project" "sales" {
  provider = data-proxy
  name     = "sales"
}
```

- `name`: a lowercase letter and up to 29 lowercase letters and digits. A change replaces the project.
- `updated_at` and `updated_by`: filled by the database.

The database refuses to delete a project that has schemas, so Terraform deletes the schemas first. Import with the name: `terraform import data_proxy_project.sales sales`.

### `data_proxy_schema`

A schema groups tables that use one named connection. Define connections in the [deployment settings](k8s.md#named-connections), then select one here.

```hcl
resource "data_proxy_schema" "orders" {
  provider            = data-proxy
  project             = data_proxy_project.sales.name
  short_name          = "orders"
  connection_name     = "test"
  claim               = "preferred_username"
  deletion_protection = false
}
```

| Attribute                                  | Content                                                                               |
| ------------------------------------------ | ------------------------------------------------------------------------------------- |
| `project`                                  | The project. The default is `default`. A change replaces the schema.                  |
| `short_name`                               | The name inside the project. A change replaces the schema.                            |
| `name`                                     | The physical name: `<project>__<short_name>`, also in `default`. Tables use it.       |
| `connection_name` | Required deployment connection name. It has no default. The connection supplies the adapter, settings and identity. |
| `claim`, `encrypted` | The identity claim for row grants and the file encryption setting. |
| `deletion_protection`                      | Refuses the delete while it is `true`, which is the default. Only Terraform reads it. |

A create waits until the sync provisions the schema, for 5 minutes at most. A delete waits until the sync drops it, for 10 minutes. Set `timeouts { create = "0s" }` or `delete = "0s"` to skip the wait. A replace or a delete drops the data, so the plan shows it.

`connection_name` maps to the API and configuration-document field `connection`. Terraform does not manage connection credentials.

Import with the physical name. An imported schema has deletion protection.

### Names

- A project name cannot be `access`, `api`, `config`, `console`, `rbac`, `dbos`, `schemas`, `syncs`, `postgrest`, `public`, `duckdb`, `rpc`, `docs` or `v1`. A web address or a PostgreSQL schema of the system uses these names.
- A schema short name has no two underscores in a row.
- `<project>__<short_name>` has at most 56 bytes. The project `default` counts with its name, so a short name in `default` has at most 47 bytes.

### `data_proxy_table`

A table that the sync copies from the source into a schema.

```hcl
resource "data_proxy_table" "orders" {
  provider = data-proxy
  name     = "sales.dataset.orders"
  schema   = data_proxy_schema.orders.name
  sort     = ["order_id"]

  rls {
    column_name = "area"
    attribute   = "area"
  }

  rls {
    condition {
      column_name = "region_id"
      attribute   = "region"
    }
    condition {
      column_name = "unit_id"
      attribute   = "unit"
    }
  }
}
```

- `name` and `schema`: a change replaces the table and syncs it again.
- `strategy`: `full` (default) or `partitioned`. `n` needs `partitioned`.
- Configure read `backends` through the configuration document. The provider does not manage backend registration or lists.
- `cache_ttl`: the seconds that the proxy caches an answer.
- `partitioning`: a JSON array of partition transforms. `sort`: a list of columns.
- `rls`: a row policy. The schema needs a `claim`, or the database refuses it. Policies are alternatives. Write one condition as `column_name` and `attribute`. Write two or more conditions that all must match as `condition` blocks. The two forms do not mix, and the provider rejects a single `condition` block. The order of the blocks stays the same.

A change of `rls` replaces the policies of the table in one call, so a failure leaves the old policies. A change of the strategy, the partitioning, the sort or the policies makes the next sync rebuild the table. Import with the name.

### `data_proxy_grant`

A grant of the access policy. It lets a subject read rows that match an exact value or interval within a scope: a project, a schema or a table.

```hcl
resource "data_proxy_grant" "reader" {
  provider  = data-proxy
  scope     = "${data_proxy_schema.orders.project}.${data_proxy_schema.orders.short_name}"
  subject   = "reader@example.org"
  attribute = "unit"
  value     = "42"
}
```

The scope is `project`, `project.schema` or `project.schema.table`, inside the credential’s bound project. JWT credentials cannot manage a global scope. A grant covers its scope and what is below it. Attribute `*` with value `*` grants every row in scope. Changing a grant field replaces its row.

Manage static grants only, such as the grants of service accounts. An application that registers its own grants would delete rows that it did not write.

Import with `scope/subject/attribute/value`: `terraform import data_proxy_grant.reader default.orders/reader@example.org/unit/42`.

## Data sources

Every data source needs `provider = data-proxy` too. A read fails when the object does not exist or the token cannot see it.

| Data source                   | Arguments                             | Content                                                                                                    |
| ----------------------------- | ------------------------------------- | ---------------------------------------------------------------------------------------------------------- |
| `data_proxy_permissions`      | none                                  | The permissions of the token, such as `read_config`.                                                       |
| `data_proxy_project`          | `name`                                | The project row.                                                                                           |
| `data_proxy_schema`           | `name`, or `short_name` and `project` | The schema row, including `connection_name`, its claim and encryption setting. `project` defaults to `default`.                              |
| `data_proxy_table`            | `name`                                | The table row and its `rls` list.                                                                          |
| `data_proxy_schema_health`    | `name`                                | Whether the sync created the schema (`schema_exists`), and the `view_count`.                               |
| `data_proxy_table_sync_state` | `name`                                | Whether the sync published the table (`synced`), its `signature` and `partition_count`.                    |
| `data_proxy_config`           | none                                  | The configuration as a JSON `document` grouped by project, with the empty projects.                        |
| `data_proxy_audit`            | `schema` and `limit`, both optional   | The audit of the configuration: the newest changes in `entries`, newest first. The default `limit` is 100. |

### Examples

Read a schema that Terraform does not manage, and use its physical name:

```hcl
data "data_proxy_schema" "existing" {
  provider   = data-proxy
  short_name = "orders"
}

resource "data_proxy_table" "orders" {
  provider = data-proxy
  name     = "sales.dataset.orders"
  schema   = data.data_proxy_schema.existing.name
}
```

Start from an existing environment. The export has the same shape that the console exports and `POST /rpc/current` imports:

```hcl
data "data_proxy_config" "this" {
  provider = data-proxy
}

output "projects" {
  value = keys(jsondecode(data.data_proxy_config.this.document).projects)
}
```

Wait for a schema in a later step of a pipeline:

```hcl
data "data_proxy_schema_health" "orders" {
  provider = data-proxy
  name     = "default__orders"
}

output "ready" {
  value = data.data_proxy_schema_health.orders.schema_exists
}
```

## Interval grants

Use `interval` instead of `value` for a numeric or temporal interval. Endpoints are strings, so Terraform does not round precise values.

```hcl
resource "data_proxy_grant" "accounts" {
  provider  = data-proxy
  scope     = "sales.orders"
  subject   = "ana"
  attribute = "account"
  interval = {
    type   = "number"
    lower  = "1"
    upper  = "1000"
    bounds = "[)"
  }
}
```

The table's row rule maps its column to `attribute`. Set exactly one of `value` and `interval`. Either endpoint can be absent, but not both. Supported types are `number`, `date`, `timestamp` and `timestamptz`. Bounds default to `[]`. See [interval grants](intervals.md) for precision, timezones and compatibility rules.

Every interval field replaces the grant when it changes. Exact grants use four-part IDs: `scope/subject/attribute/value`. Interval IDs start with `interval:`. Use that computed ID for imports. Import and refresh preserve endpoint strings and boundary flags.
