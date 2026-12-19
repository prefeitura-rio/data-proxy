# Removing SQL NULL properties is distinct from filtering rows.

GET http://{{host}}/{{native}}?select=id,amount,payload,stamp&id=eq.2
Authorization: Bearer {{token_all}}
Accept: application/vnd.pgrst.array+json;nulls=stripped

HTTP 200
[Captures]
reference: body
[Asserts]
jsonpath "$[0].id" == 2
jsonpath "$[0].amount" not exists
jsonpath "$[0].payload" not exists
jsonpath "$[0].stamp" not exists

GET http://{{host}}/{{foreign}}?select=id,amount,payload,stamp&id=eq.2
Authorization: Bearer {{token_all}}
Accept: application/vnd.pgrst.array+json;nulls=stripped

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$[0].id" == 2
jsonpath "$[0].amount" not exists
jsonpath "$[0].payload" not exists
jsonpath "$[0].stamp" not exists

GET http://{{host}}/{{native}}?select=id,amount,payload,stamp&id=eq.2
Authorization: Bearer {{token_all}}
Accept: application/vnd.pgrst.object+json;nulls=stripped

HTTP 200
[Captures]
reference: body
[Asserts]
jsonpath "$.id" == 2
jsonpath "$.amount" not exists
jsonpath "$.payload" not exists
jsonpath "$.stamp" not exists

GET http://{{host}}/{{foreign}}?select=id,amount,payload,stamp&id=eq.2
Authorization: Bearer {{token_all}}
Accept: application/vnd.pgrst.object+json;nulls=stripped

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$.id" == 2
jsonpath "$.amount" not exists
jsonpath "$.payload" not exists
jsonpath "$.stamp" not exists

GET http://{{host}}/{{foreign}}?id=in.(1,2)
Authorization: Bearer {{token_all}}
Accept: application/vnd.pgrst.object+json;nulls=stripped

HTTP 406
[Asserts]
jsonpath "$.code" == "PGRST116"
