GET http://{{host}}/{{foreign}}?select=id
Authorization: Bearer {{token_all}}
Accept: application/vnd.pgrst.plan+json

HTTP 406

GET http://{{host}}/{{foreign}}?select=id&id=eq.1
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
jsonpath "$[0].id" == 1
