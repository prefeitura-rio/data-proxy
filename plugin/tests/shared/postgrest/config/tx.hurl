# Transaction preferences on reads do not imply writable foreign tables.

GET http://{{host}}/{{foreign}}?select=id&id=eq.1
Authorization: Bearer {{token_all}}
Prefer: tx=rollback

HTTP 200
[Asserts]
header "Preference-Applied" == "tx=rollback"
jsonpath "$[0].id" == 1

HEAD http://{{host}}/{{foreign}}?select=id&id=eq.1
Authorization: Bearer {{token_all}}
Prefer: tx=rollback

HTTP 200
[Asserts]
header "Preference-Applied" == "tx=rollback"
body == ""
