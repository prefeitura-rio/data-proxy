# Roles

Data Proxy defines five roles, and each inherits the permissions of its parent roles. The identity provider and the database use the same names. A token has one role.

```mermaid
{{#include diagrams/role-inheritance.mmd}}
```

`dp_policy` manages access policies and reads configuration within its claimed scopes. `dp_console` reads data, controls sync runs and schedules, and edits or imports configuration within its claimed scopes.

`dp_admin` inherits both roles and adds `grant_all`, `read_files` and `read_ducklake`. `grant_all` reaches every schema inside the token project, never another project. It does not bypass row authorization. Wildcard schema claims or matching wildcard grants can allow every row.

`dp_platform` inherits `dp_admin` and adds `reach_projects`. A token with this role can carry the project `*`, and then it reaches every project. A token of any other role that carries `*` gets a 403 from the database. A `dp_platform` token with a project name stays inside that project. Give this role only to the people who run the whole system.

A user has one role. Use `dp_admin` only when the user needs its unrestricted scope inside one project, and `dp_platform` when the user needs every project.

## Permissions

A token has one `role`, one `project` string and a `schemas` array of short names. The role supplies permissions, and the scope claims limit which objects those permissions reach.

| Permission                                      | What it opens                                                                                                                                                                                          |
| ----------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `read_sync`                                     | The views `runs`, `tasks`, `steps`, `logs`, `errors`, `queues`, `schedules`, `health`, `synced`, and `overview`.                                                                                       |
| `read_config`                                   | The `config.projects`, `config.schemas` and `config.tables` tables, `config.catalog`, `config.audit`, `config.rules()` and `config.current()`. A role with it also gets the Config tab of the console. |
| `create_config`                                 | Create projects, schemas and tables. Rule replacement also needs `delete_config`.                                                                                                                      |
| `edit_config`                                   | Update project, schema and table rows.                                                                                                                                                                 |
| `delete_config`                                 | Delete configuration rows. Rule replacement also needs `create_config`.                                                                                                                                |
| `import_config`                                 | `POST /rpc/current`. The import also inserts, updates, and deletes rows, so the role needs the other configuration permissions too.                                                                    |
| `start_sync`                                    | POST `/rpc/run` with `action: "start"`.                                                                                                                                                                |
| `control_sync`                                  | POST `/rpc/run` with cancel, resume or retry, and POST `/rpc/schedule` with set, pause or resume. Running a run again also needs `start_sync`.                                                         |
| `read_files`                                    | `api.files()`, the Parquet files for the query tab.                                                                                                                                                    |
| `read_api`                                      | The foreign tables of the data API.                                                                                                                                                                      |
| `read_ducklake`                                 | The table change-feed RPC, `changes`.                                                                                                                                                                  |
| `grant_all`                                     | Every schema inside the token project. It never grants another project or bypasses row authorization.                                                                                                  |
| `read_policy`                                   | Read `access.policies` and `access.audit`, in the scopes that the claims reach.                                                                                                                        |
| `create_policy`, `edit_policy`, `delete_policy` | Insert, update, and delete in `access.policies`, in the scopes that the claims reach.                                                                                                                  |

`POST /rpc/rules` replaces all rules of one table and requires both `create_config` and `delete_config`. It does not use `edit_config` alone.

A role that edits also needs the matching read permission. The predefined roles include it.

## Scope boundaries

Permissions never expand the project and schema scope of a token. Ordinary administrators remain inside one project.
Wildcard schema claims can remove row restrictions. Use them only for accounts that need every row.
See [token claims](tokens.md#required-jwt-claims) and [security](security.md) before assigning access.
