# Data Proxy

## What it is

Data Proxy copies source tables into DuckLake Parquet files and serves them through PostgreSQL as a REST API. Each caller reads only the rows that its token and the access policy allow.

This book explains the system, its API and its operation. The [Glossary](glossary.md) defines the terms.

```mermaid
{{#include diagrams/system-context.mmd}}
```

## Find your page

| I want to                             | Read                                                                        |
| ------------------------------------- | --------------------------------------------------------------------------- |
| Decide whether Data Proxy fits        | [When Data Proxy fits](fit.md)                                              |
| Avoid surprises                       | [Behaviors to expect](behaviors.md)                                         |
| Query the data                        | [Using the API](using.md)                                                   |
| Copy a working request                | [API examples](examples.md)                                                 |
| Understand the parts and how they fit | [Architecture](architecture.md)                                             |
| Add or change a synced table          | [Sync](sync.md) and the [Console](console.md)                               |
| Decide who can read what              | [Security](security.md)                                                     |
| Install, scale or back up the system  | [Kubernetes](k8s.md)                                                        |
| Develop or inspect the implementation | [Development](internals/development.md) and [Internals](internals/index.md) |
| Find a term or tool                   | [Glossary](glossary.md)                                                     |

## Documentation

Each docs release includes an [LLM bundle](llms.txt) with all chapters as Markdown. This download belongs to the version of the site that you read.
