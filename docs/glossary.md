# Glossary

This page defines the terms that the other pages use. Each term has one meaning on every page, except the word schema, which has three. The Tools table explains the services that the user guides name.

## Terms

| Term               | Meaning                                                                                                                                              |
| ------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------- |
| Access policy      | A collection of grants. Each grant names a scope, subject and attribute, plus an exact value or interval.                                            |
| Attribute          | A label that connects a table column to access grants. Different columns can share one attribute.                                                    |
| Adapter            | The code that reads one source type. BigQuery is the only implemented source adapter.                                                               |
| Batch              | The contiguous changed partitions of one table that a single dump task extracts with one query and one file. `sync.dumpBatchBytes` limits its size.  |
| Catalog            | The DuckLake metadata of one schema. It lives in the `ducklake` database, in a metadata schema with the name of the schema.                          |
| Change-feed cursor | A position that a client uses to request later data changes.                                                                                         |
| Claim              | A field in the JSON Web Token. The `role` claim names the role, and the `schemas` claim lists the schemas that the user may use.                     |
| Connection         | A deployment-defined name for an adapter type, its settings and optional credentials. Several connections can use one adapter with separate identities. |
| Fallback           | An additional read backend in source priority order. Its coverage excludes data that an earlier backend supplies.                                    |
| Job                | A Kubernetes Job. The chart runs jobs such as `provision`, and the sync worker creates one from a suspended CronJob on demand.                       |
| Permission         | One allowed action, such as `read_sync`. A role has permissions.                                                                                     |
| Physical name | The PostgreSQL schema name, `<project>__<short name>`, including in project `default`. The API path uses `/<project>/<schema>`. |
| Project | A named group of configured schemas. The `project` claim binds a token to one project. Its `schemas` claim lists short names within that project. |
| Provision          | The Kubernetes Job that creates or removes configured PostgreSQL schemas and catalog readers, then updates the served schema list.                   |
| Publisher          | A worker that commits extracted data to the served copy.                                                                                             |
| Queue              | Waiting work that a worker can execute when capacity becomes available.                                                                              |
| Standby | A PostgreSQL replica that receives updates from the primary database and serves read-only transactions. |
| Resume             | Put a cancelled sync run back in its queue. Use POST `/rpc/run` with `action: "resume"`.                                                             |
| Role               | A named set of permissions: `dp_api`, `dp_policy`, `dp_console`, `dp_admin` or `dp_platform`.                                                        |
| Row rule | A `config.rls` entry that maps table columns to grant attributes. Alternative rules combine with OR. Conditions within one rule combine with AND. |
| Row policy | The read-time filter that the backend applies from row rules, grants and token scope. |
| Row-level security policy | A PostgreSQL policy that controls which management rows a role may read or write. |
| Sync run           | One attempt to synchronize configured source tables. A run contains tasks.                                                                           |
| Scope              | The projects, schemas or tables that a token, grant or run covers.                                                                                   |
| Schema writer      | The worker slot that serializes publication and maintenance for one schema.                                                                          |
| Snapshot           | One version of a DuckLake catalog. Each catalog commit creates a snapshot. Publication and maintenance can create several snapshots in one sync run. |
| Source             | The external system that contains the original tables.                                                                                               |
| Step               | One recorded operation inside a workflow.                                                                                                            |
| Task               | One part of a sync run, such as extracting source rows or publishing a schema.                                                                       |
| Workflow           | Recorded work that can continue after a worker restarts.                                                                                             |

## Tools

| Tool          | Role in Data Proxy                                                                                                      |
| ------------- | ----------------------------------------------------------------------------------------------------------------------- |
| PostgreSQL    | The database. It stores the configuration, the access policy, the DuckLake catalogs and the DBOS state.                 |
| PostgREST     | An HTTP server that turns PostgreSQL views and functions into a REST API.                                               |
| PgDog         | A connection pooler. It sends each read to a PostgreSQL standby and each write to the primary.                          |
| DuckLake      | A table format. It keeps table metadata in PostgreSQL and table data in Parquet files.                                  |
| DuckDB        | A SQL engine. The `pg_duckdb` extension runs it inside PostgreSQL to read Parquet files.                                |
| Parquet       | A file format that stores table data in columns.                                                                        |
| SeaweedFS     | The S3-compatible object storage that contains the Parquet files.                                                       |
| Redis         | The response cache of the proxy.                                                                                        |
| OpenResty     | nginx with Lua. The proxy runs on it.                                                                                   |
| Istio gateway | The entry point of the cluster. It checks the JWT before it forwards a request.                                         |
| Keycloak      | The identity provider of the local and test clusters.                                                                   |
| Terraform     | The tool that manages infrastructure as code. The `data_proxy` provider lets it manage the configuration of Data Proxy. |

## Schema

The word schema has three meanings. A page uses the full phrase if the meaning is not clear.

- **PostgreSQL schema:** a namespace in the database. PostgREST serves each source schema as a profile. The proxy chooses the profile from the first two segments of the path.
- **Configured schema:** a row in `config.schemas`. It has one connection, one PostgreSQL schema and one catalog.
- **JSON schema:** a document that checks the shape of data, such as the `config` schema of the proxy.

## Acronyms

| Acronym | Expansion                                                                                        |
| ------- | ------------------------------------------------------------------------------------------------ |
| CNPG    | CloudNativePG, the operator that runs the PostgreSQL cluster.                                    |
| CORS    | cross-origin resource sharing.                                                                   |
| DBOS    | The library that runs the durable workflows. Its state lives in the `dbos` schema of PostgreSQL. |
| DSN     | data source name, the connection string of a database.                                           |
| JWKS | JSON Web Key Set, the public keys that verify tokens from an identity provider. |
| JWT     | JSON Web Token, the signed token that a client sends.                                            |
| KEDA    | Kubernetes Event-driven Autoscaling.                                                             |
| OIDC | OpenID Connect, the sign-in protocol that the console uses. |
| OTLP    | OpenTelemetry Protocol.                                                                          |
| PVC     | PersistentVolumeClaim, a Kubernetes request for storage.                                         |
| RBAC    | role-based access control.                                                                       |
| RLS     | row-level security.                                                                              |
| TTL     | time to live.                                                                                    |
