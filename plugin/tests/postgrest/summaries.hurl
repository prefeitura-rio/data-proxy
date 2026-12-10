# The minimum and maximum of a date matches the native table.
GET http://{{host}}/summary_reference?select=lo:day.min(),hi:day.max()

HTTP 200
[Captures]
reference: body

# The foreign table returns the same result as the native table.
GET http://{{host}}/summary_rows?select=lo:day.min(),hi:day.max()

HTTP 200
[Asserts]
body == {{reference}}

# The minimum and maximum of a timestamptz matches the native table.
GET http://{{host}}/summary_reference?select=lo:at.min(),hi:at.max()

HTTP 200
[Captures]
reference: body

# The foreign table returns the same result as the native table.
GET http://{{host}}/summary_rows?select=lo:at.min(),hi:at.max()

HTTP 200
[Asserts]
body == {{reference}}

# The minimum and maximum of a C text column matches the native table.
GET http://{{host}}/summary_reference?select=lo:code.min(),hi:code.max()

HTTP 200
[Captures]
reference: body

# The foreign table returns the same result as the native table.
GET http://{{host}}/summary_rows?select=lo:code.min(),hi:code.max()

HTTP 200
[Asserts]
body == {{reference}}

# The sum, average, minimum and maximum of a numeric matches the native table.
GET http://{{host}}/summary_reference?select=s:amount.sum(),a:amount.avg(),lo:amount.min(),hi:amount.max()

HTTP 200
[Captures]
reference: body

# The foreign table returns the same result as the native table.
GET http://{{host}}/summary_rows?select=s:amount.sum(),a:amount.avg(),lo:amount.min(),hi:amount.max()

HTTP 200
[Asserts]
body == {{reference}}

# A count of each type matches the native table.
GET http://{{host}}/summary_reference?select=a:day.count(),b:at.count(),c:code.count(),d:amount.count()

HTTP 200
[Captures]
reference: body

# The foreign table returns the same result as the native table.
GET http://{{host}}/summary_rows?select=a:day.count(),b:at.count(),c:code.count(),d:amount.count()

HTTP 200
[Asserts]
body == {{reference}}

# A text group key with a NULL group matches the native table.
GET http://{{host}}/summary_reference?select=code,n:count()&order=code.nullslast

HTTP 200
[Captures]
reference: body

# The foreign table returns the same result as the native table.
GET http://{{host}}/summary_rows?select=code,n:count()&order=code.nullslast

HTTP 200
[Asserts]
body == {{reference}}

# A numeric group key with a NULL group matches the native table.
GET http://{{host}}/summary_reference?select=amount,n:count()&order=amount.nullslast

HTTP 200
[Captures]
reference: body

# The foreign table returns the same result as the native table.
GET http://{{host}}/summary_rows?select=amount,n:count()&order=amount.nullslast

HTTP 200
[Asserts]
body == {{reference}}

# A date group key with a maximum per group matches the native table.
GET http://{{host}}/summary_reference?select=day,hi:at.max()&order=day.nullslast

HTTP 200
[Captures]
reference: body

# The foreign table returns the same result as the native table.
GET http://{{host}}/summary_rows?select=day,hi:at.max()&order=day.nullslast

HTTP 200
[Asserts]
body == {{reference}}

# A timestamptz group key matches the native table.
GET http://{{host}}/summary_reference?select=at,n:count()&order=at.nullslast

HTTP 200
[Captures]
reference: body

# The foreign table returns the same result as the native table.
GET http://{{host}}/summary_rows?select=at,n:count()&order=at.nullslast

HTTP 200
[Asserts]
body == {{reference}}

# The plan runs the aggregate in DuckDB over complete groups.
GET http://{{host}}/summary_rows?select=lo:day.min(),hi:day.max()
Accept: application/vnd.pgrst.plan+json

HTTP 200
[Asserts]
body contains "DuckDB; complete groups"
