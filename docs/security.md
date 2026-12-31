# Security

Data Proxy enforces access in PostgreSQL, and no layer above it calculates permissions. A token gives a role, one project and a list of short schema names. The database role decides what the caller may do. The access policy decides which rows the caller reads.

## Where to start

| Question                                                | Read                                                                                                                                                |
| ------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------- |
| Which claims must a token have?                         | [Required JWT claims](tokens.md#required-jwt-claims)                                                                                                |
| What can each role do?                                  | [Roles](roles.md) and [Permissions](roles.md#permissions)                                                                                           |
| In which order does the system check a request?         | [Schema and row authorization](internals/serving.md#schema-and-row-authorization) and [Authorization flow](internals/serving.md#authorization-flow) |
| What does a status code mean?                           | [Requests](internals/serving.md#read-requests) and [Troubleshooting](troubleshooting.md)                                                            |
| How do I configure my identity provider?                | [Identity provider](tokens.md#identity-provider)                                                                                                    |
| How long does a token live, and how do I revoke access? | [Tokens](tokens.md#token-lifetime)                                                                                                                  |

The chart also limits the pods, the network paths and the images. See [Hardening](k8s.md).

## Configure the access model

Use the console, API or Terraform to manage schemas, tables, row rules and grants.
See [Kubernetes authentication settings](k8s.md#authentication) for Helm role names.
The token role determines permitted actions. The schema claim setting identifies the subject whose grants control row access.

### Tables and row rules

A fresh database has no configured schemas or tables. Project `default` already exists. Add data-access configuration through the API or Terraform, not Helm.

These fields describe the configuration document that the API reads and imports:

| Key                                  | Meaning                                                                                                        |
| ------------------------------------ | -------------------------------------------------------------------------------------------------------------- |
| `projects.default`                   | Data Proxy project `default`. It matches the token's `project` claim.                                          |
| `schemas.test`                       | Short schema name `test` within that project. The token's `schemas` array must include it.                     |
| `connection: test`                  | Required deployment connection name. It selects the adapter and identity, not the Data Proxy schema.          |
| `claim: preferred_username`          | Read the subject from the token's `preferred_username` claim and match it against `access.policies.subject`.   |
| `name: project.dataset.participants` | Fully qualified BigQuery source table. Here, `project` names the BigQuery project, not the Data Proxy project. |
| `strategy: full`                     | Copy the whole table when sync detects a change. This setting does not grant read access.                      |
| `rls[].column: region_id`            | Column whose values determine which rows a caller may read.                                                    |
| `rls[].attribute: region`            | Match this column against access grants with `attribute` equal to `region`.                                    |

`region` is a grant label, not a token claim or a database data type. The configuration maps that label to the table's `region_id` column.

### Configure through the API

Set `POSTGREST_URL` to the address where you reach PostgREST. The chart keeps this service inside the cluster by default. You decide whether to expose a separate endpoint. The public data API refuses configuration and grant management requests. Obtain `ADMIN_TOKEN` for a client with role `dp_admin` in project `default`.

This example uses the deployment connection `test` with the BigQuery adapter. See [Named connections](k8s.md#named-connections) for its configuration.
It creates schema `test`, registers the source table and defines its row rule:

```bash
curl --silent --show-error --fail --request POST \
  --oauth2-bearer "$ADMIN_TOKEN" \
  --header 'Content-Profile: config' \
  --header 'Content-Type: application/json' \
  --data '{
    "document": {
      "projects": {
        "default": {
          "schemas": {
            "test": {
              "connection": "test",
              "claim": "preferred_username",
              "tables": [{
                "name": "project.dataset.participants",
                "strategy": "full",
                "rls": [{"column": "region_id", "attribute": "region"}]
              }]
            }
          }
        }
      }
    }
  }' \
  "$POSTGREST_URL/rpc/current" | jq .
```

Grant subject `alice` access to region `north` in that table:

```bash
curl --silent --show-error --fail --request POST \
  --oauth2-bearer "$ADMIN_TOKEN" \
  --header 'Content-Profile: access' \
  --header 'Content-Type: application/json' \
  --header 'Prefer: return=representation' \
  --data '{
    "scope": "default.test.participants",
    "subject": "alice",
    "attribute": "region",
    "value": "north"
  }' \
  "$POSTGREST_URL/policies" | jq .
```

See [Configuration](rpc.md#configuration) for previewing imports and [Identity provider](tokens.md#identity-provider) for administrator token claims.

### Configure through Terraform

Alternatively, manage the same objects as Terraform resources. Configure the provider with the PostgREST address and administrator credentials. See [Provider configuration](terraform.md#configuration).

```hcl
resource "data_proxy_schema" "test" {
  provider        = data-proxy
  project         = "default"
  short_name      = "test"
  connection_name = "test"
  claim           = "preferred_username"
}

resource "data_proxy_table" "participants" {
  provider = data-proxy
  name     = "project.dataset.participants"
  schema   = data_proxy_schema.test.name
  strategy = "full"

  rls {
    column_name = "region_id"
    attribute   = "region"
  }
}

resource "data_proxy_grant" "alice" {
  provider   = data-proxy
  depends_on = [data_proxy_table.participants]
  scope      = "default.test.participants"
  subject    = "alice"
  attribute  = "region"
  value    = "north"
}
```

Use either approach for this example. If the resources already exist, import them before managing them with Terraform.

Run a [sync](sync.md) after configuring the source table. The following request example assumes a successful publication.

### Follow one request

Assume the identity provider issues a reader token with these claims. This example shows only the application claims, not the standard OIDC validation claims:

```json
{
  "role": "dp_api",
  "project": "default",
  "schemas": ["test"],
  "preferred_username": "alice"
}
```

An access policy row gives this subject access to region `north` in this table:

```json
{
  "scope": "default.test.participants",
  "subject": "alice",
  "attribute": "region",
  "value": "north"
}
```

Assume the published table contains these rows:

```json
[
  { "id": 1, "name": "Ana", "region_id": "north" },
  { "id": 2, "name": "Bruno", "region_id": "south" }
]
```

The reader requests the short served table name, not its source reference:

```http
GET /default/test/participants
```

With only this grant and no wildcard schema entries, the response contains one row:

```json
[{ "id": 1, "name": "Ana", "region_id": "north" }]
```

The request succeeds because:

1. `role: dp_api` permits data reads.
2. `project: default` and `schemas: ["test"]` reach the requested project and schema.
3. `claim: preferred_username` selects `alice`, which matches the grant's subject.
4. The grant covers this table, and `attribute: region` matches the configured row rule.
5. `value: north` matches the first row's `region_id`, but not the second row's value.

Without a matching grant, this reader sees no rows. See [Required JWT claims](tokens.md#required-jwt-claims), [Roles](roles.md) and [Schema and row authorization](internals/serving.md#schema-and-row-authorization) for other roles and rule combinations.

## Request results

The table maps each result of a request to its meaning.

| Result                           | Meaning                                                                                                    |
| -------------------------------- | ---------------------------------------------------------------------------------------------------------- |
| `200` with rows                  | Token, schema, role, grants, and RLS checks passed.                                                        |
| `200 []`                         | Filters or row policy expose no rows. A delete also returns this when its row-level security policy hides every target.                                  |
| `401`                            | The JSON Web Token (JWT) fails validation, exceeds its expiry time or has a format that PostgREST rejects. |
| `403` with `RBAC: access denied` | The request has no token. Istio refuses it before the proxy.                                               |
| `403`                            | Permission, token scope or database role configuration rejects the request.                                        |
| `400`                            | A claim, function argument or action has an invalid value. |
| `404`                            | The schema profile, table, snapshot, sync run or schedule is absent or outside the caller's scope.                                  |
| `409` | A sync run has the wrong status for the action, or the schema needs provisioning. |
| `503` | The proxy reaches `PROXY_MAX_INFLIGHT` while requests wait for PostgREST. |
| `502`, `503`, `504` | An upstream request fails. The proxy retries GET and HEAD twice, then returns the last response. |

With `ingress.auth.enabled`, the Istio policy of the proxy needs a valid token for each request. It allows only `GET` and `HEAD` on `/health` without a token, and on each path that ends in `/` when the Swagger UI is on. Any other request without the `Authorization` header gets `403` with the body `RBAC: access denied`, and not `401`. It never reaches the proxy.
