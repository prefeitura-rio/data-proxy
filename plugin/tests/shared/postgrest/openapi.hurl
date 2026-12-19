# OpenAPI must describe the actual read-only foreign relation.
GET http://{{host}}/
Authorization: Bearer {{token_all}}
Accept: application/openapi+json

HTTP 200
[Asserts]
header "Content-Type" == "application/openapi+json; charset=utf-8"
jsonpath "$.paths['/{{foreign}}'].get" exists
jsonpath "$.paths['/{{foreign}}'].get.summary" == "HTTP foreign rows"
jsonpath "$.paths['/{{foreign}}'].get.description" == "Shared read-only foreign-table contract"
jsonpath "$.definitions['{{foreign}}'].required" not exists
jsonpath "$.paths['/{{foreign}}'].post" not exists
jsonpath "$.paths['/{{foreign}}'].patch" not exists
jsonpath "$.paths['/{{foreign}}'].delete" not exists
jsonpath "$.definitions['{{foreign}}'].properties.id.format" exists
jsonpath "$.definitions['{{foreign}}'].properties.amount.format" exists
jsonpath "$.definitions['{{foreign}}'].properties.flag.type" == "boolean"
jsonpath "$.paths['/fixture_private']" not exists
jsonpath "$.paths['/{{foreign}}'].get.parameters" count > 3
jsonpath "$.paths['/{{foreign}}'].get.parameters[*]['$ref']" contains "#/parameters/rowFilter.{{foreign}}.id"
jsonpath "$.paths['/fixture_view'].get.summary" == "Foreign row projection for HTTP tests"

OPTIONS http://{{host}}/{{foreign}}
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
header "Allow" contains "GET"
header "Allow" not contains "POST"
header "Allow" not contains "PATCH"
header "Allow" not contains "DELETE"
header "Allow" not contains "PUT"
