# Troubleshooting

Use this page when a request fails or returns no rows. [Request outcomes](troubleshooting.md#request-outcomes) lists what each status means, and the table lists what to check.

| Symptom                                              | Check                                                                                                                                                                                               |
| ---------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `401 Unauthorized`                                   | Check the JSON Web Token (JWT) signature, issuer, audience, expiry, and `role` claim.                                                                                                               |
| `403` with the body `RBAC: access denied`            | Istio refused a request without a token. Send the header `Authorization: Bearer <token>`. Only `GET` and `HEAD` on `/health`, and on each path that ends in `/` with the Swagger UI, need no token. |
| `403` with `permission denied to set role`           | Ask an operator to verify the database role setup. See [Database roles](internals/database.md#roles).                                                                                               |
| `403` with `permission denied for schema data_proxy` | Ask an operator to verify the installed database permissions. See [Database roles](internals/database.md#roles).                                                                                    |
| `200 []` for every table                             | Check `schemas`, the project and the schema in the path, the configured subject claim, and the rows of `access.policies`.                                                                           |
| `404` with `the schema is not known`                 | Check that the path is `/project/schema/table`, and check that the provision job ran for the schema.                                                                                                |
| Access policy write fails                            | Check that the token has `edit_policy` and `read_policy`, that its claims reach the scope of the grant, and that the request uses the profile `access`.                                             |
| Results differ between requests                      | Check `X-Cache` and the current publication. Every source uses the same JWT and row-level security (RLS) rules.                                                                                     |

See [Using the API](using.md), [Database Schema](internals/database.md) and [Proxy](internals/proxy.md) for related details.

---

## Request outcomes

This table lists what a client sees and why. A status can come from the gateway, the proxy, PostgREST or the database.

| Status                           | Cause                                                                                                                                                                            | Source                |
| -------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------- |
| `200 []`                         | An ordinary token has an empty schema list, no enabled access policy row matches its subject, or a row policy hides every row. A delete that a row-level security policy hides also returns it. | Database              |
| `400`                            | The claim names an unknown schema, a function gets an unknown action, or the token has an unknown role.                                                                          | Database or PostgREST |
| `403`                            | A token has missing or malformed project scope, or requests another project.                                                                                                     | Proxy or database     |
| `401`                            | The signature, issuer, audience or expiry of the token is not valid.                                                                                                             | Gateway               |
| `403` with `RBAC: access denied` | The request has no token. See [Expected results](security.md#request-results).                                                                                                   | Gateway               |
| `403`                            | The role lacks permission, a row-level security policy refuses the write, or the schema or table is absent or outside scope.                                                    | Database              |
| `404`                            | The sync run or the schedule does not exist for this token, or the schema profile is unknown.                                                                                    | Database or PostgREST |
| `409`                            | A sync run is in the wrong status for the action, or the schema needs provisioning.                                                                                              | Database              |
| `503`                            | `PROXY_MAX_INFLIGHT` requests already wait for PostgREST.                                                                                                                        | Proxy                 |
| `502`, `503` or `504`            | PostgREST fails. The proxy retries a `GET` or `HEAD` twice and then returns the last answer.                                                                                     | PostgREST or proxy    |
