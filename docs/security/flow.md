# Authorization flow

This page shows how a token becomes a database role and a row filter, and which PostgreSQL roles take part.

The proxy puts the role in the cache key, so a token with another role never gets an answer that another token cached.

[Request sequence](../architecture/serving.md#request-sequence) shows the JSON Web Token (JWT) and row-level security (RLS) flow. The gateway checks the token, PostgREST switches to the role of the token and the database applies the checks.

CloudNativePG (CNPG) manages the roles `ops` (the owner and a superuser), `duckdb` (the read-only catalog login), `rbac`. The bootstrap migration creates `anon`, `dp_api` and the `serving` and signer logins, because CNPG resets the memberships of a managed role. Migration 64 creates the other `dp_*` roles as `ops`:

| Role                     | Purpose                                                                        |
| ------------------------ | ------------------------------------------------------------------------------ |
| `anon`                   | Role of a request to PostgREST without a token, with no application table access. From outside the cluster, a request without a token gets `403 RBAC: access denied` from Istio and never reaches this role. The [configuration call](../proxy/reload.md) of the proxy uses it. |
| `dp_api`, `dp_policy`, `dp_console`, `dp_admin` | One role for each role of `rbac.json`. A token switches to the role of its `role` claim, and the rules decide what that role may do. The schema and row policies limit the rows. |
| `serving`                | The login of the serving layer: PostgREST, the PgDog pool and the recovery Deployment (`auth.servingRole`). It is `NOINHERIT` and can switch to `anon` and to every `dp_*` role. |

[Database](../grants.md#roles) describes each role and why `ops` is a superuser.

Init-db creates the `data_proxy` schema, the schema of the `pg_data_proxy` extension. `data_proxy` is not in `PGRST_DB_SCHEMAS`, so these objects are not exposed as RPC endpoints. `postgrest.pre_request()` copies JWT claims into transaction-local PostgreSQL settings. `USAGE` on `data_proxy` does not grant application table access.
