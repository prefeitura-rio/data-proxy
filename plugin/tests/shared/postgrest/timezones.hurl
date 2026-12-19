# Timezone preferences affect PostgreSQL timestamp-with-time-zone output.

GET http://{{host}}/fixture_zones_native?select=id,instant
Authorization: Bearer {{token_all}}
Prefer: timezone=UTC

HTTP 200
[Captures]
reference: body
[Asserts]
header "Preference-Applied" == "timezone=UTC"
jsonpath "$[0].instant" endsWith "+00:00"

GET http://{{host}}/fixture_zones?select=id,instant
Authorization: Bearer {{token_all}}
Prefer: timezone=UTC

HTTP 200
[Asserts]
body == {{reference}}
header "Preference-Applied" == "timezone=UTC"
jsonpath "$[0].instant" endsWith "+00:00"

GET http://{{host}}/fixture_zones_native?select=id,instant
Authorization: Bearer {{token_all}}
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Captures]
reference: body
[Asserts]
header "Preference-Applied" == "timezone=America/Sao_Paulo"
jsonpath "$[0].instant" endsWith "-03:00"

GET http://{{host}}/fixture_zones?select=id,instant
Authorization: Bearer {{token_all}}
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Asserts]
body == {{reference}}
header "Preference-Applied" == "timezone=America/Sao_Paulo"
jsonpath "$[0].instant" endsWith "-03:00"

GET http://{{host}}/fixture_zones_native?select=id,instant
Authorization: Bearer {{token_all}}
Prefer: timezone=Pacific/Auckland

HTTP 200
[Captures]
reference: body
[Asserts]
header "Preference-Applied" == "timezone=Pacific/Auckland"
jsonpath "$[0].instant" endsWith "+13:00"

GET http://{{host}}/fixture_zones?select=id,instant
Authorization: Bearer {{token_all}}
Prefer: timezone=Pacific/Auckland

HTTP 200
[Asserts]
body == {{reference}}
header "Preference-Applied" == "timezone=Pacific/Auckland"
jsonpath "$[0].instant" endsWith "+13:00"

GET http://{{host}}/fixture_zones
Authorization: Bearer {{token_all}}
Prefer: handling=strict,timezone=Invalid/Nowhere

HTTP 400
[Asserts]
jsonpath "$.code" == "22023"

GET http://{{host}}/fixture_zones
Authorization: Bearer {{token_all}}
Prefer: handling=lenient,timezone=Invalid/Nowhere

HTTP 400
[Asserts]
jsonpath "$.code" == "22023"

# Invalid settings must not alter the next request on the pooled connection.
GET http://{{host}}/fixture_zones
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
jsonpath "$[0].instant" == "2026-01-02T03:04:05+00:00"
