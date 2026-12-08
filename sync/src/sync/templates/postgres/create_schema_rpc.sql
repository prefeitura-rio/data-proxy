{#
{
  "kind": "template",
  "description": "Create the wrappers agg, hll and changes in one data schema. Each wrapper calls the generic function of the routing schema with the name of the schema, so PostgREST finds it through the schema profile.",
  "inputs": {
    "schema": "SQL-safe PostgreSQL data schema identifier.",
    "schema_literal": "SQL literal of the data schema name.",
    "app_schema": "SQL-safe PostgreSQL schema that holds the generic functions.",
    "user_role": "Role that every token switches to."
  }
}
#}
{#
The argument "table" is quoted because table is a reserved word. A client names it in the query string: ?table=orders.
#}
DROP FUNCTION IF EXISTS {{ schema }}.agg(text);
DROP FUNCTION IF EXISTS {{ schema }}.hll(text, text, text, integer);

CREATE OR REPLACE FUNCTION {{ schema }}.changes(
  "table" text, "start" bigint, "end" bigint DEFAULT NULL
) RETURNS TABLE (
  change_snapshot_id bigint, change_row_id bigint, change_type text, data jsonb
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, {{ app_schema }}, pg_temp AS $$
  SELECT * FROM {{ app_schema }}.changes({{ schema_literal }}, "table", "start", "end")
$$;

REVOKE ALL ON FUNCTION
  {{ schema }}.changes(text, bigint, bigint)
FROM public;

GRANT EXECUTE ON FUNCTION
  {{ schema }}.changes(text, bigint, bigint)
TO {{ user_role }}
