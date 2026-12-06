# Roles

`rbac.toml` defines five roles, and each inherits the permissions of the roles that it lists. The identity provider and the database use the same names. A token has one role.

```mermaid
%% Role inheritance
flowchart TD
  dp_api["<b>dp_api</b><br/>read_api"]
  dp_policy["<b>dp_policy</b><br/>read_config<br/>read_policy<br/>create_policy<br/>edit_policy<br/>delete_policy"]
  dp_console["<b>dp_console</b><br/>read_sync, start_sync, control_sync<br/>read_config, create_config<br/>edit_config, delete_config, import_config"]
  dp_admin["<b>dp_admin</b><br/>grant_all<br/>read_files<br/>read_ducklake"]
  dp_operator["<b>dp_operator</b><br/>reach_projects"]
  dp_api -->|"inherited by"| dp_console
  dp_console -->|"inherited by"| dp_admin
  dp_policy -->|"inherited by"| dp_admin
  dp_admin -->|"inherited by"| dp_operator
```

The configuration below defines the permissions, roles and inheritance. mdBook includes it directly from `rbac.toml`.

```toml
#:schema ./rbac.schema.json
[permissions.api]
description = "The synced data, read through the API"
read = "Read it"

[permissions.ducklake]
description = "The DuckLake catalog. No token changes it: data changes through the configuration and a sync run"
read = "Read its snapshots and the changes between them"

[permissions.files]
description = "The raw data files of a table"
read = "Read them"

[permissions.sync]
description = "Sync runs"
read = "Runs, tasks, steps, logs, errors and the overview"
start = "Start a run"
control = "Cancel, resume or run again a run, and pause, resume or change the cron of a schedule"

[permissions.config]
description = "The sync configuration"
read = "Read it"
create = "Add a schema, a table or a row rule"
edit = "Change it"
delete = "Delete from it"
import = "Import a whole document"

[permissions.policy]
description = "The access policy of a schema"
read = "Read it"
create = "Add a rule"
edit = "Change it"
delete = "Delete a rule"

[permissions.all]
description = "Every schema inside the token project"
grant = "Reach every schema of that project"

[permissions.projects]
description = "The projects of the system"
reach = "Reach every project with the project * in the token"

[[roles]]
name = "dp_api"
description = "Clients that read the synced data"
permissions = ["read_api"]

[[roles]]
name = "dp_policy"
description = "APIs that register their own access policies, and read the configuration of their schemas"
permissions = [
  "read_config",
  "read_policy",
  "create_policy",
  "edit_policy",
  "delete_policy",
]

[[roles]]
name = "dp_console"
description = "People who run a project: its runs, its errors and its sync configuration"
inherits = ["dp_api"]
permissions = [
  "read_sync",
  "start_sync",
  "control_sync",
  "read_config",
  "create_config",
  "edit_config",
  "delete_config",
  "import_config",
]

[[roles]]
name = "dp_admin"
description = "Operators of a project: every schema inside the token project, the files and the catalog"
inherits = ["dp_console", "dp_policy"]
permissions = ["grant_all", "read_files", "read_ducklake"]

[[roles]]
name = "dp_operator"
description = "Operators of the whole system: every project, with the project * in the token"
inherits = ["dp_admin"]
permissions = ["reach_projects"]
```

`dp_policy` manages access policies and reads configuration within its claimed scopes. `dp_console` reads data, controls sync runs and schedules, and edits or imports configuration within its claimed scopes.

`dp_admin` inherits both roles and adds `grant_all`, `read_files` and `read_ducklake`. `grant_all` reaches every schema inside the token project, never another project. It does not bypass row authorization. Wildcard schema claims or matching wildcard grants can allow every row.

`dp_operator` inherits `dp_admin` and adds `reach_projects`. A token with this role can carry the project `*`, and then it reaches every project. A token of any other role that carries `*` gets a 403 from the database. A `dp_operator` token with a project name stays inside that project. Give this role only to the people who run the whole system.

A user has one role. Use `dp_admin` only when the user needs its unrestricted scope inside one project, and `dp_operator` when the user needs every project.

## How the rules are tested

The Python tests in `sync/tests/database/postgres/test_roles.py` run the `load_rbac` template on the real test server with the real `rbac.toml`.

They compare `rbac.can()` for every role and permission with a reference that the test computes itself. Hypothesis tests do the same for random rules files and random names. The end-to-end suite in `k6/scenarios/` tests the console with real tokens (`console.js` and `roles.js`) on the k3d cluster. It doesn't run in CI, because it needs the cluster. Run it before you merge a change to a permission, a role, an access policy, a view or the console schema (`devenv shell -- nu scripts/cluster.nu k6 e2e`).
