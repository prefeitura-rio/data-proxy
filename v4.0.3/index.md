# Data Proxy

Data Proxy copies source tables into DuckLake Parquet files and serves them through PostgreSQL as a REST API. Each caller reads only the rows that its token and the access policy allow.

PostgreSQL also stores authoritative configuration, access grants, audit history, catalogs and workflow state. A source sync cannot rebuild all this state. See [Backups](operations/backups.md).

This book explains the system, its API and its operation. The [Glossary](glossary.md) defines the terms.

```mermaid
%% System context
flowchart LR
  apps["API clients<br/>apps and scripts"]
  people["People<br/>in a browser"]
  idp["Identity provider<br/>Keycloak"]
  subgraph dp["Data Proxy"]
    api["API<br/>proxy and PostgREST"]
    console["Console<br/>web app and notebooks"]
    sync["Sync service"]
    store["Data<br/>PostgreSQL and DuckLake"]
  end
  source["Source<br/>BigQuery"]
  apps -->|"(1) get a token"| idp
  apps -->|"(2) query with the token"| api
  people -->|"sign in"| console
  people -->|"sign in"| idp
  api -->|"read the rows<br/>that the token allows"| store
  console -->|"views and actions"| api
  console -->|"start and control runs"| sync
  sync -->|"copy tables"| source
  sync -->|"write and publish"| store
```

## Documentation downloads

Each docs release includes an [LLM bundle](./llms.txt) with all chapters as Markdown. This download belongs to the version of the site that you read. Only the complete bundle includes this download.

## Find your page

| I want to | Read |
| --- | --- |
| Query the data | [Using the API](using.md) |
| Understand the parts and how they fit | [Architecture](architecture/index.md) |
| Add or change a synced table | [Sync](./sync.md) and the [Console](console/index.md) |
| Decide who can read what | [Security](security/index.md) |
| Install, scale or back up the system | [Operations](operations/index.md) |
| Change the code | [Development](dev/index.md) and the [repository style guide](https://github.com/prefeitura-rio/data-proxy/blob/main/STYLEGUIDE.md) |
| Look up a word or a tool | [Glossary](glossary.md) |
