# A signed token cannot select the privileged fixture-loader role.
GET http://{{host}}/rpc/fixture_role
Authorization: Bearer {{token_escalate}}

HTTP 403
[Asserts]
jsonpath "$.code" == "42501"

GET http://{{host}}/rpc/fixture_runtime
Authorization: Bearer {{token_authenticated}}

HTTP 200
[Asserts]
jsonpath "$.session_user" == "http_authenticator"
jsonpath "$.role" == "http_authenticated"
jsonpath "$.superuser" == false

GET http://{{host}}/rpc/fixture_role
Authorization: Bearer {{token_ungranted}}

HTTP 403
[Asserts]
jsonpath "$.code" == "42501"

# Administrative fixture authority is not a serving role.
GET http://{{host}}/rpc/fixture_role
Authorization: Bearer {{token_controller}}

HTTP 403
[Asserts]
jsonpath "$.code" == "42501"

GET http://{{host}}/rpc/fixture_role
Authorization: Bearer {{token_nonexistent}}

HTTP 401
[Asserts]
jsonpath "$.code" == "22023"

GET http://{{host}}/{{foreign}}?limit=1
Authorization: Bearer {{token_future_nbf}}

HTTP 401
[Asserts]
jsonpath "$.code" == "PGRST303"

GET http://{{host}}/{{foreign}}?limit=1
Authorization: Bearer {{token_future_iat}}

HTTP 401
[Asserts]
jsonpath "$.code" == "PGRST303"

GET http://{{host}}/{{foreign}}?limit=1
Authorization: Bearer invalid.token

HTTP 401
[Asserts]
jsonpath "$.code" == "PGRST301"

GET http://{{host}}/rpc/fixture_role
Authorization: Bearer {{token_audience_array}}

HTTP 200
[Asserts]
jsonpath "$" == "{{role}}"

# The pre-request rejection must not leave its subject on the pooled connection.
GET http://{{host}}/{{foreign}}?limit=1
Authorization: Bearer {{token_disabled}}

HTTP 403
[Asserts]
jsonpath "$.message" == "disabled fixture subject"

GET http://{{host}}/rpc/fixture_role
Authorization: Bearer {{token_no_role}}

HTTP 200
[Asserts]
jsonpath "$" == "{{role}}"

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

# The production policy keeps only id 1 for the restricted subject.
GET http://{{host}}/http_reference?select=id,name&order=id
Authorization: Bearer {{token_restricted}}
HTTP 200
[Asserts]
jsonpath "$" count == 1
[Captures]
reference: body

GET http://{{host}}/http_rows?select=id,name&order=id
Authorization: Bearer {{token_restricted}}
HTTP 200
[Asserts]
body == {{reference}}

# Reuse the connection with a denied subject, then restore the first identity.
GET http://{{host}}/http_rows?select=id
Authorization: Bearer {{token_denied}}
HTTP 200
[Asserts]
body == "[]"

GET http://{{host}}/http_rows?select=id,name&order=id
Authorization: Bearer {{token_restricted}}
HTTP 200
[Asserts]
body == {{reference}}

# Aggregation also applies the policy before it counts.
GET http://{{host}}/http_rows?select=total:count()
Authorization: Bearer {{token_restricted}}
HTTP 200
[Asserts]
jsonpath "$[0].total" == 1
