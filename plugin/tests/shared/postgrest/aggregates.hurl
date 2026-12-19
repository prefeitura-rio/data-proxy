# Aggregates include grouping, casts and computed relationships.

GET http://{{host}}/{{native}}?select=n:count()&id=gte.1&id=lte.4
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=n:count()&id=gte.1&id=lte.4
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

GET http://{{host}}/{{native}}?select=flag,n:count(),total:amount.sum()&id=gte.1&id=lte.4&order=flag.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=flag,n:count(),total:amount.sum()&id=gte.1&id=lte.4&order=flag.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

GET http://{{host}}/{{native}}?select=n:id.count()::text,total:amount.sum()::text&id=gte.1&id=lte.4
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=n:id.count()::text,total:amount.sum()::text&id=gte.1&id=lte.4
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

GET http://{{host}}/{{native}}?select=total:amount::float8.sum()&id=gte.1&id=lte.4
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=total:amount::float8.sum()&id=gte.1&id=lte.4
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

GET http://{{host}}/{{native}}?select=id,ancestor:fixture_parent(total:id.sum(),n:count())&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,ancestor:fixture_parent(total:id.sum(),n:count())&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

GET http://{{host}}/fixture_parents?select=id,...fixture_children(total:amount.sum())
Authorization: Bearer {{token_all}}

HTTP 400
[Asserts]
jsonpath "$.code" == "PGRST127"

GET http://{{host}}/fixture_parents?select=id,children:fixture_children_native(total:amount.sum(),n:count())&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/fixture_parents?select=id,children:fixture_children(total:amount.sum(),n:count())&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

GET http://{{host}}/{{native}}?select=id,...fixture_parent(parent_total:id.sum())&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,...fixture_parent(parent_total:id.sum())&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

GET http://{{host}}/rpc/fixture_records_native?select=flag,total:amount.sum(),n:count()&id=gte.1&id=lte.4&order=flag.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/rpc/fixture_records?select=flag,total:amount.sum(),n:count()&id=gte.1&id=lte.4&order=flag.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}
