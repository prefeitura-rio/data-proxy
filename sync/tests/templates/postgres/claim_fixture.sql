{# Add the schema s with the claim cpf and its table p.d.t to the configuration. #}
SELECT config.provision_connections('{"test":{"type":"bigquery"}}');
INSERT INTO config.schemas (connection, project, short_name, claim)
VALUES ('test', 'default', 's', 'cpf');
INSERT INTO config.tables (name, schema) VALUES ('p.d.t', 'default__s');
