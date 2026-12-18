# A uuid equality filter matches the native table.
GET http://{{host}}/key_reference?id=eq.a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11&order=label

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/keys?id=eq.a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11&order=label

HTTP 200
[Asserts]
body == {{reference}}

# A uuid inequality filter, which drops the NULL key matches the native table.
GET http://{{host}}/key_reference?id=neq.00000000-0000-0000-0000-000000000000&order=label

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/keys?id=neq.00000000-0000-0000-0000-000000000000&order=label

HTTP 200
[Asserts]
body == {{reference}}

# A uuid IN list matches the native table.
GET http://{{host}}/key_reference?id=in.(00000000-0000-0000-0000-000000000001,ffffffff-ffff-ffff-ffff-ffffffffffff)&order=label

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/keys?id=in.(00000000-0000-0000-0000-000000000001,ffffffff-ffff-ffff-ffff-ffffffffffff)&order=label

HTTP 200
[Asserts]
body == {{reference}}

# A uuid IS NULL filter matches the native table.
GET http://{{host}}/key_reference?id=is.null&order=label

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/keys?id=is.null&order=label

HTTP 200
[Asserts]
body == {{reference}}

# A uuid IS NOT NULL filter matches the native table.
GET http://{{host}}/key_reference?id=not.is.null&order=label

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/keys?id=not.is.null&order=label

HTTP 200
[Asserts]
body == {{reference}}

# A uuid ordering with the NULL key last matches the native table.
GET http://{{host}}/key_reference?select=id,label&order=id.desc.nullslast

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/keys?select=id,label&order=id.desc.nullslast

HTTP 200
[Asserts]
body == {{reference}}

# A uuid ordering with the NULL key first matches the native table.
GET http://{{host}}/key_reference?select=id,label&order=id.asc.nullsfirst

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/keys?select=id,label&order=id.asc.nullsfirst

HTTP 200
[Asserts]
body == {{reference}}

# A uuid range filter, which stays local matches the native table.
GET http://{{host}}/key_reference?id=gt.00000000-0000-0000-0000-000000000001&order=label

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/keys?id=gt.00000000-0000-0000-0000-000000000001&order=label

HTTP 200
[Asserts]
body == {{reference}}
