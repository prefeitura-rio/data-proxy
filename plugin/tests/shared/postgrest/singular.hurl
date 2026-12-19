# Singular JSON requires exactly one row on both relations.

GET http://{{host}}/{{native}}?select=id&id=eq.1
Authorization: Bearer {{token_all}}
Accept: application/vnd.pgrst.object+json

HTTP 200
[Captures]
reference: body
[Asserts]
jsonpath "$.id" == 1

GET http://{{host}}/{{foreign}}?select=id&id=eq.1
Authorization: Bearer {{token_all}}
Accept: application/vnd.pgrst.object+json

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$.id" == 1

GET http://{{host}}/{{native}}?select=id&id=eq.0
Authorization: Bearer {{token_all}}
Accept: application/vnd.pgrst.object+json

HTTP 406
[Captures]
reference: body
[Asserts]
jsonpath "$.code" == "PGRST116"

GET http://{{host}}/{{foreign}}?select=id&id=eq.0
Authorization: Bearer {{token_all}}
Accept: application/vnd.pgrst.object+json

HTTP 406
[Asserts]
body == {{reference}}
jsonpath "$.code" == "PGRST116"

GET http://{{host}}/{{native}}?select=id&id=in.(1,2)
Authorization: Bearer {{token_all}}
Accept: application/vnd.pgrst.object+json

HTTP 406
[Captures]
reference: body
[Asserts]
jsonpath "$.code" == "PGRST116"

GET http://{{host}}/{{foreign}}?select=id&id=in.(1,2)
Authorization: Bearer {{token_all}}
Accept: application/vnd.pgrst.object+json

HTTP 406
[Asserts]
body == {{reference}}
jsonpath "$.code" == "PGRST116"
