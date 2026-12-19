# A valid token cannot bypass SQL authorization errors.
GET http://{{host}}/rpc/fixture_error?state=42501
Authorization: Bearer {{token_authenticated}}

HTTP 403
[Asserts]
header "Content-Type" == "application/json; charset=utf-8"
header "WWW-Authenticate" not exists
jsonpath "$.*" count == 4
jsonpath "$.details" == null
jsonpath "$.hint" == null
jsonpath "$.message" == "fixture error"
jsonpath "$.code" == "42501"
header "Proxy-Status" == "PostgREST; error=42501"

GET http://{{host}}/rpc/fixture_error?state=22023
Authorization: Bearer {{token_authenticated}}

HTTP 400
[Asserts]
header "Content-Type" == "application/json; charset=utf-8"
header "WWW-Authenticate" not exists
jsonpath "$.*" count == 4
jsonpath "$.details" == null
jsonpath "$.hint" == null
jsonpath "$.message" == "fixture error"
jsonpath "$.code" == "22023"

GET http://{{host}}/rpc/fixture_error?state=HV00D
Authorization: Bearer {{token_authenticated}}

HTTP 500
[Asserts]
header "Content-Type" == "application/json; charset=utf-8"
header "WWW-Authenticate" not exists
jsonpath "$.*" count == 4
jsonpath "$.details" == null
jsonpath "$.hint" == null
jsonpath "$.message" == "fixture error"
jsonpath "$.code" == "HV00D"

GET http://{{host}}/rpc/fixture_error?state=57014
Authorization: Bearer {{token_authenticated}}

HTTP 500
[Asserts]
header "Content-Type" == "application/json; charset=utf-8"
header "WWW-Authenticate" not exists
jsonpath "$.*" count == 4
jsonpath "$.details" == null
jsonpath "$.hint" == null
jsonpath "$.message" == "fixture error"
jsonpath "$.code" == "57014"
header "Proxy-Status" == "PostgREST; error=57014"

# Expiry and audience failures never reach the foreign table.
GET http://{{host}}/{{foreign}}?limit=1
Authorization: Bearer {{token_expired}}

HTTP 401

GET http://{{host}}/{{foreign}}?limit=1
Authorization: Bearer {{token_wrong_audience}}

HTTP 401

# A token without a role uses the configured anonymous role, never the authenticator.
GET http://{{host}}/rpc/fixture_role
Authorization: Bearer {{token_no_role}}

HTTP 200
[Asserts]
jsonpath "$" == "{{role}}"

# The same pooled connection remains usable after all error paths.
GET http://{{host}}/{{native}}?select=id&order=id&limit=1
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id&order=id&limit=1
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# An anonymous request receives 401 for the same authorization error.
GET http://{{host}}/rpc/fixture_error?state=42501
Authorization: Bearer {{token_no_role}}

HTTP 401
[Asserts]
jsonpath "$.code" == "42501"
header "WWW-Authenticate" exists
header "Proxy-Status" == "PostgREST; error=42501"
