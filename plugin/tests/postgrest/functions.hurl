# PostgREST exposes the extension function without a core HTTP adapter.
GET http://{{host}}/rpc/approx_count_distinct
Authorization: Bearer {{token_all}}
Accept-Profile: api
X-Data-Proxy-Schema: forged__schema
[QueryStringParams]
schema: {{schema}}
table: {{foreign}}
column: id
filter: [{"column":"id","op":"eq","value":1}]

HTTP 200
[Asserts]
jsonpath "$[0].approx_count_distinct" == 1

POST http://{{host}}/rpc/approx_count_distinct
Authorization: Bearer {{token_all}}
Content-Profile: api
Content-Type: application/json
{
  "schema": "{{schema}}",
  "table": "{{foreign}}",
  "column": "id",
  "filter": [{"column":"id","op":"in","value":[1]}]
}

HTTP 200
[Asserts]
jsonpath "$[0].approx_count_distinct" == 1

# The explicit schema cannot expand an authenticated token's reach.
POST http://{{host}}/rpc/approx_count_distinct
Authorization: Bearer {{token_authenticated}}
Content-Profile: api
Content-Type: application/json
{"schema":"other__secret","table":"{{foreign}}","column":"id"}

HTTP 403
[Asserts]
jsonpath "$.code" == "42501"

POST http://{{host}}/rpc/approx_count_distinct
Authorization: Bearer {{token_all}}
Content-Profile: api
Content-Type: application/json
{"schema":"{{schema}}","table":"{{foreign}}","column":"id","filter":"id.eq.1"}

HTTP 400
[Asserts]
jsonpath "$.code" == "22023"
