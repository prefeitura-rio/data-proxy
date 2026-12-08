{# Wait until every streaming standby replayed what the primary has written. #}
SELECT {{ schema }}.wait_for_standbys();
