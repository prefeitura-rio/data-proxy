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
