# Exact counts retain the same Content-Range and rows.
GET http://{{host}}/{{native}}?select=id&order=id&limit=1
Authorization: Bearer {{token_all}}
Prefer: count=exact

HTTP 206
[Captures]
reference: body
reference_range: header "Content-Range"

GET http://{{host}}/{{foreign}}?select=id&order=id&limit=1
Authorization: Bearer {{token_all}}
Prefer: count=exact

HTTP 206
[Asserts]
body == {{reference}}
header "Content-Range" == {{reference_range}}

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

# Estimated counts preserve the selected page. Estimates need not equal actual counts.
GET http://{{host}}/{{native}}?select=id&order=id&limit=1
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id&order=id&limit=1
Authorization: Bearer {{token_all}}
Prefer: count=estimated

HTTP 206
[Asserts]
body == {{reference}}
header "Content-Range" matches "^0-0/[0-9]+$"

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
