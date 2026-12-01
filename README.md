# Data Proxy

Data Proxy synchronises source tables into DuckLake Parquet files and serves them through PostgreSQL, pg_duckdb and a PostgREST REST API. Row-level security uses an access policy table and JWT identity claims.

BigQuery is the only source adapter today. The source owns the original application rows. PostgreSQL stores authoritative configuration, access grants, audit history, DuckLake catalogs and workflow state. A source sync cannot rebuild all this state. Sync and replication can delay when source changes reach API readers. See [Backups](docs/operations/backups.md) before an upgrade or recovery.

## Documentation

The documentation is a book of linked Markdown files in `docs/`. Read the [latest publication](https://prefeitura-rio.github.io/data-proxy/latest/) or download its [LLM bundle](https://prefeitura-rio.github.io/data-proxy/latest/llms.txt). Each chart release also publishes a version folder, such as `v2.0.0/`. The latest publication can be an older release when you publish that release again.

- [Architecture](docs/architecture/index.md) — components, DuckLake pieces and the serving, sync and console layers.
- [Sync](docs/sync.md) — sync options, table strategies, partition batches and DuckLake sort keys.
- [Using the API](docs/using.md) — PostgREST profiles, queries and response headers.
- [Proxy](docs/proxy/index.md) — routing headers and identity-aware caching.
- [Database Schema](docs/database.md) — PostgreSQL roles, tables, policies and S3 access.
- [Notebooks](docs/notebooks.md) — the notebook site of the query tab.
- [SQL Templates](docs/sql.md) — how the SQL templates are named, written and rendered.
- [Security](docs/security/index.md) — JWT claims, permissions, authorization, tokens and the identity provider.
- [Console](docs/console/index.md) — the admin web app and its database views.
- [Development](docs/dev/index.md) — local setup, devenv, checks, tests and CI.
- [Operations](docs/operations/index.md) — Helm chart, topology, settings, scaling, metrics and backups.

### Browse the book

The pages link to each other with relative Markdown links. Run `devenv --profile docs up docs` to read them in a browser, in the dark theme or the light ones. The [documentation guidelines](STYLEGUIDE.md#documentation) explain how to write useful pages.

## License

This project is licensed under the Apache License 2.0. See [LICENSE](LICENSE) for the full text.
