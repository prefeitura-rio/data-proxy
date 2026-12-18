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
