# Compare the same HTTP operation on native and foreign relations.

# operators case 1: id=eq.0
GET http://{{host}}/{{native}}?id=eq.0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=eq.0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 2: id=eq.2
GET http://{{host}}/{{native}}?id=eq.2&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=eq.2&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 3: id=neq.0
GET http://{{host}}/{{native}}?id=neq.0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=neq.0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 4: id=neq.2
GET http://{{host}}/{{native}}?id=neq.2&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=neq.2&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 5: id=gt.0
GET http://{{host}}/{{native}}?id=gt.0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=gt.0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 6: id=gt.2
GET http://{{host}}/{{native}}?id=gt.2&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=gt.2&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 7: id=gte.0
GET http://{{host}}/{{native}}?id=gte.0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=gte.0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 8: id=gte.2
GET http://{{host}}/{{native}}?id=gte.2&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=gte.2&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 9: id=lt.0
GET http://{{host}}/{{native}}?id=lt.0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=lt.0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 10: id=lt.2
GET http://{{host}}/{{native}}?id=lt.2&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=lt.2&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 11: id=lte.0
GET http://{{host}}/{{native}}?id=lte.0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=lte.0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 12: id=lte.2
GET http://{{host}}/{{native}}?id=lte.2&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=lte.2&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 13: amount=eq.0
GET http://{{host}}/{{native}}?amount=eq.0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?amount=eq.0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 14: amount=eq.2
GET http://{{host}}/{{native}}?amount=eq.2&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?amount=eq.2&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 15: amount=neq.0
GET http://{{host}}/{{native}}?amount=neq.0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?amount=neq.0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 16: amount=neq.2
GET http://{{host}}/{{native}}?amount=neq.2&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?amount=neq.2&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 17: amount=gt.0
GET http://{{host}}/{{native}}?amount=gt.0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?amount=gt.0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 18: amount=gt.2
GET http://{{host}}/{{native}}?amount=gt.2&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?amount=gt.2&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 19: amount=gte.0
GET http://{{host}}/{{native}}?amount=gte.0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?amount=gte.0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 20: amount=gte.2
GET http://{{host}}/{{native}}?amount=gte.2&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?amount=gte.2&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 21: amount=lt.0
GET http://{{host}}/{{native}}?amount=lt.0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?amount=lt.0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 22: amount=lt.2
GET http://{{host}}/{{native}}?amount=lt.2&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?amount=lt.2&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 23: amount=lte.0
GET http://{{host}}/{{native}}?amount=lte.0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?amount=lte.0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 24: amount=lte.2
GET http://{{host}}/{{native}}?amount=lte.2&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?amount=lte.2&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 25: flag=is.true
GET http://{{host}}/{{native}}?flag=is.true&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?flag=is.true&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 26: flag=not.is.true
GET http://{{host}}/{{native}}?flag=not.is.true&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?flag=not.is.true&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 27: flag=is.false
GET http://{{host}}/{{native}}?flag=is.false&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?flag=is.false&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 28: flag=not.is.false
GET http://{{host}}/{{native}}?flag=not.is.false&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?flag=not.is.false&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 29: flag=is.null
GET http://{{host}}/{{native}}?flag=is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?flag=is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 30: flag=not.is.null
GET http://{{host}}/{{native}}?flag=not.is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?flag=not.is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 31: id=is.null
GET http://{{host}}/{{native}}?id=is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 32: id=not.is.null
GET http://{{host}}/{{native}}?id=not.is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=not.is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 33: amount=is.null
GET http://{{host}}/{{native}}?amount=is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?amount=is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 34: amount=not.is.null
GET http://{{host}}/{{native}}?amount=not.is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?amount=not.is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 35: name=is.null
GET http://{{host}}/{{native}}?name=is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?name=is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 36: name=not.is.null
GET http://{{host}}/{{native}}?name=not.is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?name=not.is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 37: payload=is.null
GET http://{{host}}/{{native}}?payload=is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?payload=is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 38: payload=not.is.null
GET http://{{host}}/{{native}}?payload=not.is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?payload=not.is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 39: stamp=is.null
GET http://{{host}}/{{native}}?stamp=is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?stamp=is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# operators case 40: stamp=not.is.null
GET http://{{host}}/{{native}}?stamp=not.is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?stamp=not.is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# Compare the same HTTP operation on native and foreign relations.

