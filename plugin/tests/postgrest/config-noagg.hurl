GET http://{{host}}/{{foreign}}?select=n:count()
Authorization: Bearer {{token_all}}

HTTP 400
[Asserts]
jsonpath "$.code" == "PGRST123"

GET http://{{host}}/{{foreign}}?select=id,...fixture_parent(label,n:count())
Authorization: Bearer {{token_all}}

HTTP 400
[Asserts]
jsonpath "$.code" == "PGRST123"
