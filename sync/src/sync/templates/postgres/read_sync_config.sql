{#
{
  "kind": "template",
  "description": "Read the sync configuration that the console tables describe.",
  "inputs": {}
}
#}
SELECT config.config()::text;
