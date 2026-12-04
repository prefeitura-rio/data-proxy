# Required JWT claims

Each authenticated token belongs to exactly one project. A normal reader token has this shape:

```json
{
  "role": "dp_api",
  "project": "default",
  "schemas": ["test"],
  "preferred_username": "test_user_1"
}
```

`project` is one non-empty project name, never an array or wildcard. `schemas` is an array of short schema names within that project. The request path is `/default/test/<table>`.

The project selects the namespace. It does not grant access to every schema. Ordinary readers with an empty schema array reach no schema. `dp_admin` retains its `grant_all` reach across schemas inside the token project, never another project.

The `role` claim names one configured role. It supplies permissions, not cross-project access. Row policies still apply. The schema entry `test:*` lifts row filters for `test`, and `*` lifts them for every schema inside the token project. Use these wildcards only for intended unrestricted row access.

A `projects` claim, text-valued `schemas` and qualified entries such as `default.test` are invalid. Do not derive a missing project from the URL or silently use `default`.

The identity provider must control project assignment. Use a fixed client mapper or an administrator-controlled attribute, not an editable user field or request parameter.

Configure the identity claim per schema. If a schema uses `sub` instead of `preferred_username`, access-policy subjects must match `sub`.

## Scope of the claims

Physical schemas are `project__schema`. Policy scopes are `project.schema` or `project.schema.table`. Configuration documents contain a plural `projects` object. The JWT project claim is singular.

Anonymous health checks and the explicit proxy-configuration projection need no project claim. They do not grant anonymous data access.
