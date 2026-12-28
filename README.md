# Data Proxy

Data Proxy synchronises source tables into DuckLake Parquet files and serves them through PostgreSQL, pg_duckdb and a PostgREST REST API. Row-level security uses an access policy table and JWT identity claims.

Named connections select source adapters and can use separate identities. BigQuery is the only implemented source adapter.

The source owns the original application rows. PostgreSQL stores authoritative configuration, access grants, audit history, DuckLake catalogs and workflow state. A source sync cannot rebuild all this state. Sync and replication can delay when source changes reach API readers. See [Backups](docs/internals/backups.md) before an upgrade or recovery.

## Documentation

The documentation is a book of linked Markdown files in `docs/`. Read the [latest publication](https://prefeitura-rio.github.io/data-proxy/latest/) or download its [LLM bundle](https://prefeitura-rio.github.io/data-proxy/latest/llms.txt). Each chart release also publishes a version folder, such as `v2.0.0/`. Tagged publications use separate version folders and do not replace the `latest` folder.

- [Architecture](docs/architecture.md) — the serving, sync and console layers, their responsibilities and shared state.
- [Sync](docs/sync.md) — the sync process, its steps, queues and recovery.
- [Using the API](docs/using.md) — PostgREST profiles, queries and response headers.
- [API examples](docs/examples.md) — Bash requests for readers.
- [Security](docs/security.md) — JWT claims, permissions, authorization, tokens and the identity provider.
- [Console](docs/console.md) — configuration, access grants, sync runs, schedules and browser notebooks.
- [Internals](docs/internals/index.md) — architecture references, implementation and deployment detail.
- [Development](docs/internals/development.md) — local setup, checks, documentation and contribution.
- [Kubernetes](docs/k8s.md) — installation, ingress, scaling, security, monitoring and backups.

### Browse the book

The pages link to each other with relative Markdown links. Run `devenv --profile docs up docs` to read them in a browser, in the dark theme or the light ones. The [documentation guidelines](STYLEGUIDE.md#documentation) explain how to write useful pages.

## License

This project uses the Apache License 2.0. See [LICENSE](LICENSE) for the full text.
