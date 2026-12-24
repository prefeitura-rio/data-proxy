# Database roles and grants

This page describes the PostgreSQL roles, the security of the functions, the pushdown of the predicates and the S3 access. [Database Schema](database.md) describes the schemas.

## Roles

| Role | Purpose |
| --- | --- |
| `anon` | The role of a request without a token. It has no access to application data. |
| `dp_api`, `dp_policy`, `dp_console`, `dp_admin` | One role for each role of `rbac.json`. A token switches to the role of its `role` claim. The last three roles are members of `dp_api` and share its grants. `rbac.can()` and `rbac.reaches()` decide what each role may do. |
| `serving` | The login of the serving layer (`auth.servingRole`). PostgREST and the PgDog pool connect with it. The recovery readiness probe also uses it, but the recovery process uses `ops`. It's `NOINHERIT` and a member of `anon` and of every `dp_*` role. It has no rights of its own and only switches into the request role of the token. The first migration of `migrations/bootstrap` creates it with the password of its Secret. No token can switch to it. |
| `ops` | The owner of both databases (`cnpg.db.user`). It's the login of every internal workload: the sync workers, the recovery deployment, the chart jobs, the backup, and the autoscaler. It's a superuser. pg_duckdb turns the local file system off for every other role, and DuckDB loads its extensions and writes its persistent secrets there. It owns the `SECURITY DEFINER` functions that run DuckDB. No token can switch to it. |
| `duckdb` | The read-only login of the catalog database. pg_duckdb uses it to read the metadata schemas. |

The bootstrap migration creates `anon` and `dp_api`. Migration 64 creates the other `dp_*` roles as `ops`, so a new role in `rbac.json` needs no chart change.

The Secret of a login has the name `<release>-cnpg-<role>`: `-cnpg-ops`, `-cnpg-serving` and `-cnpg-duckdb`. The bootstrap migration creates the `serving` login and sets its password, `provision` records `pgrst.db_schemas` on it, and the PgDog users Secret carries it.

## Security and predicate pushdown

The PostgreSQL functions are `SECURITY DEFINER` and read `access.policies` using the request claim settings. They build the allowed-row predicate and pass it into the DuckDB SQL query. This enforces RLS before the Parquet scan returns rows.

An `rls` rule on a list column, such as `ARRAY<STRING>`, gives a row to a user. At least one value of the list must match a grant.

The private reader builds the access policy predicate once and passes it to each source helper. See [Security](security/index.md).

Foreign scans retain all columns for local rechecks. Compatible predicates and single-source ordering can execute remotely, while PostgreSQL retains pagination.
Fallback tables retain local ordering and aggregation. See [Query pushdown](proxy/pushdown.md).
Reconciliation creates private readers before their foreign tables. The proxy does not construct filter or projection packets.

## S3 access

The chart creates an S3 secret from `S3_ACCESS_KEY` and `S3_SECRET_KEY`. pg_duckdb uses the configured DuckDB S3 secret to read DuckLake Parquet.

The chart projects production GCP credentials into every CNPG instance through `gcp.existingSecret`, because BigQuery fallback queries can run on read replicas.

---
