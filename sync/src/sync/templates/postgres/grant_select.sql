{# Grant SELECT on one schema object (table or view) to the application role. #}
GRANT SELECT ON {{ schema }}.{{ relation }} TO {{ user_role }}
