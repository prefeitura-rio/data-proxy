# Operators of PostgREST that the plugin does not push, or pushes only in part. Each pair sends one request to the
# native table and one to the foreign table, and requires the same rows. The fixture is section 14 of setup.sql.

# The native table answers isdistinct, which keeps the NULL row.
GET http://{{host}}/ops_reference?select=id&id=isdistinct.1&order=id.asc.nullslast

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows for isdistinct, which keeps the NULL row.
GET http://{{host}}/ops?select=id&id=isdistinct.1&order=id.asc.nullslast

HTTP 200
[Asserts]
body == {{reference}}

# The native table answers not.in, which drops the NULL row.
GET http://{{host}}/ops_reference?select=id&id=not.in.(1,2)&order=id.asc.nullslast

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows for not.in, which drops the NULL row.
GET http://{{host}}/ops?select=id&id=not.in.(1,2)&order=id.asc.nullslast

HTTP 200
[Asserts]
body == {{reference}}

# The native table answers in with two members.
GET http://{{host}}/ops_reference?select=id&id=in.(1,2)&order=id.asc.nullslast

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows for in with two members.
GET http://{{host}}/ops?select=id&id=in.(1,2)&order=id.asc.nullslast

HTTP 200
[Asserts]
body == {{reference}}

# The native table answers match, a regex.
GET http://{{host}}/ops_reference?select=id&name=match.%5Ea&order=id.asc.nullslast

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows for match, a regex.
GET http://{{host}}/ops?select=id&name=match.%5Ea&order=id.asc.nullslast

HTTP 200
[Asserts]
body == {{reference}}

# The native table answers imatch, a case-insensitive regex.
GET http://{{host}}/ops_reference?select=id&name=imatch.%5Eb&order=id.asc.nullslast

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows for imatch, a case-insensitive regex.
GET http://{{host}}/ops?select=id&name=imatch.%5Eb&order=id.asc.nullslast

HTTP 200
[Asserts]
body == {{reference}}

# The native table answers cs on jsonb.
GET http://{{host}}/ops_reference?select=id&doc=cs.%7B%22k%22:1%7D&order=id.asc.nullslast

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows for cs on jsonb.
GET http://{{host}}/ops?select=id&doc=cs.%7B%22k%22:1%7D&order=id.asc.nullslast

HTTP 200
[Asserts]
body == {{reference}}

# The native table answers cd on jsonb.
GET http://{{host}}/ops_reference?select=id&doc=cd.%7B%22k%22:1,%22j%22:2%7D&order=id.asc.nullslast

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows for cd on jsonb.
GET http://{{host}}/ops?select=id&doc=cd.%7B%22k%22:1,%22j%22:2%7D&order=id.asc.nullslast

HTTP 200
[Asserts]
body == {{reference}}

# The native table answers cs on a text array.
GET http://{{host}}/ops_reference?select=id&tags=cs.%7Ba%7D&order=id.asc.nullslast

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows for cs on a text array.
GET http://{{host}}/ops?select=id&tags=cs.%7Ba%7D&order=id.asc.nullslast

HTTP 200
[Asserts]
body == {{reference}}

# The native table answers ov on a text array.
GET http://{{host}}/ops_reference?select=id&tags=ov.%7Bb,c%7D&order=id.asc.nullslast

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows for ov on a text array.
GET http://{{host}}/ops?select=id&tags=ov.%7Bb,c%7D&order=id.asc.nullslast

HTTP 200
[Asserts]
body == {{reference}}

# The native table answers ov on a range.
GET http://{{host}}/ops_reference?select=id&span=ov.%5B4,6)&order=id.asc.nullslast

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows for ov on a range.
GET http://{{host}}/ops?select=id&span=ov.%5B4,6)&order=id.asc.nullslast

HTTP 200
[Asserts]
body == {{reference}}

# The native table answers fts, a text search.
GET http://{{host}}/ops_reference?select=id&ts=fts.beta&order=id.asc.nullslast

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows for fts, a text search.
GET http://{{host}}/ops?select=id&ts=fts.beta&order=id.asc.nullslast

HTTP 200
[Asserts]
body == {{reference}}

# The native table answers plfts, a plain text search.
GET http://{{host}}/ops_reference?select=id&ts=plfts.beta&order=id.asc.nullslast

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows for plfts, a plain text search.
GET http://{{host}}/ops?select=id&ts=plfts.beta&order=id.asc.nullslast

HTTP 200
[Asserts]
body == {{reference}}

# The native table answers is.true.
GET http://{{host}}/ops_reference?select=id&flag=is.true&order=id.asc.nullslast

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows for is.true.
GET http://{{host}}/ops?select=id&flag=is.true&order=id.asc.nullslast

HTTP 200
[Asserts]
body == {{reference}}

# The native table answers not.is.null.
GET http://{{host}}/ops_reference?select=id&flag=not.is.null&order=id.asc.nullslast

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows for not.is.null.
GET http://{{host}}/ops?select=id&flag=not.is.null&order=id.asc.nullslast

HTTP 200
[Asserts]
body == {{reference}}

# The native table answers like.
GET http://{{host}}/ops_reference?select=id&name=like.a*&order=id.asc.nullslast

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows for like.
GET http://{{host}}/ops?select=id&name=like.a*&order=id.asc.nullslast

HTTP 200
[Asserts]
body == {{reference}}

# The native table answers ilike.
GET http://{{host}}/ops_reference?select=id&name=ilike.*ETA&order=id.asc.nullslast

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows for ilike.
GET http://{{host}}/ops?select=id&name=ilike.*ETA&order=id.asc.nullslast

HTTP 200
[Asserts]
body == {{reference}}

# The native table answers not.eq.
GET http://{{host}}/ops_reference?select=id&id=not.eq.1&order=id.asc.nullslast

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows for not.eq.
GET http://{{host}}/ops?select=id&id=not.eq.1&order=id.asc.nullslast

HTTP 200
[Asserts]
body == {{reference}}

# The native table answers not.gt.
GET http://{{host}}/ops_reference?select=id&id=not.gt.1&order=id.asc.nullslast

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows for not.gt.
GET http://{{host}}/ops?select=id&id=not.gt.1&order=id.asc.nullslast

HTTP 200
[Asserts]
body == {{reference}}
