# Compare the same HTTP operation on native and foreign relations.

# reads case 1: select=*
GET http://{{host}}/{{native}}?select=*&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=*&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# reads case 2: select=id,name&order=id.desc
GET http://{{host}}/{{native}}?select=id,name&order=id.desc
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,name&order=id.desc
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# reads case 3: select=id,flag,amount&flag=is.true
GET http://{{host}}/{{native}}?select=id,flag,amount&flag=is.true&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,flag,amount&flag=is.true&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# reads case 4: select=name,id,stamp&id=lt.4
GET http://{{host}}/{{native}}?select=name,id,stamp&id=lt.4&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=name,id,stamp&id=lt.4&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# reads case 5: select=id,text:payload->>text
GET http://{{host}}/{{native}}?select=id,text:payload->>text&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,text:payload->>text&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# reads case 6: select=id,payload->items
GET http://{{host}}/{{native}}?select=id,payload->items&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,payload->items&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# reads case 7: select=id,name&id=in.(1,2,3,4)
GET http://{{host}}/{{native}}?select=id,name&id=in.(1,2,3,4)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,name&id=in.(1,2,3,4)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# reads case 8: select=id&limit=0
GET http://{{host}}/{{native}}?select=id&limit=0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id&limit=0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# reads case 9: select=id&name=like.*a*
GET http://{{host}}/{{native}}?select=id&name=like.*a*&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id&name=like.*a*&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# reads case 10: select=id&name=ilike.*A*
GET http://{{host}}/{{native}}?select=id&name=ilike.*A*&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id&name=ilike.*A*&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# reads case 11: select=id&name=not.like.*x*
GET http://{{host}}/{{native}}?select=id&name=not.like.*x*&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id&name=not.like.*x*&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# reads case 12: select=id&payload=is.null
GET http://{{host}}/{{native}}?select=id&payload=is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id&payload=is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# reads case 13: select=id&payload=not.is.null
GET http://{{host}}/{{native}}?select=id&payload=not.is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id&payload=not.is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# reads case 14: select=id&stamp=is.null
GET http://{{host}}/{{native}}?select=id&stamp=is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id&stamp=is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# reads case 15: select=id&amount=not.is.null
GET http://{{host}}/{{native}}?select=id&amount=not.is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id&amount=not.is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}
