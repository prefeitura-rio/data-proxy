# Compare the same HTTP operation on native and foreign relations.

# embeds case 1: select=id,fixture_parent(label)
GET http://{{host}}/{{native}}?select=id,fixture_parent(label)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,fixture_parent(label)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# embeds case 2: select=id,...fixture_parent(parent_label:label)
GET http://{{host}}/{{native}}?select=id,...fixture_parent(parent_label:label)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,...fixture_parent(parent_label:label)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# embeds case 3: select=id,fixture_parent!inner(label)
GET http://{{host}}/{{native}}?select=id,fixture_parent!inner(label)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,fixture_parent!inner(label)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# embeds case 4: select=id,fixture_parent(label)&fixture_parent.label=eq.one
GET http://{{host}}/{{native}}?select=id,fixture_parent(label)&fixture_parent.label=eq.one&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,fixture_parent(label)&fixture_parent.label=eq.one&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# embeds case 5: select=id,fixture_parent(label)&order=fixture_parent(label).asc.nullslast,id
GET http://{{host}}/{{native}}?select=id,fixture_parent(label)&order=fixture_parent(label).asc.nullslast,id
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,fixture_parent(label)&order=fixture_parent(label).asc.nullslast,id
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# embeds case 6: select=id,...fixture_parent(parent_label:label)&order=fixture_parent(parent_label).desc.nullsfirst,id
GET http://{{host}}/{{native}}?select=id,...fixture_parent(parent_label:label)&order=fixture_parent(parent_label).desc.nullsfirst,id
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,...fixture_parent(parent_label:label)&order=fixture_parent(parent_label).desc.nullsfirst,id
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

GET http://{{host}}/fixture_parents?select=id,...fixture_children_native(value:fixture_nullable)&order=id&fixture_children_native.order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body
[Asserts]
jsonpath "$[0].value" count == 2
jsonpath "$[1].value" count == 1
jsonpath "$[1].value[0]" == null
jsonpath "$[2].value" count == 0

GET http://{{host}}/fixture_parents?select=id,...fixture_children(value:fixture_nullable)&order=id&fixture_children.order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$[0].value" count == 2
jsonpath "$[1].value" count == 1
jsonpath "$[1].value[0]" == null
jsonpath "$[2].value" count == 0

GET http://{{host}}/fixture_parents?select=id,children:fixture_children_native!inner(id)&order=id&children.order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body
[Asserts]
jsonpath "$" count == 2

GET http://{{host}}/fixture_parents?select=id,children:fixture_children!inner(id)&order=id&children.order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$" count == 2

GET http://{{host}}/fixture_parents?select=id,children:fixture_children_native()&children=is.null&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body
[Asserts]
jsonpath "$" count == 2
jsonpath "$[0].id" == 99
jsonpath "$[1].id" == 100

GET http://{{host}}/fixture_parents?select=id,children:fixture_children()&children=is.null&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$" count == 2
jsonpath "$[0].id" == 99
jsonpath "$[1].id" == 100

GET http://{{host}}/{{native}}?select=id,ancestor:fixture_parent(label,children:fixture_children_native(id))&id=eq.1
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,ancestor:fixture_parent(label,children:fixture_children(id))&id=eq.1
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$[0].ancestor.children" count == 2

# computed: compare the independent native and foreign-backed relations.

GET http://{{host}}/{{native}}?select=id,fixture_computed&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,fixture_computed&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

GET http://{{host}}/{{native}}?select=id,score:fixture_computed&id=gte.1&id=lte.4&order=fixture_computed.desc
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,score:fixture_computed&id=gte.1&id=lte.4&order=fixture_computed.desc
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

GET http://{{host}}/{{native}}?select=id,score:fixture_computed&fixture_computed=gt.4&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,score:fixture_computed&fixture_computed=gt.4&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

GET http://{{host}}/{{native}}?select=id,fixture_nullable&id=eq.2
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,fixture_nullable&id=eq.2
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

GET http://{{host}}/{{foreign}}?select=id,score:fixture_computed&id=eq.1
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
jsonpath "$[0].score" == 3.25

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
