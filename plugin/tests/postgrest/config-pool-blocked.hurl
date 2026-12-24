GET http://{{host}}/rpc/fixture_wait
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
jsonpath "$" == 1
