{#
{
  "kind": "template",
  "description": "List private scan and aggregate callbacks with compatible signatures and security properties.",
  "inputs": {
    "schema_name": "SQL literal of the private application schema.",
    "functions": "SQL literal array of expected executor names."
  }
}
#}
SELECT p.proname::text
FROM pg_proc AS p
INNER JOIN pg_namespace AS n ON p.pronamespace = n.oid
WHERE n.nspname = {{ schema_name }}
    AND p.proname = ANY({{ functions }}::text[])
    AND p.prokind = 'f' AND p.pronargs = 1
    AND p.proargtypes[0] = 'jsonb'::regtype
    AND p.prosecdef AND p.proretset AND p.provolatile = 's'
    AND (
        (LEFT(p.proname, 4) = 'agg_' AND p.prorettype = 'text[]'::regtype
            AND p.proargnames[2] = 'result')
        OR (LEFT(p.proname, 5) = 'read_'
            AND (p.prorettype <> 'record'::regtype OR p.proallargtypes IS NOT NULL))
    )
