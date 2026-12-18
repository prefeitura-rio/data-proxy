# Compare the same HTTP operation on native and foreign relations.

# moments case 1: stamp=eq.2026-01-02T03:04:05
GET http://{{host}}/{{native}}?stamp=eq.2026-01-02T03:04:05&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?stamp=eq.2026-01-02T03:04:05&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# moments case 2: stamp=eq.2026-01-03T03:04:05
GET http://{{host}}/{{native}}?stamp=eq.2026-01-03T03:04:05&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?stamp=eq.2026-01-03T03:04:05&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# moments case 3: stamp=neq.2026-01-02T03:04:05
GET http://{{host}}/{{native}}?stamp=neq.2026-01-02T03:04:05&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?stamp=neq.2026-01-02T03:04:05&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# moments case 4: stamp=neq.2026-01-03T03:04:05
GET http://{{host}}/{{native}}?stamp=neq.2026-01-03T03:04:05&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?stamp=neq.2026-01-03T03:04:05&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# moments case 5: stamp=gt.2026-01-02T03:04:05
GET http://{{host}}/{{native}}?stamp=gt.2026-01-02T03:04:05&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?stamp=gt.2026-01-02T03:04:05&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# moments case 6: stamp=gt.2026-01-03T03:04:05
GET http://{{host}}/{{native}}?stamp=gt.2026-01-03T03:04:05&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?stamp=gt.2026-01-03T03:04:05&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# moments case 7: stamp=gte.2026-01-02T03:04:05
GET http://{{host}}/{{native}}?stamp=gte.2026-01-02T03:04:05&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?stamp=gte.2026-01-02T03:04:05&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# moments case 8: stamp=gte.2026-01-03T03:04:05
GET http://{{host}}/{{native}}?stamp=gte.2026-01-03T03:04:05&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?stamp=gte.2026-01-03T03:04:05&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# moments case 9: stamp=lt.2026-01-02T03:04:05
GET http://{{host}}/{{native}}?stamp=lt.2026-01-02T03:04:05&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?stamp=lt.2026-01-02T03:04:05&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# moments case 10: stamp=lt.2026-01-03T03:04:05
GET http://{{host}}/{{native}}?stamp=lt.2026-01-03T03:04:05&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?stamp=lt.2026-01-03T03:04:05&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# moments case 11: stamp=lte.2026-01-02T03:04:05
GET http://{{host}}/{{native}}?stamp=lte.2026-01-02T03:04:05&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?stamp=lte.2026-01-02T03:04:05&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# moments case 12: stamp=lte.2026-01-03T03:04:05
GET http://{{host}}/{{native}}?stamp=lte.2026-01-03T03:04:05&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?stamp=lte.2026-01-03T03:04:05&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}
