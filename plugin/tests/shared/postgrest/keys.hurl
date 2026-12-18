# Compare the same HTTP operation on native and foreign relations.

# keys case 1: id=in.(1,2,3)
GET http://{{host}}/{{native}}?id=in.(1,2,3)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=in.(1,2,3)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# keys case 2: id=not.in.(1,2,3)
GET http://{{host}}/{{native}}?id=not.in.(1,2,3)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=not.in.(1,2,3)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# keys case 3: id=in.(0,1)
GET http://{{host}}/{{native}}?id=in.(0,1)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=in.(0,1)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# keys case 4: id=not.in.(0,1)
GET http://{{host}}/{{native}}?id=not.in.(0,1)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=not.in.(0,1)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# keys case 5: id=in.(-9223372036854775808,9223372036854775807)
GET http://{{host}}/{{native}}?id=in.(-9223372036854775808,9223372036854775807)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=in.(-9223372036854775808,9223372036854775807)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# keys case 6: id=not.in.(-9223372036854775808,9223372036854775807)
GET http://{{host}}/{{native}}?id=not.in.(-9223372036854775808,9223372036854775807)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=not.in.(-9223372036854775808,9223372036854775807)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# keys case 7: id=in.(null,1)
GET http://{{host}}/{{native}}?id=in.(null,1)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 400
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=in.(null,1)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 400
[Asserts]
body == {{reference}}

# keys case 8: id=not.in.(null,1)
GET http://{{host}}/{{native}}?id=not.in.(null,1)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 400
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=not.in.(null,1)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 400
[Asserts]
body == {{reference}}

# keys case 9: id=in.()
GET http://{{host}}/{{native}}?id=in.()&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=in.()&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# keys case 10: id=not.in.()
GET http://{{host}}/{{native}}?id=not.in.()&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=not.in.()&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}
