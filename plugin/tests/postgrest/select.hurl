# Compare the same HTTP operation on native and foreign relations.

# reads case 1: select=*
GET http://{{host}}/{{native}}?select=*&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=*&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# reads case 2: select=id,name&order=id.desc
GET http://{{host}}/{{native}}?select=id,name&order=id.desc
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,name&order=id.desc
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# reads case 3: select=id,flag,amount&flag=is.true
GET http://{{host}}/{{native}}?select=id,flag,amount&flag=is.true&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,flag,amount&flag=is.true&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# reads case 4: select=name,id,stamp&id=lt.4
GET http://{{host}}/{{native}}?select=name,id,stamp&id=lt.4&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=name,id,stamp&id=lt.4&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# reads case 5: select=id,text:payload->>text
GET http://{{host}}/{{native}}?select=id,text:payload->>text&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,text:payload->>text&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# reads case 6: select=id,payload->items
GET http://{{host}}/{{native}}?select=id,payload->items&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,payload->items&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# reads case 7: select=id,name&id=in.(1,2,3,4)
GET http://{{host}}/{{native}}?select=id,name&id=in.(1,2,3,4)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,name&id=in.(1,2,3,4)&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# reads case 8: select=id&limit=0
GET http://{{host}}/{{native}}?select=id&limit=0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id&limit=0&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# reads case 9: select=id&name=like.*a*
GET http://{{host}}/{{native}}?select=id&name=like.*a*&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id&name=like.*a*&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# reads case 10: select=id&name=ilike.*A*
GET http://{{host}}/{{native}}?select=id&name=ilike.*A*&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id&name=ilike.*A*&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# reads case 11: select=id&name=not.like.*x*
GET http://{{host}}/{{native}}?select=id&name=not.like.*x*&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id&name=not.like.*x*&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# reads case 12: select=id&payload=is.null
GET http://{{host}}/{{native}}?select=id&payload=is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id&payload=is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# reads case 13: select=id&payload=not.is.null
GET http://{{host}}/{{native}}?select=id&payload=not.is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id&payload=not.is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# reads case 14: select=id&stamp=is.null
GET http://{{host}}/{{native}}?select=id&stamp=is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id&stamp=is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# reads case 15: select=id&amount=not.is.null
GET http://{{host}}/{{native}}?select=id&amount=not.is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id&amount=not.is.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# Typed values and pagination agree with native PostgreSQL.
GET http://{{host}}/http_reference?select=id,flag,name,amount,payload,stamp&order=id.desc.nullslast&limit=3&offset=1
Authorization: Bearer {{token_all}}
HTTP 200
[Captures]
reference: body

GET http://{{host}}/http_rows?select=id,flag,name,amount,payload,stamp&order=id.desc.nullslast&limit=3&offset=1
Authorization: Bearer {{token_all}}
HTTP 200
[Asserts]
body == {{reference}}

# A typed filter and a JSON path preserve the result.
GET http://{{host}}/http_reference?select=id,text:payload->>text&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}
HTTP 200
[Captures]
reference: body

GET http://{{host}}/http_rows?select=id,text:payload->>text&id=gte.1&id=lte.4&order=id
Authorization: Bearer {{token_all}}
HTTP 200
[Asserts]
body == {{reference}}

# Exact counts retain native pagination headers.
GET http://{{host}}/http_reference?select=id&order=id&limit=2
Authorization: Bearer {{token_all}}
Prefer: count=exact
HTTP 206
[Captures]
reference: body
range: header "Content-Range"

GET http://{{host}}/http_rows?select=id&order=id&limit=2
Authorization: Bearer {{token_all}}
Prefer: count=exact
HTTP 206
[Asserts]
body == {{reference}}
header "Content-Range" == {{range}}

# Compare the same HTTP operation on native and foreign relations.

# types case 1: select=id::text,amount::text,stamp::text
GET http://{{host}}/{{native}}?select=id::text,amount::text,stamp::text&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id::text,amount::text,stamp::text&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# types case 2: select=id,payload::text
GET http://{{host}}/{{native}}?select=id,payload::text&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,payload::text&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# types case 3: select=id,flag::text
GET http://{{host}}/{{native}}?select=id,flag::text&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,flag::text&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# types case 4: select=id,amount::numeric
GET http://{{host}}/{{native}}?select=id,amount::numeric&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,amount::numeric&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# types case 5: select=id,amount::float8
GET http://{{host}}/{{native}}?select=id,amount::float8&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,amount::float8&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# types case 6: select=id,name::text
GET http://{{host}}/{{native}}?select=id,name::text&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,name::text&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# types case 7: select=id,stamp::date
GET http://{{host}}/{{native}}?select=id,stamp::date&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,stamp::date&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# types case 8: select=id,items:payload->items
GET http://{{host}}/{{native}}?select=id,items:payload->items&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,items:payload->items&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# types case 9: select=id,text:payload->>text
GET http://{{host}}/{{native}}?select=id,text:payload->>text&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id,text:payload->>text&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# types case 10: select=id&payload=cs.{"items":[1]}
GET http://{{host}}/{{native}}?select=id&payload=cs.{"items":[1]}&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id&payload=cs.{"items":[1]}&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# types case 11: select=id&payload=cd.{"items":[1,null],"text":"á"}
GET http://{{host}}/{{native}}?select=id&payload=cd.{"items":[1,null],"text":"á"}&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id&payload=cd.{"items":[1,null],"text":"á"}&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# types case 12: select=id&payload=eq.null
GET http://{{host}}/{{native}}?select=id&payload=eq.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/{{foreign}}?select=id&payload=eq.null&order=id.nullslast
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# names: compare the independent native and foreign-backed relations.

