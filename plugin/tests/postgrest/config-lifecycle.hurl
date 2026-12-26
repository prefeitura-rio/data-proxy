# This file polls only asynchronous state transitions, not functional failures.
GET http://{{control}}/rpc/listener

HTTP 200
[Asserts]
jsonpath "$" == true

GET http://{{host}}/fixture_reload?select=id
Authorization: Bearer {{token_all}}

HTTP 404
[Asserts]
jsonpath "$.code" == "PGRST205"

POST http://{{control}}/rpc/change
Content-Type: application/json
{"operation":"publish"}

HTTP 204

GET http://{{host}}/fixture_reload?select=id&id=eq.1
Authorization: Bearer {{token_all}}
[Options]
retry: 100
retry-interval: 100

HTTP 200
[Asserts]
jsonpath "$[0].id" == 1

GET http://{{host}}/
Authorization: Bearer {{token_all}}
Accept: application/openapi+json
[Options]
retry: 100
retry-interval: 100

HTTP 200
[Asserts]
jsonpath "$.paths['/fixture_reload'].get.summary" == "Reload generation one"

POST http://{{control}}/rpc/change
Content-Type: application/json
{"operation":"evolve"}

HTTP 204

GET http://{{host}}/fixture_reload?select=id,ancestor:fixture_reload_parent(label)&id=eq.1
Authorization: Bearer {{token_all}}
[Options]
retry: 100
retry-interval: 100

HTTP 200
[Asserts]
jsonpath "$[0].ancestor.label" == "one"

GET http://{{host}}/
Authorization: Bearer {{token_all}}
Accept: application/openapi+json
[Options]
retry: 100
retry-interval: 100

HTTP 200
[Asserts]
jsonpath "$.paths['/fixture_reload'].get.summary" == "Reload generation two"

GET http://{{admin}}/ready

HTTP 200

POST http://{{control}}/rpc/change
Content-Type: application/json
{"operation":"timeout"}

HTTP 204

GET http://{{host}}/rpc/fixture_runtime
Authorization: Bearer {{token_all}}
[Options]
retry: 100
retry-interval: 100

HTTP 200
[Asserts]
jsonpath "$.timeout" == "50ms"

GET http://{{host}}/rpc/fixture_delay
Authorization: Bearer {{token_all}}

HTTP 500
[Asserts]
jsonpath "$.code" == "57014"
header "Proxy-Status" == "PostgREST; error=57014"

POST http://{{control}}/rpc/change
Content-Type: application/json
{"operation":"reset"}

HTTP 204

GET http://{{host}}/rpc/fixture_runtime
Authorization: Bearer {{token_all}}
[Options]
retry: 100
retry-interval: 100

HTTP 200
[Asserts]
jsonpath "$.timeout" == "{{baseline_timeout}}"

POST http://{{control}}/rpc/change
Content-Type: application/json
{"operation":"drop"}

HTTP 204

GET http://{{host}}/fixture_reload?select=id
Authorization: Bearer {{token_all}}
[Options]
retry: 100
retry-interval: 100

HTTP 404
[Asserts]
jsonpath "$.code" == "PGRST205"

GET http://{{host}}/
Authorization: Bearer {{token_all}}
Accept: application/openapi+json
[Options]
retry: 100
retry-interval: 100

HTTP 200
[Asserts]
jsonpath "$.paths['/fixture_reload']" not exists

# Force a failed cache reload while retaining an owned recovery connection.
POST http://{{control}}/rpc/change
Content-Type: application/json
{"operation":"break_cache"}

HTTP 204

GET http://{{admin}}/ready
[Options]
retry: 100
retry-interval: 100

HTTP 503

GET http://{{admin}}/live

HTTP 200

POST http://{{control}}/rpc/change
Content-Type: application/json
{"operation":"repair_cache"}

HTTP 204

GET http://{{admin}}/ready
[Options]
retry: 200
retry-interval: 100

HTTP 200

GET http://{{host}}/{{foreign}}?select=id&id=eq.1
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
jsonpath "$[0].id" == 1
