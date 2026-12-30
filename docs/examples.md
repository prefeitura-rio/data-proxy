# API examples

Use these commands to read data from an existing Data Proxy deployment. They require Bash, curl 7.87 or later, jq and an access token from your OpenID Connect (OIDC) provider.

All data requests use the public HTTPS address. You need no cluster access or connection to the internal database API.

Outputs use illustrative data, not responses from your deployment. Row counts, estimates and cache state can differ.

## Find an example

| Task                                       | Section                                                                              |
| ------------------------------------------ | ------------------------------------------------------------------------------------ |
| Set the deployment address and credentials | [Before you start](#before-you-start)                                                |
| Check the public endpoint                  | [Check health](#check-health)                                                        |
| Authenticate with an existing OIDC client  | [Get a token](#get-a-token)                                                          |
| Read table rows                            | [List rows](#list-rows)                                                              |
| Choose columns and narrow the result       | [Select, filter, order and paginate](#select-filter-order-and-paginate)              |
| Read a pagination total                    | [Read exact, planned and estimated totals](#read-exact-planned-and-estimated-totals) |
| Count rows in one response                 | [Count returned rows](#count-returned-rows)                                          |
| Count rows within each group               | [Group rows and count them](#group-rows-and-count-them)                              |
| Estimate different values in a column      | [Count distinct values approximately](#count-distinct-values-approximately)          |
| Discover tables and columns                | [Read the OpenAPI document](#read-the-openapi-document)                              |
| Check response caching                     | [Inspect cache headers](#inspect-cache-headers)                                      |
| Understand a response                      | [Common responses](#common-responses)                                                |

## Before you start

Ask your deployment owner for the public API address, OIDC token endpoint, client credentials and the tables you can read. The OIDC client must already have the claims, audience and access grants that the deployment requires.

Set the addresses and client ID for your deployment. This token endpoint follows the Keycloak URL format:

```bash
BASE_URL=https://data.example.org
TOKEN_URL=https://identity.example.org/realms/example/protocol/openid-connect/token
CLIENT_ID=data-reader
```

Enter the client secret without displaying it or placing it in shell history:

```bash
read -r -s -p 'OIDC client secret: ' CLIENT_SECRET
```

Bash `read` has no long flag names. Here, `-r` preserves backslashes, `-s` hides input and `-p` displays the prompt.

The examples use project `myproject`, schema `my_schema` and table `participants`. Replace these names and the example columns with names from your deployment.

The table path is `/<project>/<schema>/<table>`. An access token and the table's access policy determine which rows you can read.

The outputs assume these six readable rows. The commands do not create or change them:

| `id` | `name`  | `city`           |
| ---- | ------- | ---------------- |
| 1    | `Ana`   | `Rio de Janeiro` |
| 2    | `Bruno` | `Niteroi`        |
| 3    | `Carla` | `Rio de Janeiro` |
| 4    | `Diego` | `Rio de Janeiro` |
| 5    | `Eva`   | `Niteroi`        |
| 6    | `Fabio` | `Rio de Janeiro` |

## Check health

This endpoint needs no token:

```bash
curl --silent --show-error --fail "$BASE_URL/health" | jq .
```

Output:

```json
{
  "status": "ok"
}
```

A successful health request does not confirm that your token can read a table.

## Get a token

This example uses an existing confidential OIDC client that permits the client credentials grant. It authenticates an application, not an interactive user.

```bash
TOKEN=$(curl --silent --show-error --fail --request POST \
  --data-urlencode 'grant_type=client_credentials' \
  --data-urlencode "client_id=$CLIENT_ID" \
  --data-urlencode "client_secret=$CLIENT_SECRET" \
  "$TOKEN_URL" | jq --raw-output --exit-status .access_token)
```

This command stores the access token in `TOKEN` and prints nothing on success.

For interactive access, obtain an access token through your organization's OIDC sign-in client instead. Use an access token, not an ID token.

Treat access tokens and client secrets as credentials. Do not share their values. Request a new access token when the current token expires.

## List rows

Read the first two rows in ID order:

```bash
curl --silent --show-error --fail \
  --oauth2-bearer "$TOKEN" \
  --url-query 'order=id.asc' \
  --url-query 'limit=2' \
  "$BASE_URL/myproject/my_schema/participants" | jq .
```

Output:

```json
[
  {
    "id": 1,
    "name": "Ana",
    "city": "Rio de Janeiro"
  },
  {
    "id": 2,
    "name": "Bruno",
    "city": "Niteroi"
  }
]
```

Table endpoints are read-only. An empty array can mean that no rows match your filters or access policy.

## Select, filter, order and paginate

Select three columns and filter by city. `--url-query` encodes spaces in the filter value:

```bash
curl --silent --show-error --fail \
  --oauth2-bearer "$TOKEN" \
  --url-query 'select=id,name,city' \
  --url-query 'city=eq.Rio de Janeiro' \
  --url-query 'order=id.asc' \
  --url-query 'limit=2' \
  "$BASE_URL/myproject/my_schema/participants" | jq .
```

Output:

```json
[
  {
    "id": 1,
    "name": "Ana",
    "city": "Rio de Janeiro"
  },
  {
    "id": 3,
    "name": "Carla",
    "city": "Rio de Janeiro"
  }
]
```

Read the next page with the same filter and order:

```bash
curl --silent --show-error --fail \
  --oauth2-bearer "$TOKEN" \
  --url-query 'select=id,name,city' \
  --url-query 'city=eq.Rio de Janeiro' \
  --url-query 'order=id.asc' \
  --url-query 'limit=2' \
  --url-query 'offset=2' \
  "$BASE_URL/myproject/my_schema/participants" | jq .
```

Output:

```json
[
  {
    "id": 4,
    "name": "Diego",
    "city": "Rio de Janeiro"
  },
  {
    "id": 6,
    "name": "Fabio",
    "city": "Rio de Janeiro"
  }
]
```

Choose an order that uniquely identifies each row. Data changes between requests can still shift an offset-based page.

See [Querying](using.md#querying) for other filter operators.

## Read exact, planned and estimated totals

The total appears in the `Content-Range` response header, not in the JSON body. These HEAD requests print only that header value and discard the rest.

Request an exact total:

```bash
curl --silent --show-error --fail --head \
  --oauth2-bearer "$TOKEN" \
  --header 'Prefer: count=exact' \
  --write-out '%header{content-range}\n' \
  --output /dev/null \
  --url-query 'limit=2' \
  "$BASE_URL/myproject/my_schema/participants"
```

Output:

```text
0-1/6
```

Request a planner estimate. This example shows an estimate of 1000, not the six readable rows:

```bash
curl --silent --show-error --fail --head \
  --oauth2-bearer "$TOKEN" \
  --header 'Prefer: count=planned' \
  --write-out '%header{content-range}\n' \
  --output /dev/null \
  --url-query 'limit=2' \
  "$BASE_URL/myproject/my_schema/participants"
```

Output:

```text
0-1/1000
```

Request an exact count for small results and an estimate for larger results:

```bash
curl --silent --show-error --fail --head \
  --oauth2-bearer "$TOKEN" \
  --header 'Prefer: count=estimated' \
  --write-out '%header{content-range}\n' \
  --output /dev/null \
  --url-query 'limit=2' \
  "$BASE_URL/myproject/my_schema/participants"
```

Output:

```text
0-1/6
```

For example, `0-1/6` describes a page of two rows out of a total of six. Use `exact` when the client needs an exact total. See [Counts](using.md#counts).

## Count returned rows

Count the rows in this response, not the total rows that match the query:

```bash
curl --silent --show-error --fail \
  --oauth2-bearer "$TOKEN" \
  --url-query 'limit=2' \
  "$BASE_URL/myproject/my_schema/participants" | jq length
```

Output:

```json
2
```

## Group rows and count them

Count the rows you can read in each city:

```bash
curl --silent --show-error --fail \
  --oauth2-bearer "$TOKEN" \
  --url-query 'select=city,total:count()' \
  --url-query 'order=city.asc' \
  "$BASE_URL/myproject/my_schema/participants" | jq .
```

Output:

```json
[
  {
    "city": "Niteroi",
    "total": 2
  },
  {
    "city": "Rio de Janeiro",
    "total": 4
  }
]
```

The result contains one object per city, with fields `city` and `total`.

## Count distinct values approximately

Estimate how many different cities appear in the rows you can read:

```bash
curl --silent --show-error --fail \
  --oauth2-bearer "$TOKEN" \
  --url-query 'schema=myproject__my_schema' \
  --url-query 'table=participants' \
  --url-query 'column=city' \
  "$BASE_URL/myproject/my_schema/rpc/approx_count_distinct" | jq .
```

Output:

```json
[
  {
    "approx_count_distinct": 2
  }
]
```

Distinct counts differ from pagination totals. See [RPC reference](rpc.md#shared-serving-rpcs) for arguments and precision.

## Read the OpenAPI document

Read the schema's API description:

```bash
curl --silent --show-error --fail \
  --oauth2-bearer "$TOKEN" \
  "$BASE_URL/myproject/my_schema/" | jq .
```

Output excerpt showing the table path, GET operation and one column filter:

```json
{
  "paths": {
    "/participants": {
      "get": {
        "parameters": [
          {
            "$ref": "#/parameters/rowFilter.participants.id"
          }
        ]
      }
    }
  }
}
```

When the deployment provides Swagger UI, open `https://data.example.org/docs/myproject/my_schema/` in a browser. Use its Authorize control with the access token value only. See [OpenAPI](using.md#openapi).

## Inspect cache headers

Print only the cache state and discard the body. A response from cache prints `HIT`:

```bash
curl --silent --show-error --fail \
  --oauth2-bearer "$TOKEN" \
  --write-out '%header{x-cache}\n' \
  --output /dev/null \
  --url-query 'limit=2' \
  "$BASE_URL/myproject/my_schema/participants"
```

Output:

```text
HIT
```

`HIT` identifies a cached response. `MISS` identifies a response that the proxy does not serve from cache. Cached data can lag behind a successful publication. See [Response source and cache](using.md#response-source-and-cache).

## Common responses

| Response        | Meaning and next action                                                                                        |
| --------------- | -------------------------------------------------------------------------------------------------------------- |
| `200` with `[]` | No rows match the request and its access policy. Check filters and confirm your expected access.               |
| `206`           | Partial content, not a failure. Read `Content-Range` and request the next page if needed.                      |
| `400`           | The request has invalid arguments. Check column names, filter syntax and the JSON error body.                  |
| `401`           | Authentication failed. Request a new access token and confirm the OIDC endpoint with your deployment owner.    |
| `403`           | Access is forbidden. Ask your deployment owner to check token scope, permissions and required claims.          |
| `404`           | The requested resource is unavailable. Confirm the project, schema and table names with your deployment owner. |
| `416`           | The requested range is invalid or outside the result. Check the offset and total.                              |

To read an error response and its headers, omit `--fail` and do not pipe the response to jq. Use an unconfigured schema to demonstrate a 404:

```bash
curl --silent --show-error --include \
  --oauth2-bearer "$TOKEN" \
  --url-query 'limit=1' \
  "$BASE_URL/myproject/unknown_schema/participants"
```

The response has status 404. Its JSON body is:

```json
{
  "error": "The path is /project/schema/table, and the schema is not known"
}
```
