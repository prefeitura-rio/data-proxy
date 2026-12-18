# The policy of api.policy_rows keeps the rows whose unit is in the units claim. The pool holds one connection, so every
# request below reuses it, and the plugin evaluates the policy function again at the start of each scan.

# Units a: two rows.
GET http://{{host}}/policy_rows?select=id,unit&order=id
Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJyb2xlIjoicGx1Z2luX2h0dHAiLCJ1bml0cyI6ImEifQ.pzZy4DUW8q3BsmOzUD6RRlFQNirzO1FNxXoT2SPnW4M

HTTP 200
[Asserts]
jsonpath "$" count == 2
jsonpath "$[0].unit" == "a"
jsonpath "$[1].unit" == "a"

# Units b on the same connection: two rows of b, and none of a.
GET http://{{host}}/policy_rows?select=id,unit&order=id
Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJyb2xlIjoicGx1Z2luX2h0dHAiLCJ1bml0cyI6ImIifQ.RPvUbn8H3xNAYoYEOGAPkPPGtFzgeKO8dWqX5jhlf7U

HTTP 200
[Asserts]
jsonpath "$" count == 2
jsonpath "$[0].id" == 3
jsonpath "$[1].id" == 5

# Units b and c: three rows.
GET http://{{host}}/policy_rows?select=id&order=id
Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJyb2xlIjoicGx1Z2luX2h0dHAiLCJ1bml0cyI6ImIsYyJ9.ZST8WsYTdR8r9741yGrx6qlCtaBgBOCpoJ1kA0whOys

HTTP 200
[Asserts]
jsonpath "$" count == 3
jsonpath "$[0].id" == 3
jsonpath "$[1].id" == 4
jsonpath "$[2].id" == 5

# Units a again: the claim of b did not stay on the connection.
GET http://{{host}}/policy_rows?select=id&order=id
Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJyb2xlIjoicGx1Z2luX2h0dHAiLCJ1bml0cyI6ImEifQ.pzZy4DUW8q3BsmOzUD6RRlFQNirzO1FNxXoT2SPnW4M

HTTP 200
[Asserts]
jsonpath "$" count == 2
jsonpath "$[0].id" == 1
jsonpath "$[1].id" == 2

# A unit that no row holds: no row.
GET http://{{host}}/policy_rows?select=id
Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJyb2xlIjoicGx1Z2luX2h0dHAiLCJ1bml0cyI6IngifQ.Wtx-ASsRomMOe3jh9v2TIrm8HIUFo82xsB8VE1rxGco

HTTP 200
[Asserts]
jsonpath "$" count == 0

# A request with no units claim sees no row.
GET http://{{host}}/policy_rows?select=id

HTTP 200
[Asserts]
jsonpath "$" count == 0

# A user filter and the policy together: the user filter pushes beside the policy.
GET http://{{host}}/policy_rows?select=id&id=gt.1&order=id
Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJyb2xlIjoicGx1Z2luX2h0dHAiLCJ1bml0cyI6ImEifQ.pzZy4DUW8q3BsmOzUD6RRlFQNirzO1FNxXoT2SPnW4M

HTTP 200
[Asserts]
jsonpath "$" count == 1
jsonpath "$[0].id" == 2
