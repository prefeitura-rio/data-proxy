# Compare foreign-table results with the same query over a native table.
GET http://{{host}}/reference?select=id,flag,name,amount,payload,stamp&id=in.(1,2,3,4)&order=id.desc&limit=3&offset=1

HTTP 200
[Captures]
reference: body

GET http://{{host}}/rows?select=id,flag,name,amount,payload,stamp&id=in.(1,2,3,4)&order=id.desc&limit=3&offset=1

HTTP 200
[Asserts]
body == {{reference}}

GET http://{{host}}/reference?select=id,text:payload->>text&or=(amount.is.null,amount.lt.0)&id=lt.10&order=id

HTTP 200
[Captures]
reference: body

GET http://{{host}}/rows?select=id,text:payload->>text&or=(amount.is.null,amount.lt.0)&id=lt.10&order=id

HTTP 200
[Asserts]
body == {{reference}}

# CSV and single-object JSON retain native PostgreSQL representation.
GET http://{{host}}/reference?id=in.(1,2,3,4)&order=id
Accept: text/csv

HTTP 200
[Captures]
reference: body

GET http://{{host}}/rows?id=in.(1,2,3,4)&order=id
Accept: text/csv

HTTP 200
[Asserts]
header "Content-Type" startsWith "text/csv"
body == {{reference}}

GET http://{{host}}/reference?id=eq.1
Accept: application/vnd.pgrst.object+json

HTTP 200
[Captures]
reference: body

GET http://{{host}}/rows?id=eq.1
Accept: application/vnd.pgrst.object+json

HTTP 200
[Asserts]
body == {{reference}}

# Grouping and numeric aggregation execute over complete foreign input.
GET http://{{host}}/reference?select=flag,n:count(),total:amount.sum()&order=flag

HTTP 200
[Captures]
reference: body

GET http://{{host}}/rows?select=flag,n:count(),total:amount.sum()&order=flag

HTTP 200
[Asserts]
body == {{reference}}

# There are 2,100 distinct groups. Compare all three pages beyond the 1,000-row cap.
GET http://{{host}}/reference?select=id,n:count()&id=gte.10001&id=lte.12100&order=id&limit=1000

HTTP 200
[Captures]
reference: body

GET http://{{host}}/rows?select=id,n:count()&id=gte.10001&id=lte.12100&order=id&limit=1000

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$" count == 1000

GET http://{{host}}/reference?select=id,n:count()&id=gte.10001&id=lte.12100&order=id&limit=1000&offset=1000

HTTP 200
[Captures]
reference: body

GET http://{{host}}/rows?select=id,n:count()&id=gte.10001&id=lte.12100&order=id&limit=1000&offset=1000

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$" count == 1000

GET http://{{host}}/reference?select=id,n:count()&id=gte.10001&id=lte.12100&order=id&limit=1000&offset=2000

HTTP 200
[Captures]
reference: body

GET http://{{host}}/rows?select=id,n:count()&id=gte.10001&id=lte.12100&order=id&limit=1000&offset=2000

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$" count == 100

GET http://{{host}}/rows?id=eq.0

HTTP 200
[Asserts]
body == "[]"

GET http://{{host}}/rows?id=eq.0
Accept: application/vnd.pgrst.object+json

HTTP 406
[Asserts]
jsonpath "$.code" == "PGRST116"

# Whole-row counts include an all-NULL row, unlike count(id).
GET http://{{host}}/count_reference?select=n:count(),ids:id.count()

HTTP 200
[Captures]
reference: body
[Asserts]
jsonpath "$[0].n" == 3
jsonpath "$[0].ids" == 1

GET http://{{host}}/count_rows?select=n:count(),ids:id.count()

HTTP 200
[Asserts]
body == {{reference}}

GET http://{{host}}/count_rows?select=n:count()
Accept: application/vnd.pgrst.plan+json

HTTP 200
[Asserts]
body contains "DuckDB; complete groups"

GET http://{{host}}/count_reference?select=flag,n:count(),total:id.sum()&order=flag.nullslast

HTTP 200
[Captures]
reference: body

GET http://{{host}}/count_rows?select=flag,n:count(),total:id.sum()&order=flag.nullslast

HTTP 200
[Asserts]
body == {{reference}}

GET http://{{host}}/count_rows?select=flag,n:count(),total:id.sum()&order=flag.nullslast
Accept: application/vnd.pgrst.plan+json

HTTP 200
[Asserts]
body contains "DuckDB; complete groups"

GET http://{{host}}/count_reference?select=n:count(),total:id.sum()

HTTP 200
[Captures]
reference: body

GET http://{{host}}/count_rows?select=n:count(),total:id.sum()

HTTP 200
[Asserts]
body == {{reference}}

# Exact-count pagination counts complete groups, not only the requested page.
GET http://{{host}}/count_reference?select=flag,n:count()&order=flag.nullslast&limit=1&offset=1
Prefer: count=exact

HTTP 206
[Captures]
reference: body
reference_range: header "Content-Range"

GET http://{{host}}/count_rows?select=flag,n:count()&order=flag.nullslast&limit=1&offset=1
Prefer: count=exact

HTTP 206
[Asserts]
body == {{reference}}
header "Content-Range" == {{reference_range}}

# An unsupported input predicate keeps the entire aggregate local.
GET http://{{host}}/count_reference?select=n:count()&label=eq.absent

HTTP 200
[Captures]
reference: body
[Asserts]
jsonpath "$[0].n" == 0

GET http://{{host}}/count_rows?select=n:count()&label=eq.absent

HTTP 200
[Asserts]
body == {{reference}}

GET http://{{host}}/count_rows?select=n:count()&label=eq.absent
Accept: application/vnd.pgrst.plan+json

HTTP 200
[Asserts]
body not contains "DuckDB; complete groups"
