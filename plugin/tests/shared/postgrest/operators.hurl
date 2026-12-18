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
