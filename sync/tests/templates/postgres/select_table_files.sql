{# List the data files of one table through the generated file function of a schema. #}
SELECT path, size_bytes, delete_file FROM {{ schema }}.files(%(table_name)s);
