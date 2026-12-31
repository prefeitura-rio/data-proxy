# Tokens

Configure identity claims, obtain an access token and control its lifetime.
See [API examples](examples.md#get-a-token) for token requests.

## Required JWT claims

Each authenticated token belongs to exactly one project. A normal reader token has this shape:

```json
{
  "role": "dp_api",
  "project": "default",
  "schemas": ["test"],
  "preferred_username": "test_user_1"
}
```

For ordinary roles, `project` is one non-empty project name, never an array or wildcard. `schemas` is an array of short schema names within that project. The request path is `/default/test/<table>`.

The project selects the namespace. It does not grant access to every schema. Ordinary readers with an empty schema array reach no schema. `dp_admin` retains its `grant_all` reach across schemas inside the token project, never another project.

The `role` claim names one configured role. It supplies permissions, not cross-project access. Row policies still apply. The schema entry `test:*` lifts row filters for `test`, and `*` lifts them for every schema inside the token project. Use these wildcards only for intended unrestricted row access.

Only `dp_platform` can use the project `*` for cross-project administration. A `projects` claim, text-valued `schemas` and qualified entries such as `default.test` are invalid. Do not derive a missing project from the URL or silently use `default`.

The identity provider must control project assignment. Use a fixed client mapper or an administrator-controlled attribute, not an editable user field or request parameter.

Configure the identity claim per schema. If a schema uses `sub` instead of `preferred_username`, access-policy subjects must match `sub`.

### Scope of the claims

Physical schemas are `project__schema`. Policy scopes are `project.schema` or `project.schema.table`. Configuration documents contain a plural `projects` object. The JWT project claim is singular.

Health checks need no project claim. They do not grant anonymous data access.

## Identity provider

Configure `role`, `project`, `schemas` and the identity claim that each schema uses.

The diagram shows what happens to a token on its way to the data.

```mermaid
{{#include diagrams/api-client-token.mmd}}
```

### Configure the role claim in an identity provider

The token needs one `role` claim from the [role list](roles.md).

In Keycloak, do these steps:

1. Create the roles `dp_api`, `dp_policy`, `dp_console`, `dp_admin` and `dp_platform` as client roles of one client.
2. Give each user or service account one of them.
3. Add a _User Client Role_ mapper to the client scope. The next table gives its settings.

| Setting             | Value                              |
| ------------------- | ---------------------------------- |
| Client ID           | The client that defines the roles. |
| Token claim name    | `role`                             |
| Several values      | Off                                |
| Add to access token | On                                 |

Add a required single-valued `project` mapper from a fixed client setting or an administrator-controlled attribute. Users must not edit this value.

Add a multivalued mapper for `schemas` and another mapper for `preferred_username`. With another provider, use role and scope claims plus the identity claim that the schema configures.

A token carries one role. Select a role that includes all permissions the user needs.

An older Keycloak writes the single client role as the text `[dp_admin]`, even when _Multi-valued_ is off. PostgREST then finds no role. In that case replace the mapper with a _User Attribute_ mapper: the user attribute `role`, the claim name `role` and the type String. Then give each user the attribute `role` with the name of one role.

### Use another identity provider

Use a provider that issues JWTs and publishes a JWKS. Configure role and scope claims, plus the identity claim that the schema selects. Set these values, and then give each client the claims:

| Value                                                                  | What it sets                                                 |
| ---------------------------------------------------------------------- | ------------------------------------------------------------ |
| `ingress.auth.issuer`, `ingress.auth.jwksUri`, `ingress.auth.audience` | The gateway accepts only tokens of this issuer and audience. |
| `postgrest.jwksUri`                                                    | PostgREST validates the signature with these keys.           |
| `auth.jwtRoleClaim`                                                    | The claim that contains the role. The default is `$.role`.   |

| Claim                | Value                                 | How to add it                                                                                                                                                                                                               |
| -------------------- | ------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `role`               | One supported role, as text.          | Keycloak: a mapper that sets a fixed claim on a service client, or a _User Client Role_ mapper for users. Auth0: an Action that sets a custom claim. `Entra ID`: an app role, with a claims mapping policy that renames it. |
| `schemas`            | Required array of short schema names. | Use a multivalued attribute or fixed JSON array. An empty list grants no schema to ordinary readers. `schema:*` and `*` lift row filters only inside the token project.                                                     |
| `project`            | Required string naming one project.   | Use a fixed client mapper or an administrator-controlled attribute. Arrays and a `projects` claim are invalid. Only `dp_platform` permits the project `*`.                                                                  |
| `preferred_username` | The subject of the access policy.     | The usual identity claim. To use `sub` instead, set the schema configuration `claim` to `sub` and match policy subjects to that value.                                                                                      |

The schema configuration selects the identity claim. No automatic fallback changes a schema from `preferred_username` to `sub`. See [Required JWT claims](tokens.md#required-jwt-claims).

The token must also carry the audience that the gateway expects. Use the [token request examples](examples.md#get-a-token), then decode the token payload. Check `role`, the scope claims and the identity claim that the schema configures. Check that `aud` and `iss` match your values. Then call `/<project>/<schema>/<table>?limit=1`. A token with an unknown role gets 400 or 403, and a token without a role reads nothing.

A token cannot acquire permissions by naming an unknown role. Configure a role from the [role list](roles.md).

## Token lifetime

A token is valid until it expires. If you disable a user or change a role in the identity provider, nothing changes for a token that the user already has. It keeps its rights until it expires. The next token has the new role.

Set the access token lifetime to **5 minutes**. This is the Keycloak default. In Keycloak, open _Realm settings_, _Tokens_ and set _Access Token Lifespan_. A client can override it under _Clients_, _Advanced_, _Advanced settings_. Other providers have the same setting under another name.

## Revoke access

Delete the grant:

```bash
curl --silent --show-error --fail --request DELETE \
  --oauth2-bearer "$POLICY_WRITER_TOKEN" \
  --header "Accept-Profile: access" \
  --header "Content-Profile: access" \
  "${POSTGREST_URL}/policies?scope=eq.default.test&subject=eq.test_user_1&attribute=eq.region&value=eq.region_1"
```

Deleting a grant revokes its row access. To grant access again, create the grant again.
Access-policy changes invalidate cached responses. You need no resync or token refresh.
See [visibility delays](behaviors.md#2-a-read-can-precede-replication-of-a-write) and [cache behavior](using.md#response-source-and-cache).
