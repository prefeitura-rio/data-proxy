# A read miss crosses to PostgREST, forwards the allowlisted header, and stores the answer.
GET http://{{host}}/default/test/people?case=miss
Authorization: Bearer h.eyJzdWIiOiJmb3J3YXJkIiwicHJvamVjdCI6ImRlZmF1bHQiLCJzY2hlbWFzIjpbInRlc3QiXX0.s

HTTP 200
X-Cache: MISS
X-Source: ducklake
[Asserts]
jsonpath "$.upstream" == "postgrest"
jsonpath "$.n" == 1
jsonpath "$.auth" == "Bearer h.eyJzdWIiOiJmb3J3YXJkIiwicHJvamVjdCI6ImRlZmF1bHQiLCJzY2hlbWFzIjpbInRlc3QiXX0.s"

# Repeated list headers remain valid, including the filter and cache path.
GET http://{{host}}/default/test/people?case=repeated-accept&limit=2
Accept: application/json
Accept: text/csv

HTTP 200
[Asserts]
jsonpath "$.upstream" == "postgrest"

# Repeated list preferences remain unchanged.
GET http://{{host}}/default/test/echo?limit=2&id=eq.1
Prefer: count=exact
Prefer: tx=commit

HTTP 200
[Asserts]
jsonpath "$.args" == "limit=2&id=eq.1"
jsonpath "$.prefer" == "count=exact, tx=commit"
jsonpath "$.filter" not exists

# Repeated singleton headers never reach upstream routing or the cache.
GET http://{{host}}/default/test/people?case=repeated-profile
Accept-Profile: default__test
Accept-Profile: console

HTTP 400
[Asserts]
jsonpath "$.error" == "Repeated singleton header"

GET http://{{host}}/default/test/people?case=repeated-snapshot
X-DuckLake-Snapshot: 1
X-DuckLake-Snapshot: 2

HTTP 400
[Asserts]
jsonpath "$.error" == "Repeated singleton header"

# A refused authorization array must not change either user's cached answer.
GET http://{{host}}/default/test/people?case=repeated-auth-isolation
Authorization: Bearer h.eyJzdWIiOiJoZWFkZXItYWxpY2UiLCJwcm9qZWN0IjoiZGVmYXVsdCIsInNjaGVtYXMiOltdfQ.s

HTTP 200
X-Cache: MISS
[Asserts]
jsonpath "$.auth" == "Bearer h.eyJzdWIiOiJoZWFkZXItYWxpY2UiLCJwcm9qZWN0IjoiZGVmYXVsdCIsInNjaGVtYXMiOltdfQ.s"
jsonpath "$.n" == 1

GET http://{{host}}/default/test/people?case=repeated-auth-isolation
Authorization: Bearer h.eyJzdWIiOiJoZWFkZXItYWxpY2UiLCJwcm9qZWN0IjoiZGVmYXVsdCIsInNjaGVtYXMiOltdfQ.s
Authorization: Bearer h.eyJzdWIiOiJoZWFkZXItYm9iIiwicHJvamVjdCI6ImRlZmF1bHQiLCJzY2hlbWFzIjpbXX0.s

HTTP 400

GET http://{{host}}/default/test/people?case=repeated-auth-isolation
Authorization: Bearer h.eyJzdWIiOiJoZWFkZXItYm9iIiwicHJvamVjdCI6ImRlZmF1bHQiLCJzY2hlbWFzIjpbXX0.s

HTTP 200
X-Cache: MISS
[Asserts]
jsonpath "$.auth" == "Bearer h.eyJzdWIiOiJoZWFkZXItYm9iIiwicHJvamVjdCI6ImRlZmF1bHQiLCJzY2hlbWFzIjpbXX0.s"
jsonpath "$.n" == 2

GET http://{{host}}/default/test/people?case=repeated-auth-isolation
Authorization: Bearer h.eyJzdWIiOiJoZWFkZXItYWxpY2UiLCJwcm9qZWN0IjoiZGVmYXVsdCIsInNjaGVtYXMiOltdfQ.s

HTTP 200
X-Cache: HIT
[Asserts]
jsonpath "$.auth" == "Bearer h.eyJzdWIiOiJoZWFkZXItYWxpY2UiLCJwcm9qZWN0IjoiZGVmYXVsdCIsInNjaGVtYXMiOltdfQ.s"
jsonpath "$.n" == 1
