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
