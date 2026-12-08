{# Report whether a function signature exists. #}
SELECT to_regprocedure(%(signature)s) IS NOT NULL
