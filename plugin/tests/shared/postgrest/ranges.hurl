# Range and count boundaries use a stable four-row subset.

GET http://{{host}}/{{native}}?select=id&id=gte.1&id=lte.4&order=id&limit=3
Authorization: Bearer {{token_all}}
Range: 0-1
Range-Unit: items

HTTP 200
[Captures]
reference: body
[Asserts]
header "Content-Range" == "0-1/*"
jsonpath "$" count == 2

GET http://{{host}}/{{foreign}}?select=id&id=gte.1&id=lte.4&order=id&limit=3
Authorization: Bearer {{token_all}}
Range: 0-1
Range-Unit: items

HTTP 200
[Asserts]
body == {{reference}}
header "Content-Range" == "0-1/*"
jsonpath "$" count == 2

GET http://{{host}}/{{native}}?select=id&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}
Range: 2-
Range-Unit: items
Prefer: count=exact

HTTP 206
[Captures]
reference: body
[Asserts]
header "Content-Range" == "2-3/4"
jsonpath "$" count == 2

GET http://{{host}}/{{foreign}}?select=id&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}
Range: 2-
Range-Unit: items
Prefer: count=exact

HTTP 206
[Asserts]
body == {{reference}}
header "Content-Range" == "2-3/4"
jsonpath "$" count == 2

GET http://{{host}}/{{native}}?select=id&id=gte.1&id=lte.4&order=id&offset=-1
Authorization: Bearer {{token_all}}
Prefer: count=exact

HTTP 200
[Captures]
reference: body
[Asserts]
header "Content-Range" == "0-3/4"
jsonpath "$" count == 4

GET http://{{host}}/{{foreign}}?select=id&id=gte.1&id=lte.4&order=id&offset=-1
Authorization: Bearer {{token_all}}
Prefer: count=exact

HTTP 200
[Asserts]
body == {{reference}}
header "Content-Range" == "0-3/4"
jsonpath "$" count == 4

GET http://{{host}}/{{native}}?select=id&id=eq.0
Authorization: Bearer {{token_all}}
Prefer: count=exact

HTTP 200
[Captures]
reference: body
[Asserts]
header "Content-Range" == "*/0"
jsonpath "$" count == 0

GET http://{{host}}/{{foreign}}?select=id&id=eq.0
Authorization: Bearer {{token_all}}
Prefer: count=exact

HTTP 200
[Asserts]
body == {{reference}}
header "Content-Range" == "*/0"
jsonpath "$" count == 0

GET http://{{host}}/{{native}}?select=id&id=gte.1&id=lte.4&order=id&offset=5
Authorization: Bearer {{token_all}}
Prefer: count=exact

HTTP 416
[Captures]
reference: body
[Asserts]
header "Content-Range" == "*/4"
jsonpath "$.code" == "PGRST103"

GET http://{{host}}/{{foreign}}?select=id&id=gte.1&id=lte.4&order=id&offset=5
Authorization: Bearer {{token_all}}
Prefer: count=exact

HTTP 416
[Asserts]
body == {{reference}}
header "Content-Range" == "*/4"
jsonpath "$.code" == "PGRST103"

GET http://{{host}}/{{native}}?select=id&limit=-1
Authorization: Bearer {{token_all}}

HTTP 416
[Captures]
reference: body
[Asserts]
jsonpath "$.code" == "PGRST103"

GET http://{{host}}/{{foreign}}?select=id&limit=-1
Authorization: Bearer {{token_all}}

HTTP 416
[Asserts]
body == {{reference}}
jsonpath "$.code" == "PGRST103"

GET http://{{host}}/{{native}}?select=id&id=gte.1&id=lte.4&limit=0
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body
[Asserts]
header "Content-Range" == "*/*"
jsonpath "$" count == 0

GET http://{{host}}/{{foreign}}?select=id&id=gte.1&id=lte.4&limit=0
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}
header "Content-Range" == "*/*"
jsonpath "$" count == 0

GET http://{{host}}/{{foreign}}?select=id&limit=1
Authorization: Bearer {{token_all}}
Prefer: count=planned

HTTP 206
[Asserts]
header "Content-Range" == "0-0/1000"
header "Preference-Applied" == "count=planned"

# The response cap and exact total describe different quantities.
GET http://{{host}}/fixture_many_native?select=id&order=id
Authorization: Bearer {{token_all}}
Prefer: count=exact

HTTP 206
[Captures]
reference: body
[Asserts]
header "Content-Range" == "0-999/1100"
jsonpath "$" count == 1000

GET http://{{host}}/fixture_many?select=id&order=id
Authorization: Bearer {{token_all}}
Prefer: count=exact

HTTP 206
[Asserts]
header "Content-Range" == "0-999/1100"
jsonpath "$" count == 1000
body == {{reference}}
