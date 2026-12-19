# views: compare the independent native and foreign-backed relations.

GET http://{{host}}/fixture_native_view?select=id,name,amount&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/fixture_view?select=id,name,amount&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

GET http://{{host}}/fixture_native_nested?select=row_id,display_name,score&score=lt.0&order=row_id
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/fixture_nested?select=row_id,display_name,score&score=lt.0&order=row_id
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

GET http://{{host}}/fixture_native_nested?select=row_id,display_name&row_id=in.(1,2,3,4)&order=row_id.desc&limit=2
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/fixture_nested?select=row_id,display_name&row_id=in.(1,2,3,4)&order=row_id.desc&limit=2
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}
