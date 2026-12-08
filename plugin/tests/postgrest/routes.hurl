# The removed /rpc/agg route returns 404 and PGRST202.
GET http://{{host}}/rpc/agg?table=rows

HTTP 404
[Asserts]
jsonpath "$.code" == "PGRST202"

# The removed /rpc/hll route returns 404 and PGRST202.
GET http://{{host}}/rpc/hll?table=rows&column=id

HTTP 404
[Asserts]
jsonpath "$.code" == "PGRST202"

# The removed per-table function route returns 404 and PGRST202.
GET http://{{host}}/rpc/rows_fn

HTTP 404
[Asserts]
jsonpath "$.code" == "PGRST202"
