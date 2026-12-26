# HEAD reports the same exact count without returning a body.
HEAD http://{{host}}/{{native}}?select=id&id=lte.4
Authorization: Bearer {{token_all}}
Prefer: count=exact

HTTP 200
[Captures]
reference_range: header "Content-Range"

HEAD http://{{host}}/{{foreign}}?select=id&id=lte.4
Authorization: Bearer {{token_all}}
Prefer: count=exact

HTTP 200
[Asserts]
header "Content-Range" == {{reference_range}}
body == ""

# CSV retains native NULLs, precision and Unicode.
GET http://{{host}}/{{native}}?select=id,name,amount,stamp&id=in.(1,2,3,4)&order=id
Authorization: Bearer {{token_all}}
Accept: text/csv

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,name,amount,stamp&id=in.(1,2,3,4)&order=id
Authorization: Bearer {{token_all}}
Accept: text/csv

HTTP 200
[Asserts]
body == {{reference}}

# Strict preference handling rejects unknown preferences.
GET http://{{host}}/{{foreign}}?limit=1
Authorization: Bearer {{token_all}}
Prefer: handling=strict,unknown-preference=true

HTTP 400
[Asserts]
jsonpath "$.code" == "PGRST122"

# Accept-Profile and Content-Profile select the requested exposed schema.
GET http://{{host}}/rpc/fixture_marker
Authorization: Bearer {{token_all}}
Accept-Profile: {{schema}}

HTTP 200
[Asserts]
jsonpath "$" == 1

GET http://{{host}}/rpc/fixture_marker
Authorization: Bearer {{token_all}}
Accept-Profile: http_alternate

HTTP 200
[Asserts]
jsonpath "$" == 2

POST http://{{host}}/rpc/fixture_marker
Authorization: Bearer {{token_all}}
Content-Profile: http_alternate
Content-Type: application/json
{}

HTTP 200
[Asserts]
jsonpath "$" == 2

GET http://{{host}}/{{foreign}}
Authorization: Bearer {{token_all}}
Accept-Profile: missing_schema

HTTP 406
[Asserts]
jsonpath "$.code" == "PGRST106"

# Lenient handling ignores unknown preferences without pretending to apply them.
GET http://{{host}}/{{foreign}}?select=id&id=eq.1
Authorization: Bearer {{token_all}}
Prefer: handling=lenient,unknown=true,count=exact

HTTP 200
[Asserts]
header "Preference-Applied" == "count=exact, handling=lenient"
header "Location" not exists
header "Content-Type" == "application/json; charset=utf-8"
jsonpath "$" count == 1

GET http://{{host}}/{{foreign}}?select=id&id=eq.1
Authorization: Bearer {{token_all}}
Prefer: handling=strict
Prefer: unknown=true

HTTP 400
[Asserts]
jsonpath "$.code" == "PGRST122"
header "Preference-Applied" not exists

GET http://{{host}}/{{foreign}}?select=id&id=eq.1
Authorization: Bearer {{token_all}}
Prefer: count=exact
Prefer: count=exact

HTTP 200
[Asserts]
header "Preference-Applied" == "count=exact"
header "Content-Range" == "0-0/1"

# Stable plan invariants, not native-table cost estimates.
GET http://{{host}}/{{foreign}}?select=id&id=gte.1&order=id.desc
Authorization: Bearer {{token_all}}
Accept: application/vnd.pgrst.plan+json;options=verbose

HTTP 200
[Asserts]
body contains "Foreign Scan"
body contains "Sort"
body not contains "pg_data_proxy request"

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
jsonpath "$.paths['/{{foreign}}'].get.parameters[?(@['$ref'] == '#/parameters/rowFilter.{{foreign}}.id')]" exists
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

# Transaction preferences on reads do not imply writable foreign tables.

GET http://{{host}}/{{foreign}}?select=id&id=eq.1
Authorization: Bearer {{token_all}}
Prefer: tx=rollback

HTTP 200
[Asserts]
header "Preference-Applied" not exists
jsonpath "$[0].id" == 1

HEAD http://{{host}}/{{foreign}}?select=id&id=eq.1
Authorization: Bearer {{token_all}}
Prefer: tx=rollback

HTTP 200
[Asserts]
header "Preference-Applied" not exists
body == ""
