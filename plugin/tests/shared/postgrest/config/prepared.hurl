GET http://{{host}}/rpc/fixture_runtime
Authorization: Bearer {{token_authenticated}}

HTTP 200
[Asserts]
jsonpath "$.prepared" == true
jsonpath "$.superuser" == false
