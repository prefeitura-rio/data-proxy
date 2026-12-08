# Aggregate selects use the table endpoint, never a legacy RPC.
GET http://{{host}}/default/test/agg_ok?select=grp,n:qty.sum()&unit=eq.u1

HTTP 200
X-Cache: MISS
[Asserts]
jsonpath "$.upstream" == "postgrest"
jsonpath "$.n" == 1

GET http://{{host}}/default/test/agg_ok?select=grp,n:qty.sum()&unit=eq.u1

HTTP 200
X-Cache: HIT
[Asserts]
jsonpath "$.n" == 1

# Partial native responses retain their status and range, and never enter the cache.
GET http://{{host}}/default/test/agg_cap?select=grp,n:qty.sum()

HTTP 206
Content-Range: 0-1/*
X-Cache: MISS
[Asserts]
jsonpath "$" count == 2
jsonpath "$[0].via" == "table"

GET http://{{host}}/default/test/agg_cap?select=grp,n:qty.sum()

HTTP 206
X-Cache: MISS

GET http://{{host}}/default/test/agg_null?select=grp,n:qty.sum()

HTTP 200
[Asserts]
jsonpath "$.upstream" == "postgrest"

GET http://{{host}}/default/test/agg_gone?select=grp,n:qty.sum()

HTTP 200
[Asserts]
jsonpath "$.upstream" == "postgrest"

# Aliases, ordering and pagination remain in the original query string.
GET http://{{host}}/default/test/echo?select=grupo:grp,n:qty.sum()&order=grp.desc.nullslast&limit=3&offset=1

HTTP 200
[Asserts]
jsonpath "$.args" == "select=grupo:grp,n:qty.sum()&order=grp.desc.nullslast&limit=3&offset=1"
jsonpath "$.filter" not exists

GET http://{{host}}/default/test/agg_ok?select=grp,n:qty.sum()&order=qty

HTTP 200
[Asserts]
jsonpath "$.upstream" == "postgrest"

GET http://{{host}}/default/test/agg_ok?select=grp,n:qty.sum()&case=csv
Accept: text/csv

HTTP 200
[Asserts]
jsonpath "$.upstream" == "postgrest"

POST http://{{host}}/default/test/agg_ok?select=grp,n:qty.sum()
Content-Type: application/json
{"a":1}

HTTP 200
[Asserts]
jsonpath "$.upstream" == "postgrest"

# The upstream fixture returns distinct native totals for each preference.
GET http://{{host}}/default/test/counted?select=id&limit=5
Prefer: count=planned

HTTP 206
Content-Range: 0-4/1000
Preference-Applied: count=planned
[Asserts]
jsonpath "$[0].prefer" == "count=planned"

GET http://{{host}}/default/test/counted?select=id&limit=5&id=gt.0
Prefer: count=estimated

HTTP 206
Content-Range: 0-4/1001
Preference-Applied: count=estimated
[Asserts]
jsonpath "$[0].prefer" == "count=estimated"

GET http://{{host}}/default/test/counted?select=id&limit=5&id=gt.1
Prefer: count=exact

HTTP 206
Content-Range: 0-4/60
Preference-Applied: count=exact
[Asserts]
jsonpath "$[0].prefer" == "count=exact"

# Complete count responses retain their metadata on a cache hit.
GET http://{{host}}/default/test/counted?select=id&id=gt.2
Prefer: count=planned

HTTP 200
Content-Range: 0-4/1000
Preference-Applied: count=planned
X-Cache: MISS

GET http://{{host}}/default/test/counted?select=id&id=gt.2
Prefer: count=planned

HTTP 200
Content-Range: 0-4/1000
Preference-Applied: count=planned
X-Cache: HIT

GET http://{{host}}/default/test/rpc/agg?table=agg_ok

HTTP 404
