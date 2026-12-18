# Complete groups and exact averages agree with native PostgreSQL.
GET http://{{host}}/http_reference?select=flag,total:count(),average:amount.avg()&order=flag
Authorization: Bearer {{token_all}}
HTTP 200
[Captures]
reference: body

GET http://{{host}}/http_rows?select=flag,total:count(),average:amount.avg()&order=flag
Authorization: Bearer {{token_all}}
HTTP 200
[Asserts]
body == {{reference}}

# Filtering occurs before an ungrouped aggregate.
GET http://{{host}}/http_reference?select=total:count(),amount.sum()&id=gte.1&id=lte.4
Authorization: Bearer {{token_all}}
HTTP 200
[Captures]
reference: body

GET http://{{host}}/http_rows?select=total:count(),amount.sum()&id=gte.1&id=lte.4
Authorization: Bearer {{token_all}}
HTTP 200
[Asserts]
body == {{reference}}
