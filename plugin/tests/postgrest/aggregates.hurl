# PostgREST 16.7 orders an aggregate response only by columns of the table, so the group key is the sort.
# Groups have distinct sizes, and the plan keeps remote aggregation with a local sort.
GET http://{{host}}/tally_reference?select=flag,n:count(),total:id.sum()&order=flag.nullslast

HTTP 200
[Captures]
reference: body

# The foreign table returns the same groups, sums and counts as the native table.
GET http://{{host}}/tally_rows?select=flag,n:count(),total:id.sum()&order=flag.nullslast

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$" count == 3
jsonpath "$[0].n" == 3
jsonpath "$[0].total" == 30
jsonpath "$[1].n" == 5
jsonpath "$[1].total" == 10
jsonpath "$[2].n" == 1

# The plan keeps the aggregate in DuckDB over complete groups and sorts locally.
GET http://{{host}}/tally_rows?select=flag,n:count(),total:id.sum()&order=flag.nullslast
Accept: application/vnd.pgrst.plan+json

HTTP 200
[Asserts]
body contains "DuckDB; complete groups"
body contains "Sort"

# The sort and the page run after complete groups. Page past the first group with an exact total.
GET http://{{host}}/tally_reference?select=flag,total:id.sum()&order=flag.desc.nullsfirst&limit=1&offset=1
Prefer: count=exact

HTTP 206
[Captures]
reference: body
reference_range: header "Content-Range"

# The foreign table returns the same page of groups, and the same Content-Range, as the native table.
GET http://{{host}}/tally_rows?select=flag,total:id.sum()&order=flag.desc.nullsfirst&limit=1&offset=1
Prefer: count=exact

HTTP 206
[Asserts]
body == {{reference}}
header "Content-Range" == {{reference_range}}
jsonpath "$" count == 1

# An offset beyond the last group is a range error with the exact group total, as on a native table.
GET http://{{host}}/tally_reference?select=flag,n:count()&order=flag.nullslast&limit=2&offset=10
Prefer: count=exact

HTTP 416
[Captures]
reference: body
reference_range: header "Content-Range"

# The foreign table returns the same range error, and the same group total, as the native table.
GET http://{{host}}/tally_rows?select=flag,n:count()&order=flag.nullslast&limit=2&offset=10
Prefer: count=exact

HTTP 416
[Asserts]
body == {{reference}}
header "Content-Range" == {{reference_range}}
jsonpath "$.code" == "PGRST103"

# A filter before grouping keeps the groups correct, and a filter that removes every row returns no group.
GET http://{{host}}/tally_reference?select=flag,n:count(),total:id.sum()&id=gte.10&order=flag.nullslast

HTTP 200
[Captures]
reference: body

# The foreign table returns the same filtered groups as the native table.
GET http://{{host}}/tally_rows?select=flag,n:count(),total:id.sum()&id=gte.10&order=flag.nullslast

HTTP 200
[Asserts]
body == {{reference}}

# The plan keeps the aggregate in DuckDB and passes the id filter as complete aggregate input.
GET http://{{host}}/tally_rows?select=flag,n:count(),total:id.sum()&id=gte.10&order=flag.nullslast
Accept: application/vnd.pgrst.plan+json

HTTP 200
[Asserts]
body contains "DuckDB; complete groups"
body contains "complete remote aggregate input"

# A filter that removes every row returns no group on the native table.
GET http://{{host}}/tally_reference?select=flag,n:count()&id=gt.1000&order=flag

HTTP 200
[Captures]
reference: body

# A filter that removes every row returns no group on the foreign table.
GET http://{{host}}/tally_rows?select=flag,n:count()&id=gt.1000&order=flag

HTTP 200
[Asserts]
body == {{reference}}
body == "[]"

# Two keys sort the groups and the whole-row count sees the NULL ids that count(id) skips.
GET http://{{host}}/tally_reference?select=flag,rows:count(),ids:id.count()&order=flag.nullslast

HTTP 200
[Captures]
reference: body

# The foreign table counts rows and non-NULL ids as the native table does.
GET http://{{host}}/tally_rows?select=flag,rows:count(),ids:id.count()&order=flag.nullslast

HTTP 200
[Asserts]
body == {{reference}}
jsonpath "$[0].rows" == 3
jsonpath "$[0].ids" == 2
jsonpath "$[1].rows" == 5
jsonpath "$[1].ids" == 4
