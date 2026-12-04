# Identity provider

This page shows how to set up the `role`, `project` and `schemas` claims in your identity provider. It also says what another provider needs, and how to check the roles when you deploy.

The diagram shows what happens to a token on its way to the data.

```mermaid
%% API client token
sequenceDiagram
  participant c as API client
  participant idp as Identity provider
  participant gw as Istio gateway
  participant pgrst as PostgREST
  participant db as PostgreSQL
  c->>idp: ask for a token
  idp-->>c: JWT with role, schemas<br/>and preferred_username
  c->>gw: request with Authorization: Bearer
  gw->>idp: signing keys (JWKS), cached
  gw->>gw: check signature, issuer,<br/>audience and expiry
  gw->>pgrst: request
  pgrst->>db: switch to the role claim
  db-->>pgrst: rows allowed by the policy
  pgrst-->>c: answer
```

## Set up the role claim in an identity provider

The token needs one `role` claim with the name of a role of `rbac.toml`.

In Keycloak, do these steps:

1. Create the roles `dp_api`, `dp_policy`, `dp_console` and `dp_admin` as client roles of one client.
2. Give each user or service account one of them.
3. Add a *User Client Role* mapper to the client scope. The next table gives its settings.

| Setting | Value |
| --- | --- |
| Client ID | The client that defines the roles. |
| Token claim name | `role` |
| Several values | Off |
| Add to access token | On |

Add a required single-valued `project` mapper from a fixed client setting or an administrator-controlled attribute. Users must not edit this value.

Add a multivalued mapper for `schemas` and another mapper for `preferred_username`. With another provider, use role and scope claims plus the identity claim that the schema configures.

A user who needs two roles takes a role that inherits both in `rbac.toml`, because a token has one.

An older Keycloak writes the single client role as the text `[dp_admin]`, even when *Multi-valued* is off. PostgREST then finds no role. In that case replace the mapper with a *User Attribute* mapper: the user attribute `role`, the claim name `role` and the type String. Then give each user the attribute `role` with the name of one role.

The `k3d` test realm has one client, `idp`, that's set up like this recipe:

- the client roles `dp_api` and `dp_console`
- a *User Client Role* mapper for `role`
- a *User Attribute* mapper with several values for `schemas`
- the users `idp_viewer` and `idp_console` that log in with a password

The `idp` scenario of the end-to-end suite reads their tokens and uses them on the data API and on the console. The other test clients carry a fixed `role` claim.

Use that token and the profile `access`. Send the request to the address of PostgREST, because the data proxy refuses the profile `access`:

```bash
curl --request POST \
  --header "Authorization: Bearer ${POLICY_WRITER_TOKEN}" \
  --header "Content-Type: application/json" \
  --header "Accept-Profile: access" \
  --header "Content-Profile: access" \
  --header "Prefer: resolution=merge-duplicates" \
  --data '[
    {"scope": "default.test", "subject": "test_user_1", "unit_type": "region", "unit_id": "region_1"}
  ]' \
  "${POSTGREST_URL}/policy"
```

The access policy subject must equal the configured identity claim in the end-user JSON Web Token (JWT).

## Use another identity provider

Use a provider that issues JWTs and publishes a JWKS. Configure role and scope claims, plus the identity claim that the schema selects. Set these values, and then give each client the claims:

| Value | What it sets |
| --- | --- |
| `ingress.auth.issuer`, `ingress.auth.jwksUri`, `ingress.auth.audience` | The gateway accepts only tokens of this issuer and audience. |
| `postgrest.jwksUri` | PostgREST validates the signature with these keys. |
| `auth.jwtRoleClaim` | The claim that contains the role. The default is `$.role`. |

| Claim | Value | How to add it |
| --- | --- | --- |
| `role` | One role of `rbac.toml`, as text. | Keycloak: a mapper that sets a fixed claim on a service client, or a *User Client Role* mapper for users. Auth0: an Action that sets a custom claim. `Entra ID`: an app role, with a claims mapping policy that renames it. |
| `schemas` | Required array of short schema names. | Use a multivalued attribute or fixed JSON array. An empty list grants no schema to ordinary readers. `schema:*` and `*` lift row filters only inside the token project. |
| `project` | Required string naming one project. | Use a fixed client mapper or an administrator-controlled attribute. Arrays, wildcards and the legacy `projects` claim are invalid. |
| `preferred_username` | The subject of the access policy. | The usual identity claim. To use `sub` instead, set the schema configuration `claim` to `sub` and match policy subjects to that value. |

The schema configuration selects the identity claim. No automatic fallback changes a schema from `preferred_username` to `sub`. See [Required JWT claims](claims.md).

The token must also carry the audience that the gateway expects. Use the [token request examples](../using.md#try-it-locally), then decode the token payload. Check `role`, the scope claims and the identity claim that the schema configures. Check that `aud` and `iss` match your values. Then call `/<project>/<schema>/<table>?limit=1`. A token with an unknown role gets 400 or 403, and a token without a role reads nothing.

A claim that names a role that isn't in `rbac.toml` never gains rights. PostgREST can switch only to the roles that the serving login is a member of. `verify-rbac` makes sure that this list is the list of the file.

## Check the roles at deploy time

Two checks keep `rbac.toml` and the database in step. `chart:lint:toml` checks `rbac.toml` against `rbac.schema.json`: each object has a description and an action, and each role has a name. The `configure-db` Job runs `verify-rbac` after it loads the rules. It fails in three cases. A role is missing. A request role can log in or is a superuser. The serving login belongs to a role that the file doesn't list. A role that left the file can't keep its rights without a failed upgrade.

A permission that the SQL asks for and the file lacks ends as an HTTP 500 at run time. The `roles` scenario of the end-to-end suite checks this.
