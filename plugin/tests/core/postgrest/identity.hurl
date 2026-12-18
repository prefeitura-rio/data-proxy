# The test secret of PostgREST signs these two tokens. scripts/plugin.nu sets PGRST_JWT_SECRET to the same value, and the pool
# holds one connection, so every request below reuses that connection. Each token has the role plugin_http and one sub.

# Subject a sees only rows that carry a.
GET http://{{host}}/who?select=owner&order=id
Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJyb2xlIjoicGx1Z2luX2h0dHAiLCJzdWIiOiJhIn0.StAD821fZBrVVrHl3qdFGO7geVFFF1oT3SdBlYhbAR4

HTTP 200
[Asserts]
jsonpath "$" count == 2
jsonpath "$[0].owner" == "a"
jsonpath "$[1].owner" == "a"

# Subject b reuses the connection and sees only rows that carry b.
GET http://{{host}}/who?select=owner&order=id
Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJyb2xlIjoicGx1Z2luX2h0dHAiLCJzdWIiOiJiIn0.3WmcPaLRtRgqVtVOan7vD2LdAVXicNz_vqY_O_3cP68

HTTP 200
[Asserts]
jsonpath "$" count == 2
jsonpath "$[0].owner" == "b"
jsonpath "$[1].owner" == "b"

# Subject a again sees a, so the claim of b did not stay on the connection.
GET http://{{host}}/who?select=owner&order=id
Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJyb2xlIjoicGx1Z2luX2h0dHAiLCJzdWIiOiJhIn0.StAD821fZBrVVrHl3qdFGO7geVFFF1oT3SdBlYhbAR4

HTTP 200
[Asserts]
jsonpath "$[0].owner" == "a"
jsonpath "$[1].owner" == "a"

# A request with no token sees a NULL subject, so the claim of a did not stay on the connection.
GET http://{{host}}/who?select=owner&order=id

HTTP 200
[Asserts]
jsonpath "$" count == 2
jsonpath "$[0].owner" == null
jsonpath "$[1].owner" == null

# A request that filters on the foreign table also keeps the subject: a plan from one subject does not serve another.
GET http://{{host}}/who?select=owner&id=eq.2
Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJyb2xlIjoicGx1Z2luX2h0dHAiLCJzdWIiOiJiIn0.3WmcPaLRtRgqVtVOan7vD2LdAVXicNz_vqY_O_3cP68

HTTP 200
[Asserts]
jsonpath "$" count == 1
jsonpath "$[0].owner" == "b"

# A token with a wrong signature is refused, and the connection stays usable.
GET http://{{host}}/who?select=owner
Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJyb2xlIjoicGx1Z2luX2h0dHAiLCJzdWIiOiJhIn0.StAD821fZBrVVrHl3qdFGO7geVFFF1oT3SdBlYhbAR4x

HTTP 401

# The next request with a valid token still works on the same connection.
GET http://{{host}}/who?select=owner&order=id
Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJyb2xlIjoicGx1Z2luX2h0dHAiLCJzdWIiOiJiIn0.3WmcPaLRtRgqVtVOan7vD2LdAVXicNz_vqY_O_3cP68

HTTP 200
[Asserts]
jsonpath "$[0].owner" == "b"
