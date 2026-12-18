# The first page matches the native table.
GET http://{{host}}/page_reference?order=grp.nullslast,id&limit=3

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/pages?order=grp.nullslast,id&limit=3

HTTP 200
[Asserts]
body == {{reference}}

# The second page matches the native table.
GET http://{{host}}/page_reference?order=grp.nullslast,id&limit=3&offset=3

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/pages?order=grp.nullslast,id&limit=3&offset=3

HTTP 200
[Asserts]
body == {{reference}}

# The third page matches the native table.
GET http://{{host}}/page_reference?order=grp.nullslast,id&limit=3&offset=6

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/pages?order=grp.nullslast,id&limit=3&offset=6

HTTP 200
[Asserts]
body == {{reference}}

# The last partial page matches the native table.
GET http://{{host}}/page_reference?order=grp.nullslast,id&limit=3&offset=9

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/pages?order=grp.nullslast,id&limit=3&offset=9

HTTP 200
[Asserts]
body == {{reference}}

# An empty page past the end matches the native table.
GET http://{{host}}/page_reference?order=grp.nullslast,id&limit=3&offset=30

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/pages?order=grp.nullslast,id&limit=3&offset=30

HTTP 200
[Asserts]
body == {{reference}}

# A descending order with NULL groups first matches the native table.
GET http://{{host}}/page_reference?order=grp.desc.nullsfirst,id.desc&limit=4&offset=2

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/pages?order=grp.desc.nullsfirst,id.desc&limit=4&offset=2

HTTP 200
[Asserts]
body == {{reference}}

# A text order under C matches the native table.
GET http://{{host}}/page_reference?order=label.nullsfirst,id&limit=4&offset=1

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/pages?order=label.nullsfirst,id&limit=4&offset=1

HTTP 200
[Asserts]
body == {{reference}}

# A page with a pushed filter matches the native table.
GET http://{{host}}/page_reference?grp=not.is.null&label=gt.a&order=grp,id&limit=2&offset=1

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/pages?grp=not.is.null&label=gt.a&order=grp,id&limit=2&offset=1

HTTP 200
[Asserts]
body == {{reference}}

# A page with an OR filter matches the native table.
GET http://{{host}}/page_reference?or=(grp.eq.1,label.eq.h)&order=id&limit=2&offset=2

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/pages?or=(grp.eq.1,label.eq.h)&order=id&limit=2&offset=2

HTTP 200
[Asserts]
body == {{reference}}

# A page with a local filter matches the native table.
GET http://{{host}}/page_reference?label=ilike.*B&order=id&limit=2

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/pages?label=ilike.*B&order=id&limit=2

HTTP 200
[Asserts]
body == {{reference}}

# A page ordered without the unique key matches the native table.
GET http://{{host}}/page_reference?order=grp.nullslast&limit=10

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/pages?order=grp.nullslast&limit=10

HTTP 200
[Asserts]
body == {{reference}}

# PostgreSQL applies the final order and limit.
GET http://{{host}}/pages?order=grp.nullslast,id&limit=3&offset=3
Accept: application/vnd.pgrst.plan+json

HTTP 200
[Asserts]
body contains "Limit"
body contains "Sort"
body not contains "fetch limit"

# A count=exact request returns the same count and range as the native table.
GET http://{{host}}/page_reference?order=id&limit=3
Prefer: count=exact

HTTP 206
[Captures]
range: header "Content-Range"

# The foreign table reports the same range.
GET http://{{host}}/pages?order=id&limit=3
Prefer: count=exact

HTTP 206
[Asserts]
header "Content-Range" == {{range}}
