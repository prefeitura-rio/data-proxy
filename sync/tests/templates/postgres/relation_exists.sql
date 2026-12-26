{# Report whether a relation exists. #}
SELECT to_regclass(%(relation)s) IS NOT NULL
