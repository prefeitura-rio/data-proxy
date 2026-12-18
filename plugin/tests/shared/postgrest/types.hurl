# Compare the same HTTP operation on native and foreign relations.

# types case 1: select=id::text,amount::text,stamp::text
GET http://{{host}}/{{native}}?select=id::text,amount::text,stamp::text&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id::text,amount::text,stamp::text&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# types case 2: select=id,payload::text
GET http://{{host}}/{{native}}?select=id,payload::text&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,payload::text&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# types case 3: select=id,flag::text
GET http://{{host}}/{{native}}?select=id,flag::text&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,flag::text&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# types case 4: select=id,amount::numeric
GET http://{{host}}/{{native}}?select=id,amount::numeric&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,amount::numeric&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# types case 5: select=id,amount::float8
GET http://{{host}}/{{native}}?select=id,amount::float8&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,amount::float8&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# types case 6: select=id,name::text
GET http://{{host}}/{{native}}?select=id,name::text&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,name::text&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# types case 7: select=id,stamp::date
GET http://{{host}}/{{native}}?select=id,stamp::date&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,stamp::date&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# types case 8: select=id,items:payload->items
GET http://{{host}}/{{native}}?select=id,items:payload->items&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,items:payload->items&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# types case 9: select=id,text:payload->>text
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

# types case 10: select=id&payload=cs.{"items":[1]}
GET http://{{host}}/{{native}}?select=id&payload=cs.{"items":[1]}&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id&payload=cs.{"items":[1]}&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# types case 11: select=id&payload=cd.{"items":[1,null],"text":"á"}
GET http://{{host}}/{{native}}?select=id&payload=cd.{"items":[1,null],"text":"á"}&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id&payload=cd.{"items":[1,null],"text":"á"}&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# types case 12: select=id&payload=eq.null
GET http://{{host}}/{{native}}?select=id&payload=eq.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id&payload=eq.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}
