GET http://{{host}}/
Authorization: Bearer {{token_all}}
Accept: application/openapi+json

HTTP 200
[Asserts]
jsonpath "$.paths['/fixture_private'].get" exists
jsonpath "$.paths['/{{foreign}}'].get" exists

# Documentation mode must not grant access to private data.
GET http://{{host}}/fixture_private
Authorization: Bearer {{token_authenticated}}

HTTP 403
[Asserts]
jsonpath "$.code" == "42501"
