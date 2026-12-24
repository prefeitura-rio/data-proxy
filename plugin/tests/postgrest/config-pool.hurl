# The private control connection observes a lock, not an arbitrary delay.
GET http://{{control}}/rpc/waiting
[Options]
retry: 50
retry-interval: 20

HTTP 200
[Asserts]
jsonpath "$" == true

GET http://{{host}}/rpc/fixture_runtime
Authorization: Bearer {{token_all}}

HTTP 504
[Asserts]
jsonpath "$.code" == "PGRST003"
header "Proxy-Status" == "PostgREST; error=PGRST003"

GET http://{{admin}}/ready

HTTP 200

GET http://{{admin}}/live

HTTP 200
