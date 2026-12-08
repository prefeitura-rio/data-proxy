{# List the wrappers of one schema with their arguments, owner rights and callers. #}
SELECT
    p.proname,
    coalesce(p.proargnames, ARRAY[]::text[]) AS argument_names,
    p.prosecdef AS runs_as_owner,
    coalesce(p.proconfig::text LIKE '%%search_path=%%', false) AS fixed_search_path,
    ARRAY[
        has_function_privilege('public', p.oid, 'EXECUTE'),
        has_function_privilege('dp_api', p.oid, 'EXECUTE')
    ] AS who_can_call
FROM pg_proc AS p
WHERE p.pronamespace = %(schema_name)s::regnamespace
  AND p.proname IN ('agg', 'hll', 'changes')
ORDER BY p.proname
