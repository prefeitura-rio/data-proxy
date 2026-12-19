# Stable plan invariants, not native-table cost estimates.
GET http://{{host}}/{{foreign}}?select=id&id=gte.1&order=id.desc
Authorization: Bearer {{token_all}}
Accept: application/vnd.pgrst.plan+json;options=verbose

HTTP 200
[Asserts]
body contains "Foreign Scan"
body contains "Sort"
body not contains "pg_data_proxy request"
