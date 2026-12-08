{# Drop the metadata schema of a removed schema in the catalog database. #}
DROP SCHEMA IF EXISTS {{ schema }} CASCADE
