# Compare foreign-table results with the same query over a native table.
GET http://{{host}}/reference?select=id,flag,name,amount,payload,stamp&id=in.(1,2,3,4)&order=id.desc&limit=3&offset=1

HTTP 200
[Captures]
reference: body

# The foreign table returns the same page, order and columns as the native table.
GET http://{{host}}/rows?select=id,flag,name,amount,payload,stamp&id=in.(1,2,3,4)&order=id.desc&limit=3&offset=1

HTTP 200
[Asserts]
body == {{reference}}

# A path into jsonb and an OR filter on a NULL column match the native table.
GET http://{{host}}/reference?select=id,text:payload->>text&or=(amount.is.null,amount.lt.0)&id=lt.10&order=id

HTTP 200
[Captures]
reference: body

# The foreign table returns the same path values and OR filter result as the native table.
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

# The foreign table returns the same CSV as the native table.
GET http://{{host}}/rows?id=in.(1,2,3,4)&order=id
Accept: text/csv

HTTP 200
[Asserts]
header "Content-Type" startsWith "text/csv"
body == {{reference}}

# A single-object JSON request on the native table returns one row.
GET http://{{host}}/reference?id=eq.1
Accept: application/vnd.pgrst.object+json

HTTP 200
[Captures]
reference: body

# The foreign table returns the same single object as the native table.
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

# The foreign table returns the same groups and sums as the native table.
GET http://{{host}}/rows?select=flag,n:count(),total:amount.sum()&order=flag

HTTP 200
[Asserts]
body == {{reference}}

# There are 2,100 distinct groups. Compare all three pages beyond the 1,000-row cap.
GET http://{{host}}/reference?select=id,n:count()&id=gte.10001&id=lte.12100&order=id&limit=1000

HTTP 200
[Captures]
reference: body

# The foreign table returns the first page of 1,000 groups as the native table does.
GET http://{{host}}/rows?select=id,n:count()&id=gte.10001&id=lte.12100&order=id&limit=1000

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$" count == 1000

# The native table returns the second page of 1,000 groups.
GET http://{{host}}/reference?select=id,n:count()&id=gte.10001&id=lte.12100&order=id&limit=1000&offset=1000

HTTP 200
[Captures]
reference: body

# The foreign table returns the same second page of 1,000 groups.
GET http://{{host}}/rows?select=id,n:count()&id=gte.10001&id=lte.12100&order=id&limit=1000&offset=1000

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$" count == 1000

# The native table returns the last page of 100 groups.
GET http://{{host}}/reference?select=id,n:count()&id=gte.10001&id=lte.12100&order=id&limit=1000&offset=2000

HTTP 200
[Captures]
reference: body

# The foreign table returns the same last page of 100 groups.
GET http://{{host}}/rows?select=id,n:count()&id=gte.10001&id=lte.12100&order=id&limit=1000&offset=2000

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$" count == 100

# An empty result is an empty array.
GET http://{{host}}/rows?id=eq.0

HTTP 200
[Asserts]
body == "[]"

# A single-object request with no row returns 406 and PGRST116.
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

# The foreign table counts the same rows and non-NULL ids as the native table.
GET http://{{host}}/count_rows?select=n:count(),ids:id.count()

HTTP 200
[Asserts]
body == {{reference}}

# The plan keeps a whole-row count in DuckDB over complete groups.
GET http://{{host}}/count_rows?select=n:count()
Accept: application/vnd.pgrst.plan+json

HTTP 200
[Asserts]
body contains "DuckDB; complete groups"

# The native table groups by flag with a count and a sum.
GET http://{{host}}/count_reference?select=flag,n:count(),total:id.sum()&order=flag.nullslast

HTTP 200
[Captures]
reference: body

# The foreign table returns the same groups as the native table.
GET http://{{host}}/count_rows?select=flag,n:count(),total:id.sum()&order=flag.nullslast

HTTP 200
[Asserts]
body == {{reference}}

# The plan keeps the grouped count in DuckDB over complete groups.
GET http://{{host}}/count_rows?select=flag,n:count(),total:id.sum()&order=flag.nullslast
Accept: application/vnd.pgrst.plan+json

HTTP 200
[Asserts]
body contains "DuckDB; complete groups"

# The native table counts and sums with no group key.
GET http://{{host}}/count_reference?select=n:count(),total:id.sum()

HTTP 200
[Captures]
reference: body

# The foreign table returns the same ungrouped count and sum as the native table.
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

# The foreign table returns the same page and Content-Range as the native table.
GET http://{{host}}/count_rows?select=flag,n:count()&order=flag.nullslast&limit=1&offset=1
Prefer: count=exact

HTTP 206
[Asserts]
body == {{reference}}
header "Content-Range" == {{reference_range}}

# An input predicate that the protocol does not carry (a Boolean range) keeps the entire aggregate local.
GET http://{{host}}/count_reference?select=n:count()&flag=gt.true

HTTP 200
[Captures]
reference: body
[Asserts]
jsonpath "$[0].n" == 0

# The foreign table returns the same empty count as the native table.
GET http://{{host}}/count_rows?select=n:count()&flag=gt.true

HTTP 200
[Asserts]
body == {{reference}}

# The plan keeps the aggregate local, so it shows no DuckDB aggregation.
GET http://{{host}}/count_rows?select=n:count()&flag=gt.true
Accept: application/vnd.pgrst.plan+json

HTTP 200
[Asserts]
body not contains "DuckDB; complete groups"
