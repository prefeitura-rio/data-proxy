# The serving role carries a nonzero statement_timeout. A value of 0 means no limit, and that must fail here.
GET http://{{host}}/rpc/effective_timeout

HTTP 200
[Asserts]
jsonpath "$" == "2s"
jsonpath "$" != "0"

# A scan over a reader that outlives the timeout ends with the native timeout error.
GET http://{{host}}/slow_rows?select=id

HTTP 500
[Asserts]
jsonpath "$.code" == "57014"

# An exact count over the same reader obeys the same timeout. The plugin adds no cap and no bypass.
GET http://{{host}}/slow_rows?select=id&limit=1
Prefer: count=exact

HTTP 500
[Asserts]
jsonpath "$.code" == "57014"

# An aggregate over the same table obeys the timeout too.
GET http://{{host}}/slow_rows?select=n:count()

HTTP 500
[Asserts]
jsonpath "$.code" == "57014"

# The one pooled connection works after the cancels.
GET http://{{host}}/rows?select=id&limit=1

HTTP 200
[Asserts]
jsonpath "$" count == 1
