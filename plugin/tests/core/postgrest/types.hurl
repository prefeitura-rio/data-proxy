# values: compare identical SQL through native and foreign relations.
GET http://{{host}}/typed_reference?select=*&order=id

HTTP 200
[Captures]
reference: body

# values: the foreign table returns every column as the native table does.
GET http://{{host}}/typed?select=*&order=id

HTTP 200
[Asserts]
body == {{reference}}

# ordering: compare identical SQL through native and foreign relations.
GET http://{{host}}/typed_reference?select=id,n,d,day,ts,tz,t&order=n.nullsfirst,d.desc,day,ts,tz,t

HTTP 200
[Captures]
reference: body

# ordering: the foreign table orders by every type as the native table does.
GET http://{{host}}/typed?select=id,n,d,day,ts,tz,t&order=n.nullsfirst,d.desc,day,ts,tz,t

HTTP 200
[Asserts]
body == {{reference}}

# numeric: compare identical SQL through native and foreign relations.
GET http://{{host}}/typed_reference?n=gte.9007199254740993.000000001&order=id

HTTP 200
[Captures]
reference: body

# numeric: the foreign table keeps every digit of a value above 2^53.
GET http://{{host}}/typed?n=gte.9007199254740993.000000001&order=id

HTTP 200
[Asserts]
body == {{reference}}

# double: compare identical SQL through native and foreign relations.
GET http://{{host}}/typed_reference?d=lt.0&order=id

HTTP 200
[Captures]
reference: body

# double: the foreign table returns the same rows for a double filter.
GET http://{{host}}/typed?d=lt.0&order=id

HTTP 200
[Asserts]
body == {{reference}}

# date: compare identical SQL through native and foreign relations.
GET http://{{host}}/typed_reference?day=gte.2024-02-29&order=id

HTTP 200
[Captures]
reference: body

# date: the foreign table returns the same rows for a date filter.
GET http://{{host}}/typed?day=gte.2024-02-29&order=id

HTTP 200
[Asserts]
body == {{reference}}

# timestamp: compare identical SQL through native and foreign relations.
GET http://{{host}}/typed_reference?ts=lt.2024-03-01T00:00:00&order=id

HTTP 200
[Captures]
reference: body

# timestamp: the foreign table returns the same rows for a timestamp filter.
GET http://{{host}}/typed?ts=lt.2024-03-01T00:00:00&order=id

HTTP 200
[Asserts]
body == {{reference}}

# timestamptz: compare identical SQL through native and foreign relations.
GET http://{{host}}/typed_reference?tz=eq.2024-02-29T07:04:56.123456Z&order=id

HTTP 200
[Captures]
reference: body

# timestamptz: the foreign table returns the same rows for a timestamptz filter.
GET http://{{host}}/typed?tz=eq.2024-02-29T07:04:56.123456Z&order=id

HTTP 200
[Asserts]
body == {{reference}}

# text: compare identical SQL through native and foreign relations.
GET http://{{host}}/typed_reference?t=like.*Paulo*&order=t

HTTP 200
[Captures]
reference: body

# text: the foreign table returns the same rows for a LIKE filter with a non-ASCII character.
GET http://{{host}}/typed?t=like.*Paulo*&order=t

HTTP 200
[Asserts]
body == {{reference}}

# json-paths: compare identical SQL through native and foreign relations.
GET http://{{host}}/typed_reference?select=id,k:j->>k,y:nested->x->>y&j->>k=eq.value&order=id

HTTP 200
[Captures]
reference: body

# json-paths: the foreign table returns the same values for a jsonb path in the filter and the select.
GET http://{{host}}/typed?select=id,k:j->>k,y:nested->x->>y&j->>k=eq.value&order=id

HTTP 200
[Asserts]
body == {{reference}}

# nulls: compare identical SQL through native and foreign relations.
GET http://{{host}}/typed_reference?or=(n.is.null,d.is.null,day.is.null,ts.is.null,tz.is.null,t.is.null,j.is.null,nested.is.null)&order=id

HTTP 200
[Captures]
reference: body

# nulls: the foreign table returns the same rows for an OR filter on NULL in every column.
GET http://{{host}}/typed?or=(n.is.null,d.is.null,day.is.null,ts.is.null,tz.is.null,t.is.null,j.is.null,nested.is.null)&order=id

HTTP 200
[Asserts]
body == {{reference}}

# json-null: compare identical SQL through native and foreign relations.
GET http://{{host}}/typed_reference?j=eq.null&order=id

HTTP 200
[Captures]
reference: body

# json-null: the foreign table returns the same rows for a filter on the jsonb value null.
GET http://{{host}}/typed?j=eq.null&order=id

HTTP 200
[Asserts]
body == {{reference}}
