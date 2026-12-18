# A text equality filter keeps the trailing space matches the native table.
GET http://{{host}}/text_reference?label=eq.trailing%20&order=id

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/texts?label=eq.trailing%20&order=id

HTTP 200
[Asserts]
body == {{reference}}

# A text equality filter on the empty string matches the native table.
GET http://{{host}}/text_reference?label=eq.&order=id

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/texts?label=eq.&order=id

HTTP 200
[Asserts]
body == {{reference}}

# A text equality filter on a quote matches the native table.
GET http://{{host}}/text_reference?label=eq.it%27s&order=id

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/texts?label=eq.it%27s&order=id

HTTP 200
[Asserts]
body == {{reference}}

# A text equality filter on a backslash matches the native table.
GET http://{{host}}/text_reference?label=eq.back%5Cslash&order=id

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/texts?label=eq.back%5Cslash&order=id

HTTP 200
[Asserts]
body == {{reference}}

# A text equality filter on a composed accent matches the native table.
GET http://{{host}}/text_reference?label=eq.%C3%A9&order=id

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/texts?label=eq.%C3%A9&order=id

HTTP 200
[Asserts]
body == {{reference}}

# A text equality filter on a decomposed accent matches the native table.
GET http://{{host}}/text_reference?label=eq.e%CC%81&order=id

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/texts?label=eq.e%CC%81&order=id

HTTP 200
[Asserts]
body == {{reference}}

# A text inequality filter matches the native table.
GET http://{{host}}/text_reference?label=neq.plain&order=id

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/texts?label=neq.plain&order=id

HTTP 200
[Asserts]
body == {{reference}}

# A text IN list matches the native table.
GET http://{{host}}/text_reference?label=in.(plain,%22trailing%20%22,Zed)&order=id

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/texts?label=in.(plain,%22trailing%20%22,Zed)&order=id

HTTP 200
[Asserts]
body == {{reference}}

# A text IS NULL filter matches the native table.
GET http://{{host}}/text_reference?label=is.null&order=id

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/texts?label=is.null&order=id

HTTP 200
[Asserts]
body == {{reference}}

# A text range filter under the default collation, which stays local matches the native table.
GET http://{{host}}/text_reference?label=gt.Zed&order=id

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/texts?label=gt.Zed&order=id

HTTP 200
[Asserts]
body == {{reference}}

# A text range filter on a C column, which is pushed matches the native table.
GET http://{{host}}/text_reference?code=gte.Zed&order=id

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/texts?code=gte.Zed&order=id

HTTP 200
[Asserts]
body == {{reference}}

# A text order on a C column, which is pushed matches the native table.
GET http://{{host}}/text_reference?order=code.desc.nullslast

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/texts?order=code.desc.nullslast

HTTP 200
[Asserts]
body == {{reference}}

# A text order under the default collation, which stays local matches the native table.
GET http://{{host}}/text_reference?order=label.asc.nullsfirst

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/texts?order=label.asc.nullsfirst

HTTP 200
[Asserts]
body == {{reference}}

# A numeric equality filter matches the native table.
GET http://{{host}}/text_reference?amount=eq.1.5&order=id

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/texts?amount=eq.1.5&order=id

HTTP 200
[Asserts]
body == {{reference}}

# A numeric range filter matches the native table.
GET http://{{host}}/text_reference?amount=lt.0&order=id

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/texts?amount=lt.0&order=id

HTTP 200
[Asserts]
body == {{reference}}

# A numeric IN list matches the native table.
GET http://{{host}}/text_reference?amount=in.(0.0000,7)&order=id

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/texts?amount=in.(0.0000,7)&order=id

HTTP 200
[Asserts]
body == {{reference}}

# A numeric IS NULL filter matches the native table.
GET http://{{host}}/text_reference?amount=is.null&order=id

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/texts?amount=is.null&order=id

HTTP 200
[Asserts]
body == {{reference}}

# A numeric order matches the native table.
GET http://{{host}}/text_reference?order=amount.desc.nullslast

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table.
GET http://{{host}}/texts?order=amount.desc.nullslast

HTTP 200
[Asserts]
body == {{reference}}
