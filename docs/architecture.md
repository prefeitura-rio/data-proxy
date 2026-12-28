# Architecture

Data Proxy copies source tables into DuckLake and serves them through a PostgreSQL REST API. The serving, sync and console layers share the database and access policy.

```mermaid
{{#include diagrams/system-components.mmd}}
```

## Layers

| Layer   | Responsibility                                          | Page                                           |
| ------- | ------------------------------------------------------- | ---------------------------------------------- |
| Serving | Answers queries with the rows that the caller can read. | [Serving layer](architecture.md#serving-layer) |
| Sync    | Copies source tables and publishes them for readers.    | [Sync layer](architecture.md#sync-layer)       |
| Console | Manages configuration, access grants and sync runs.     | [Console layer](architecture.md#console-layer) |

## Where state lives

PostgreSQL stores configuration, access grants, audit history, workflow state and DuckLake catalogs. Object storage stores the Parquet files. Redis caches API responses and stores no authoritative state.

The sync layer writes the catalogs and files. The serving layer reads them through PostgreSQL. See [Database Schema](internals/database.md) for the storage layout and [Topology](internals/topology.md) for deployment.

## Authentication

| Boundary            | Identity                                       | Details                                                             |
| ------------------- | ---------------------------------------------- | ------------------------------------------------------------------- |
| API client          | A bearer token from the identity provider.     | [Tokens](tokens.md#token-lifetime)                                  |
| Browser and console | The console manages the user session.          | [Application](console.md#sign-in)                                   |
| Console and API     | The console uses the access token of the user. | [Authorization flow](internals/serving.md#authorization-flow)       |
| Internal services   | Service credentials identify each workload.    | [Roles and grants](internals/database.md#database-roles-and-grants) |

## Authorization

The database controls access. The token identifies the caller and its scope, while the access policy determines which rows the caller can read.

| Decision        | Boundary                                            | Details                                                                |
| --------------- | --------------------------------------------------- | ---------------------------------------------------------------------- |
| Role and scope  | PostgREST and PostgreSQL apply the token claims.    | [Permissions](roles.md#permissions)                                    |
| Row access      | The read backend applies the authorized row policy. | [Row authorization](internals/serving.md#schema-and-row-authorization) |
| Console actions | Database functions check the action and its scope.  | [Run control](console.md#runs-and-schedules)                           |
| Notebook files  | The console issues scoped, signed file links.       | [Query tab](console.md#query-and-notebooks)                            |

## Serving layer

The serving layer answers API reads. It checks the token, uses the cache and returns only the rows that the access policy allows.

### Parts

| Part                       | Responsibility                                                |
| -------------------------- | ------------------------------------------------------------- |
| Istio gateway              | Checks the token before forwarding API requests.              |
| Proxy                      | Uses the cache and forwards requests to PostgREST.            |
| Redis                      | Stores cached answers.                                        |
| PostgREST                  | Converts API requests into SQL under the user role.           |
| PgDog                      | Pools connections and routes database transactions.           |
| PostgreSQL and its plugins | Enforce access and query DuckLake catalogs and Parquet files. |

### Request path

A cache miss reaches PostgreSQL through PostgREST and PgDog. PostgreSQL applies authorization, reads the data and completes the query.

```mermaid
{{#include diagrams/api-read-flow.mmd}}
```

PostgreSQL readers use their local DuckLake catalog and shared Parquet files. Replication brings new catalog snapshots to standby readers.

See [Using the API](using.md) for queries and counts, [Topology](internals/topology.md) for routing, and [Authorization flow](internals/serving.md#authorization-flow).

## Sync layer

The sync layer copies source tables into DuckLake and publishes them for the serving layer. DBOS coordinates the work and stores workflow progress in PostgreSQL.

### Work distribution

A run distributes extraction across parallel dump tasks and waits for their results. Publishers then run in parallel across schemas, with one writer per schema.

```mermaid
{{#include diagrams/sync-phases.mmd}}
```

Each publisher shares its schema writer with maintenance. After all publishers finish, the run removes scratch files and advances cache generations.

### Publication

Dump tasks read the source and write temporary scratch files. Publishers read these files, write DuckLake data files and commit catalog references.

The writer creates data files before committing their catalog references, then records table progress. The standbys replicate the catalog and read the data files from object storage. Maintenance compacts files and expires old snapshots.

The [publish step](sync.md#5-publish) shows the flow, and the [publication sequence](internals/sync.md#schema-publication) shows the detail.

[Sync](sync.md) describes configuration, workflows and recovery. [DuckLake storage](internals/database.md#ducklake-storage) describes the catalog and file layout.

## Console layer

The console lets people manage configuration, access grants and sync runs. Its server calls PostgREST with the user token, and the database checks permissions.

### Parts

| Part                     | Responsibility                                              |
| ------------------------ | ----------------------------------------------------------- |
| Console server           | Manages sessions and sends user actions to the API.         |
| Notebook site            | Queries data in the browser through signed file links.      |
| Identity provider        | Signs people in and issues tokens.                          |
| PostgREST and PostgreSQL | Serve configuration and workflow state, and enforce access. |
| Sync workers             | Execute the work that console actions request.              |

### Requests

The browser talks to the console server. The server reads or changes state through PostgREST under the identity of the user.

```mermaid
{{#include diagrams/console-request-sequence.mmd}}
```

### Run control

The database authorizes run and schedule actions before queuing work. Sync workers execute those actions through DBOS.

```mermaid
{{#include diagrams/run-control-sequence.mmd}}
```

See [Console](console.md) for the pages, [Application](console.md#sign-in) for sessions and [Run control](console.md#runs-and-schedules) for actions.
