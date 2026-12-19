# Lenient handling ignores unknown preferences without pretending to apply them.
GET http://{{host}}/{{foreign}}?select=id&id=eq.1
Authorization: Bearer {{token_all}}
Prefer: handling=lenient,unknown=true,count=exact

HTTP 200
[Asserts]
header "Preference-Applied" == "count=exact, handling=lenient"
header "Location" not exists
header "Content-Type" == "application/json; charset=utf-8"
jsonpath "$" count == 1

GET http://{{host}}/{{foreign}}?select=id&id=eq.1
Authorization: Bearer {{token_all}}
Prefer: handling=strict
Prefer: unknown=true

HTTP 400
[Asserts]
jsonpath "$.code" == "PGRST122"
header "Preference-Applied" not exists

GET http://{{host}}/{{foreign}}?select=id&id=eq.1
Authorization: Bearer {{token_all}}
Prefer: count=exact
Prefer: count=exact

HTTP 200
[Asserts]
header "Preference-Applied" == "count=exact"
header "Content-Range" == "0-0/1"
