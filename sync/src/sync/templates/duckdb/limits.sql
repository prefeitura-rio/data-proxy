{# Limit the memory, threads and spill folder of one DuckDB connection. #}
{#
Without a limit, a connection takes 80% of the memory of the pod and every thread of the node.
#}
SET memory_limit = {{ memory_limit }};
SET threads = {{ thread_count }};
SET temp_directory = {{ temp_directory }};
SET preserve_insertion_order = false
