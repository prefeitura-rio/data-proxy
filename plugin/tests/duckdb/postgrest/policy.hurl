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
