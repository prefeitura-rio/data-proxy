GET http://{{host}}/
Authorization: Bearer {{token_all}}
Accept: application/openapi+json

HTTP 404
[Asserts]
jsonpath "$.code" == "PGRST126"

GET http://{{host}}/{{foreign}}?select=id&id=eq.1
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
jsonpath "$[0].id" == 1
