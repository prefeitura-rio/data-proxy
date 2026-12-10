# An OR of an id and a NULL test matches the native table.
GET http://{{host}}/tree_reference?or=(id.eq.1,flag.is.null)&order=id

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/trees?or=(id.eq.1,flag.is.null)&order=id

HTTP 200
[Asserts]
body == {{reference}}

# A negated OR matches the native table.
GET http://{{host}}/tree_reference?not.or=(id.eq.1,flag.is.null)&order=id

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/trees?not.or=(id.eq.1,flag.is.null)&order=id

HTTP 200
[Asserts]
body == {{reference}}

# An AND inside an OR matches the native table.
GET http://{{host}}/tree_reference?or=(id.eq.1,and(flag.is.null,label.eq.a))&order=id

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/trees?or=(id.eq.1,and(flag.is.null,label.eq.a))&order=id

HTTP 200
[Asserts]
body == {{reference}}

# An OR on a text column and a date matches the native table.
GET http://{{host}}/tree_reference?or=(label.eq.a,day.gte.2025-01-01)&order=id

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/trees?or=(label.eq.a,day.gte.2025-01-01)&order=id

HTTP 200
[Asserts]
body == {{reference}}

# An OR of an IN list and a NULL test matches the native table.
GET http://{{host}}/tree_reference?or=(id.in.(1,2),label.is.null)&order=id

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/trees?or=(id.in.(1,2),label.is.null)&order=id

HTTP 200
[Asserts]
body == {{reference}}

# An OR of two NOT terms matches the native table.
GET http://{{host}}/tree_reference?or=(id.not.eq.1,flag.not.is.null)&order=id

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/trees?or=(id.not.eq.1,flag.not.is.null)&order=id

HTTP 200
[Asserts]
body == {{reference}}

# An AND of two ORs matches the native table.
GET http://{{host}}/tree_reference?and=(or(id.eq.1,id.eq.2),or(flag.is.true,flag.is.null))&order=id

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/trees?and=(or(id.eq.1,id.eq.2),or(flag.is.true,flag.is.null))&order=id

HTTP 200
[Asserts]
body == {{reference}}

# IS DISTINCT FROM through not.eq on a NULL row matches the native table.
GET http://{{host}}/tree_reference?id=not.eq.1&order=id

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/trees?id=not.eq.1&order=id

HTTP 200
[Asserts]
body == {{reference}}

# An OR with a local text range matches the native table.
GET http://{{host}}/tree_reference?or=(id.eq.1,label.gt.a)&order=id

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/trees?or=(id.eq.1,label.gt.a)&order=id

HTTP 200
[Asserts]
body == {{reference}}

# An OR with an ilike leaf, which stays local matches the native table.
GET http://{{host}}/tree_reference?or=(id.eq.1,label.ilike.A*)&order=id

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/trees?or=(id.eq.1,label.ilike.A*)&order=id

HTTP 200
[Asserts]
body == {{reference}}
