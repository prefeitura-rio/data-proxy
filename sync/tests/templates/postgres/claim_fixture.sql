{#
{
  "kind": "template",
  "description": "Add one schema, s, with the claim cpf, and one table of it, p.d.t, to the configuration tables."
}
#}
INSERT INTO config.schemas (project, short_name, claim) VALUES ('default', 's', 'cpf');
INSERT INTO config.tables (name, schema) VALUES ('p.d.t', 'default__s');
