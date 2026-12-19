# computed: compare the independent native and foreign-backed relations.

GET http://{{host}}/{{native}}?select=id,fixture_computed&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,fixture_computed&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

GET http://{{host}}/{{native}}?select=id,score:fixture_computed&id=gte.1&id=lte.4&order=fixture_computed.desc
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,score:fixture_computed&id=gte.1&id=lte.4&order=fixture_computed.desc
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

GET http://{{host}}/{{native}}?select=id,score:fixture_computed&fixture_computed=gt.4&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,score:fixture_computed&fixture_computed=gt.4&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

GET http://{{host}}/{{native}}?select=id,fixture_nullable&id=eq.2
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,fixture_nullable&id=eq.2
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

GET http://{{host}}/{{foreign}}?select=id,score:fixture_computed&id=eq.1
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
jsonpath "$[0].score" == 3.25
