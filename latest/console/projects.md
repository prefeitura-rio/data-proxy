# Projects

A project groups schemas under one name. Each console session belongs to the token's single project. The Config tab shows that project, including when it has no schemas. The project `default` always exists, and no token deletes it.

## Add a project and a schema

- Obtain a token bound to the intended project, with the required configuration permissions.
- If that project does not exist, the creation form shows its fixed name. It cannot create another project.
- Add a schema with a short name. The database builds the physical name `<project>__<short_name>`, also in `default`.
- A schema cannot change its project or short name. Delete it and create it again.
- Delete a project only when it has no schema. Use another project-bound token to administer a different project.

## Choose a project

The header shows the project that the page works in. A token that has one project sees it as a fixed label. A `dp_operator` token has the project `*`, and the header then shows a menu of every project that the operator can read. The first project is the default. The choice is in the address as `?project=crm`, so a link keeps it.

Every tab shows only the chosen project. Schemas appear by their short name, for example `dashboard_crm_whatsapp`. The Queues list stays global, because the queues belong to the system. The menu only narrows the view, and the database still decides what a token can read and change.

## Who reads what

The `project` claim selects one namespace. The `schemas` array grants short schema names inside it. `grant_all` reaches every schema inside the bound project, but never another project. Row grants still apply unless an explicit schema wildcard lifts them.

The [claims page](../security/claims.md) defines the token format. The `catalog` view lists schema and table paths that the caller can reach. A new schema needs a matching schema entry, a wildcard or project-bound administrative reach.