GET http://{{host}}/native_a%C3%A7%C3%A3o?select=%22Identificador%22,%22nome%20%C3%A9%22,%22Pre%C3%A7o.R$%22&%22Identificador%22=lte.4&order=%22Identificador%22
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/fixture_a%C3%A7%C3%A3o?select=%22Identificador%22,%22nome%20%C3%A9%22,%22Pre%C3%A7o.R$%22&%22Identificador%22=lte.4&order=%22Identificador%22
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

GET http://{{host}}/native_a%C3%A7%C3%A3o?select=chave:%22Identificador%22,nome:%22nome%20%C3%A9%22&%22Identificador%22=eq.1
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/fixture_a%C3%A7%C3%A3o?select=chave:%22Identificador%22,nome:%22nome%20%C3%A9%22&%22Identificador%22=eq.1
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# views: compare the independent native and foreign-backed relations.

GET http://{{host}}/fixture_native_view?select=id,name,amount&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/fixture_view?select=id,name,amount&id=lte.4&order=id
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

GET http://{{host}}/fixture_native_nested?select=row_id,display_name,score&score=lt.0&order=row_id
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/fixture_nested?select=row_id,display_name,score&score=lt.0&order=row_id
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

GET http://{{host}}/fixture_native_nested?select=row_id,display_name&row_id=in.(1,2,3,4)&order=row_id.desc&limit=2
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/fixture_nested?select=row_id,display_name&row_id=in.(1,2,3,4)&order=row_id.desc&limit=2
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

# Removing SQL NULL properties is distinct from filtering rows.

GET http://{{host}}/{{native}}?select=id,amount,payload,stamp&id=eq.2
Authorization: Bearer {{token_all}}
Accept: application/vnd.pgrst.array+json;nulls=stripped

HTTP 200
[Captures]
reference: body
[Asserts]
jsonpath "$[0].id" == 2
jsonpath "$[0].amount" not exists
jsonpath "$[0].payload" not exists
jsonpath "$[0].stamp" not exists

GET http://{{host}}/{{foreign}}?select=id,amount,payload,stamp&id=eq.2
Authorization: Bearer {{token_all}}
Accept: application/vnd.pgrst.array+json;nulls=stripped

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$[0].id" == 2
jsonpath "$[0].amount" not exists
jsonpath "$[0].payload" not exists
jsonpath "$[0].stamp" not exists

GET http://{{host}}/{{native}}?select=id,amount,payload,stamp&id=eq.2
Authorization: Bearer {{token_all}}
Accept: application/vnd.pgrst.object+json;nulls=stripped

HTTP 200
[Captures]
reference: body
[Asserts]
jsonpath "$.id" == 2
jsonpath "$.amount" not exists
jsonpath "$.payload" not exists
jsonpath "$.stamp" not exists

GET http://{{host}}/{{foreign}}?select=id,amount,payload,stamp&id=eq.2
Authorization: Bearer {{token_all}}
Accept: application/vnd.pgrst.object+json;nulls=stripped

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$.id" == 2
jsonpath "$.amount" not exists
jsonpath "$.payload" not exists
jsonpath "$.stamp" not exists

GET http://{{host}}/{{foreign}}?id=in.(1,2)
Authorization: Bearer {{token_all}}
Accept: application/vnd.pgrst.object+json;nulls=stripped

HTTP 406
[Asserts]
jsonpath "$.code" == "PGRST116"

# Singular JSON requires exactly one row on both relations.

GET http://{{host}}/{{native}}?select=id&id=eq.1
Authorization: Bearer {{token_all}}
Accept: application/vnd.pgrst.object+json

HTTP 200
[Captures]
reference: body
[Asserts]
jsonpath "$.id" == 1

GET http://{{host}}/{{foreign}}?select=id&id=eq.1
Authorization: Bearer {{token_all}}
Accept: application/vnd.pgrst.object+json

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$.id" == 1

GET http://{{host}}/{{native}}?select=id&id=eq.0
Authorization: Bearer {{token_all}}
Accept: application/vnd.pgrst.object+json

HTTP 406
[Captures]
reference: body
[Asserts]
jsonpath "$.code" == "PGRST116"

GET http://{{host}}/{{foreign}}?select=id&id=eq.0
Authorization: Bearer {{token_all}}
Accept: application/vnd.pgrst.object+json

HTTP 406
[Asserts]
body == {{reference}}
jsonpath "$.code" == "PGRST116"

GET http://{{host}}/{{native}}?select=id&id=in.(1,2)
Authorization: Bearer {{token_all}}
Accept: application/vnd.pgrst.object+json

HTTP 406
[Captures]
reference: body
[Asserts]
jsonpath "$.code" == "PGRST116"

GET http://{{host}}/{{foreign}}?select=id&id=in.(1,2)
Authorization: Bearer {{token_all}}
Accept: application/vnd.pgrst.object+json

HTTP 406
[Asserts]
body == {{reference}}
jsonpath "$.code" == "PGRST116"
