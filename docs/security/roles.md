# Roles

`rbac.json` defines five roles, and each inherits the permissions of the roles that it lists. The identity provider and the database use the same names. A token has one role.

```mermaid
{{#include ../diagrams/role-inheritance.mmd}}
```

The configuration below defines the permissions, roles and inheritance. mdBook includes it directly from `migrations/rbac.json`. A migration applies the file. To change a role, edit the file and add a migration that calls `rbac.apply` again, because Goose runs each file once.

```json
{{#include ../../migrations/rbac.json}}
```

`dp_policy` manages access policies and reads configuration within its claimed scopes. `dp_console` reads data, controls sync runs and schedules, and edits or imports configuration within its claimed scopes.

`dp_admin` inherits both roles and adds `grant_all`, `read_files` and `read_ducklake`. `grant_all` reaches every schema inside the token project, never another project. It does not bypass row authorization. Wildcard schema claims or matching wildcard grants can allow every row.

`dp_platform` inherits `dp_admin` and adds `reach_projects`. A token with this role can carry the project `*`, and then it reaches every project. A token of any other role that carries `*` gets a 403 from the database. A `dp_platform` token with a project name stays inside that project. Give this role only to the people who run the whole system.

A user has one role. Use `dp_admin` only when the user needs its unrestricted scope inside one project, and `dp_platform` when the user needs every project.

## How the rules are tested

The Python tests in `sync/tests/database/postgres/test_roles.py` call `rbac.apply()` on the real test server with the real `rbac.json`.

They compare `rbac.can()` for every role and permission with a reference that the test computes itself. Hypothesis tests do the same for random rules files and random names. The end-to-end suite in `k6/scenarios/` tests the console with real tokens (`console.js` and `roles.js`) on the k3d cluster. It doesn't run in CI, because it needs the cluster. Run it before you merge a change to a permission, a role, an access policy, a view or the console schema (`devenv shell -- nu scripts/cluster.nu k6 e2e`).
