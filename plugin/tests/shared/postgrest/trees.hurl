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
