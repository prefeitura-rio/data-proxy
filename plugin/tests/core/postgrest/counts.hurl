# Planned counts expose the public foreign-table estimate.
GET http://{{host}}/rows?select=id&limit=2
Prefer: count=planned

HTTP 206
Content-Range: 0-1/1000
Preference-Applied: count=planned

# Empty results do not make a public planned estimate exact.
GET http://{{host}}/rows?select=id&id=eq.0
Prefer: count=planned

HTTP 206
Preference-Applied: count=planned
[Asserts]
header "Content-Range" endsWith "/1000"
body == "[]"

# Estimated counts remain approximate above the PostgREST row cap.
GET http://{{host}}/rows?select=id&limit=2
Prefer: count=estimated

HTTP 206
Content-Range: 0-1/1001
Preference-Applied: count=estimated

# An estimated count under the PostgREST row cap falls back to the exact count.
GET http://{{host}}/rows?select=id&id=eq.1
Prefer: count=estimated

HTTP 200
Content-Range: 0-0/1
Preference-Applied: count=estimated

# An estimated count under the row cap is exact for an empty result.
GET http://{{host}}/rows?select=id&id=eq.0
Prefer: count=estimated

HTTP 200
Preference-Applied: count=estimated
[Asserts]
header "Content-Range" endsWith "/0"
body == "[]"

# An exact count reports the true total of 2,107 rows.
GET http://{{host}}/rows?select=id&limit=2
Prefer: count=exact

HTTP 206
Content-Range: 0-1/2107
Preference-Applied: count=exact

# HEAD with an exact count returns the total and no body.
HEAD http://{{host}}/rows?select=id&limit=2
Prefer: count=exact

HTTP 206
Content-Range: 0-1/2107
Preference-Applied: count=exact
[Asserts]
body == ""

# An exact count with an offset reports the range and the true total.
GET http://{{host}}/rows?select=id&order=id&offset=1000&limit=2
Prefer: count=exact

HTTP 206
Content-Range: 1000-1001/2107
Preference-Applied: count=exact

# An exact count with a Range header reports the requested range and the true total.
GET http://{{host}}/rows?select=id&order=id
Range: 1-2
Prefer: count=exact

HTTP 206
Content-Range: 1-2/2107
Preference-Applied: count=exact
