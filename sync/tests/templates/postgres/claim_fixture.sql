{# Add the schema s with the claim cpf and its table p.d.t to the configuration. #}
INSERT INTO config.schemas (project, short_name, claim) VALUES ('default', 's', 'cpf');
INSERT INTO config.tables (name, schema) VALUES ('p.d.t', 'default__s');
