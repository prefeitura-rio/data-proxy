POST http://{{control}}/rpc/change
Content-Type: application/json
{"operation":"hold"}

HTTP 204

GET http://{{control}}/rpc/held

HTTP 200
[Asserts]
jsonpath "$" == true
