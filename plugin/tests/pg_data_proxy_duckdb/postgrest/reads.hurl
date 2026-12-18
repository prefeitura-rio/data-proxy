# Typed values and pagination agree with native PostgreSQL.
GET http://{{host}}/http_reference?select=id,flag,name,amount,payload,stamp&order=id.desc.nullslast&limit=3&offset=1
Authorization: Bearer {{token_all}}
HTTP 200
[Captures]
reference: body

GET http://{{host}}/http_rows?select=id,flag,name,amount,payload,stamp&order=id.desc.nullslast&limit=3&offset=1
Authorization: Bearer {{token_all}}
HTTP 200
[Asserts]
body == {{reference}}

# A typed filter and a JSON path preserve the result.
GET http://{{host}}/http_reference?select=id,text:payload->>text&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}
HTTP 200
[Captures]
reference: body

GET http://{{host}}/http_rows?select=id,text:payload->>text&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}
HTTP 200
[Asserts]
body == {{reference}}

# Exact counts retain native pagination headers.
GET http://{{host}}/http_reference?select=id&order=id&limit=2
Authorization: Bearer {{token_all}}
Prefer: count=exact
HTTP 206
[Captures]
reference: body
range: header "Content-Range"

GET http://{{host}}/http_rows?select=id&order=id&limit=2
Authorization: Bearer {{token_all}}
Prefer: count=exact
HTTP 206
[Asserts]
body == {{reference}}
header "Content-Range" == {{range}}
