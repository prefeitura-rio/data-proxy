# To-many embed: a parent without children and a NULL parent key return empty arrays.
GET http://{{host}}/parent_reference?select=id,name,kids:children_ref(id,label)&order=id.asc.nullslast

HTTP 200
[Captures]
reference: body

# The foreign tables return the same to-many embed as the native tables.
GET http://{{host}}/parents?select=id,name,kids:children(id,label)&order=id.asc.nullslast

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$" count == 4
jsonpath "$[2].kids" count == 0
jsonpath "$[3].kids" count == 0

# To-one embed: an orphan and a NULL key have no parent, so the embed is null.
GET http://{{host}}/child_reference?select=id,label,owner:parent_ref(id,name)&order=id

HTTP 200
[Captures]
reference: body

# The foreign tables return the same to-one embed as the native tables.
GET http://{{host}}/children?select=id,label,owner:parent(id,name)&order=id

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$" count == 5
jsonpath "$[3].owner" == null
jsonpath "$[4].owner" == null

# An embed filter keeps the outer rows and filters the inner side.
GET http://{{host}}/parent_reference?select=id,kids:children_ref(id,label)&kids.label=eq.c2&order=id.asc.nullslast

HTTP 200
[Captures]
reference: body

# The foreign tables return the same filtered embed as the native tables.
GET http://{{host}}/parents?select=id,kids:children(id,label)&kids.label=eq.c2&order=id.asc.nullslast

HTTP 200
[Asserts]
body == {{reference}}

# An inner filter on the parent drops parents without a matching child.
GET http://{{host}}/parent_reference?select=id,kids:children_ref!inner(id)&kids.label=eq.c3&order=id

HTTP 200
[Captures]
reference: body

# The foreign tables return the same inner-join embed as the native tables.
GET http://{{host}}/parents?select=id,kids:children!inner(id)&kids.label=eq.c3&order=id

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$" count == 1
