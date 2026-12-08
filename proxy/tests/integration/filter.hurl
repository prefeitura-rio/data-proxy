# Forward native PostgREST syntax without a filter header.
GET http://{{host}}/default/test/echo?id=eq.42

HTTP 200
[Asserts]
jsonpath "$.args" == "id=eq.42"
jsonpath "$.filter" not exists

# Discard forged filter headers, with or without a native predicate.
GET http://{{host}}/default/test/echo?case=forged-none
X-DuckLake-Filter: {"where":"FALSE"}

HTTP 200
[Asserts]
jsonpath "$.args" == "case=forged-none"
jsonpath "$.filter" not exists

GET http://{{host}}/default/test/echo?id=eq.43
X-DuckLake-Filter: {"limit":1}

HTTP 200
[Asserts]
jsonpath "$.args" == "id=eq.43"
jsonpath "$.filter" not exists

GET http://{{host}}/default/test/echo?select=id,name&id=eq.1&order=id.desc&limit=5&offset=2

HTTP 200
[Asserts]
jsonpath "$.args" == "select=id,name&id=eq.1&order=id.desc&limit=5&offset=2"
jsonpath "$.filter" not exists

GET http://{{host}}/default/test/echo?select=id&limit=5
Prefer: count=exact

HTTP 200
[Asserts]
jsonpath "$.args" == "select=id&limit=5"
jsonpath "$.prefer" == "count=exact"
jsonpath "$.filter" not exists

# Syntax outside the old parser still reaches PostgREST unchanged.
GET http://{{host}}/default/test/echo?select=id&limit=5&name=fts.x

HTTP 200
[Asserts]
jsonpath "$.args" == "select=id&limit=5&name=fts.x"
jsonpath "$.filter" not exists
