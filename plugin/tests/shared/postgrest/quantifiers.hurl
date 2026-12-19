# Quantifiers retain PostgreSQL array, NULL and empty-set semantics.

# id=eq(any).{1,3}
GET http://{{host}}/{{native}}?select=id&id=eq(any).{1,3}&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body
[Asserts]
jsonpath "$" count == 2

GET http://{{host}}/{{foreign}}?select=id&id=eq(any).{1,3}&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$" count == 2

# id=gt(all).{1,2}
GET http://{{host}}/{{native}}?select=id&id=gt(all).{1,2}&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body
[Asserts]
jsonpath "$" count == 2

GET http://{{host}}/{{foreign}}?select=id&id=gt(all).{1,2}&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$" count == 2

# id=gte(all).{1,2}
GET http://{{host}}/{{native}}?select=id&id=gte(all).{1,2}&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body
[Asserts]
jsonpath "$" count == 3

GET http://{{host}}/{{foreign}}?select=id&id=gte(all).{1,2}&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$" count == 3

# id=lt(all).{4,3}
GET http://{{host}}/{{native}}?select=id&id=lt(all).{4,3}&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body
[Asserts]
jsonpath "$" count == 2

GET http://{{host}}/{{foreign}}?select=id&id=lt(all).{4,3}&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$" count == 2

# id=lte(all).{4,3}
GET http://{{host}}/{{native}}?select=id&id=lte(all).{4,3}&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body
[Asserts]
jsonpath "$" count == 3

GET http://{{host}}/{{foreign}}?select=id&id=lte(all).{4,3}&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$" count == 3

# name=like(any).{a*,b*}
GET http://{{host}}/{{native}}?select=id&name=like(any).{a*,b*}&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body
[Asserts]
jsonpath "$" count == 2

GET http://{{host}}/{{foreign}}?select=id&name=like(any).{a*,b*}&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$" count == 2

# name=ilike(all).{*A*,*L*}
GET http://{{host}}/{{native}}?select=id&name=ilike(all).{*A*,*L*}&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body
[Asserts]
jsonpath "$" count == 3

GET http://{{host}}/{{foreign}}?select=id&name=ilike(all).{*A*,*L*}&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$" count == 3

# name=match(any).{^a,^b}
GET http://{{host}}/{{native}}?select=id&name=match(any).{^a,^b}&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body
[Asserts]
jsonpath "$" count == 2

GET http://{{host}}/{{foreign}}?select=id&name=match(any).{^a,^b}&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$" count == 2

# name=imatch(any).{^A,^B}
GET http://{{host}}/{{native}}?select=id&name=imatch(any).{^A,^B}&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body
[Asserts]
jsonpath "$" count == 2

GET http://{{host}}/{{foreign}}?select=id&name=imatch(any).{^A,^B}&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$" count == 2

# id=eq(any).{}
GET http://{{host}}/{{native}}?select=id&id=eq(any).{}&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body
[Asserts]
jsonpath "$" count == 0

GET http://{{host}}/{{foreign}}?select=id&id=eq(any).{}&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$" count == 0

# id=gt(all).{}
GET http://{{host}}/{{native}}?select=id&id=gt(all).{}&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body
[Asserts]
jsonpath "$" count == 4

GET http://{{host}}/{{foreign}}?select=id&id=gt(all).{}&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$" count == 4

# id=eq(any).{1,NULL}
GET http://{{host}}/{{native}}?select=id&id=eq(any).{1,NULL}&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body
[Asserts]
jsonpath "$" count == 1

GET http://{{host}}/{{foreign}}?select=id&id=eq(any).{1,NULL}&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$" count == 1

# id=gt(all).{0,NULL}
GET http://{{host}}/{{native}}?select=id&id=gt(all).{0,NULL}&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body
[Asserts]
jsonpath "$" count == 0

GET http://{{host}}/{{foreign}}?select=id&id=gt(all).{0,NULL}&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$" count == 0