# keys case 1: id=in.(1,2,3)
GET http://{{host}}/{{native}}?id=in.(1,2,3)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=in.(1,2,3)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# keys case 2: id=not.in.(1,2,3)
GET http://{{host}}/{{native}}?id=not.in.(1,2,3)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=not.in.(1,2,3)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# keys case 3: id=in.(0,1)
GET http://{{host}}/{{native}}?id=in.(0,1)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=in.(0,1)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# keys case 4: id=not.in.(0,1)
GET http://{{host}}/{{native}}?id=not.in.(0,1)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=not.in.(0,1)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# keys case 5: id=in.(-9223372036854775808,9223372036854775807)
GET http://{{host}}/{{native}}?id=in.(-9223372036854775808,9223372036854775807)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=in.(-9223372036854775808,9223372036854775807)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# keys case 6: id=not.in.(-9223372036854775808,9223372036854775807)
GET http://{{host}}/{{native}}?id=not.in.(-9223372036854775808,9223372036854775807)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=not.in.(-9223372036854775808,9223372036854775807)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# keys case 7: id=in.(null,1)
GET http://{{host}}/{{native}}?id=in.(null,1)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 400
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=in.(null,1)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 400
[Asserts]
body == {{reference}}

# keys case 8: id=not.in.(null,1)
GET http://{{host}}/{{native}}?id=not.in.(null,1)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 400
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=not.in.(null,1)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 400
[Asserts]
body == {{reference}}

# keys case 9: id=in.()
GET http://{{host}}/{{native}}?id=in.()&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=in.()&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# keys case 10: id=not.in.()
GET http://{{host}}/{{native}}?id=not.in.()&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?id=not.in.()&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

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

# Compare the same HTTP operation on native and foreign relations.

# trees case 1: or=(id.eq.1,flag.is.null)
GET http://{{host}}/{{native}}?or=(id.eq.1,flag.is.null)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?or=(id.eq.1,flag.is.null)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# trees case 2: and=(id.gte.1,id.lte.4)
GET http://{{host}}/{{native}}?and=(id.gte.1,id.lte.4)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?and=(id.gte.1,id.lte.4)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# trees case 3: not.or=(id.eq.1,flag.eq.true)
GET http://{{host}}/{{native}}?not.or=(id.eq.1,flag.eq.true)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?not.or=(id.eq.1,flag.eq.true)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# trees case 4: or=(and(id.gt.1,flag.is.false),amount.is.null)
GET http://{{host}}/{{native}}?or=(and(id.gt.1,flag.is.false),amount.is.null)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?or=(and(id.gt.1,flag.is.false),amount.is.null)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# trees case 5: and=(or(id.eq.1,id.eq.2),not.and(flag.is.true,amount.gt.2))
GET http://{{host}}/{{native}}?and=(or(id.eq.1,id.eq.2),not.and(flag.is.true,amount.gt.2))&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?and=(or(id.eq.1,id.eq.2),not.and(flag.is.true,amount.gt.2))&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# trees case 6: or=(name.ilike.*a*,payload.is.null)
GET http://{{host}}/{{native}}?or=(name.ilike.*a*,payload.is.null)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?or=(name.ilike.*a*,payload.is.null)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# trees case 7: not.and=(id.in.(1,2),stamp.is.null)
GET http://{{host}}/{{native}}?not.and=(id.in.(1,2),stamp.is.null)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?not.and=(id.in.(1,2),stamp.is.null)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# trees case 8: or=(payload->>text.eq.á,name.eq.beta)
GET http://{{host}}/{{native}}?or=(payload->>text.eq.á,name.eq.beta)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?or=(payload->>text.eq.á,name.eq.beta)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# trees case 9: or=(amount.lt.0,amount.gte.2.50,flag.is.null)
GET http://{{host}}/{{native}}?or=(amount.lt.0,amount.gte.2.50,flag.is.null)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?or=(amount.lt.0,amount.gte.2.50,flag.is.null)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# trees case 10: and=(id.not.is.null,or(flag.is.true,flag.is.false))
GET http://{{host}}/{{native}}?and=(id.not.is.null,or(flag.is.true,flag.is.false))&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?and=(id.not.is.null,or(flag.is.true,flag.is.false))&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}
