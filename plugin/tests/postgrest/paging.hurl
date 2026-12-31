# Compare the same HTTP operation on native and foreign relations.

# pages case 1: limit=0&offset=0
GET http://{{host}}/{{native}}?limit=0&offset=0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?limit=0&offset=0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# pages case 2: limit=0&offset=1
GET http://{{host}}/{{native}}?limit=0&offset=1&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 416
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?limit=0&offset=1&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 416
[Asserts]
body == {{reference}}

# pages case 3: limit=0&offset=3
GET http://{{host}}/{{native}}?limit=0&offset=3&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 416
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?limit=0&offset=3&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 416
[Asserts]
body == {{reference}}

# pages case 4: limit=0&offset=5
GET http://{{host}}/{{native}}?limit=0&offset=5&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 416
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?limit=0&offset=5&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 416
[Asserts]
body == {{reference}}

# pages case 5: limit=1&offset=0
GET http://{{host}}/{{native}}?limit=1&offset=0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?limit=1&offset=0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# pages case 6: limit=1&offset=1
GET http://{{host}}/{{native}}?limit=1&offset=1&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?limit=1&offset=1&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# pages case 7: limit=1&offset=3
GET http://{{host}}/{{native}}?limit=1&offset=3&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?limit=1&offset=3&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# pages case 8: limit=1&offset=5
GET http://{{host}}/{{native}}?limit=1&offset=5&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?limit=1&offset=5&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# pages case 9: limit=2&offset=0
GET http://{{host}}/{{native}}?limit=2&offset=0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?limit=2&offset=0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# pages case 10: limit=2&offset=1
GET http://{{host}}/{{native}}?limit=2&offset=1&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?limit=2&offset=1&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# pages case 11: limit=2&offset=3
GET http://{{host}}/{{native}}?limit=2&offset=3&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?limit=2&offset=3&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# pages case 12: limit=2&offset=5
GET http://{{host}}/{{native}}?limit=2&offset=5&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?limit=2&offset=5&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# pages case 13: limit=3&offset=0
GET http://{{host}}/{{native}}?limit=3&offset=0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?limit=3&offset=0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# pages case 14: limit=3&offset=1
GET http://{{host}}/{{native}}?limit=3&offset=1&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?limit=3&offset=1&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# pages case 15: limit=3&offset=3
GET http://{{host}}/{{native}}?limit=3&offset=3&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?limit=3&offset=3&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# pages case 16: limit=3&offset=5
GET http://{{host}}/{{native}}?limit=3&offset=5&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?limit=3&offset=5&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# pages case 17: limit=10&offset=0
GET http://{{host}}/{{native}}?limit=10&offset=0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?limit=10&offset=0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# pages case 18: limit=10&offset=1
GET http://{{host}}/{{native}}?limit=10&offset=1&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?limit=10&offset=1&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# pages case 19: limit=10&offset=3
GET http://{{host}}/{{native}}?limit=10&offset=3&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?limit=10&offset=3&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# pages case 20: limit=10&offset=5
GET http://{{host}}/{{native}}?limit=10&offset=5&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?limit=10&offset=5&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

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
