# day eq under UTC matches the native table.
GET http://{{host}}/moment_reference?day=eq.2024-02-29&order=id
Prefer: timezone=UTC

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under UTC.
GET http://{{host}}/moments?day=eq.2024-02-29&order=id
Prefer: timezone=UTC

HTTP 200
[Asserts]
body == {{reference}}

# day neq under UTC matches the native table.
GET http://{{host}}/moment_reference?day=neq.1970-01-01&order=id
Prefer: timezone=UTC

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under UTC.
GET http://{{host}}/moments?day=neq.1970-01-01&order=id
Prefer: timezone=UTC

HTTP 200
[Asserts]
body == {{reference}}

# day gt under UTC matches the native table.
GET http://{{host}}/moment_reference?day=gt.2026-03-08&order=id
Prefer: timezone=UTC

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under UTC.
GET http://{{host}}/moments?day=gt.2026-03-08&order=id
Prefer: timezone=UTC

HTTP 200
[Asserts]
body == {{reference}}

# day gte under UTC matches the native table.
GET http://{{host}}/moment_reference?day=gte.2026-03-08&order=id
Prefer: timezone=UTC

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under UTC.
GET http://{{host}}/moments?day=gte.2026-03-08&order=id
Prefer: timezone=UTC

HTTP 200
[Asserts]
body == {{reference}}

# day lt under UTC matches the native table.
GET http://{{host}}/moment_reference?day=lt.2026-11-01&order=id
Prefer: timezone=UTC

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under UTC.
GET http://{{host}}/moments?day=lt.2026-11-01&order=id
Prefer: timezone=UTC

HTTP 200
[Asserts]
body == {{reference}}

# day lte under UTC matches the native table.
GET http://{{host}}/moment_reference?day=lte.2026-11-01&order=id
Prefer: timezone=UTC

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under UTC.
GET http://{{host}}/moments?day=lte.2026-11-01&order=id
Prefer: timezone=UTC

HTTP 200
[Asserts]
body == {{reference}}

# day in under UTC matches the native table.
GET http://{{host}}/moment_reference?day=in.(1970-01-01,9999-12-31)&order=id
Prefer: timezone=UTC

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under UTC.
GET http://{{host}}/moments?day=in.(1970-01-01,9999-12-31)&order=id
Prefer: timezone=UTC

HTTP 200
[Asserts]
body == {{reference}}

# day is null under UTC matches the native table.
GET http://{{host}}/moment_reference?day=is.null&order=id
Prefer: timezone=UTC

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under UTC.
GET http://{{host}}/moments?day=is.null&order=id
Prefer: timezone=UTC

HTTP 200
[Asserts]
body == {{reference}}

# stamp eq under UTC matches the native table.
GET http://{{host}}/moment_reference?stamp=eq.2026-01-01T00:00:00.123456&order=id
Prefer: timezone=UTC

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under UTC.
GET http://{{host}}/moments?stamp=eq.2026-01-01T00:00:00.123456&order=id
Prefer: timezone=UTC

HTTP 200
[Asserts]
body == {{reference}}

# stamp gt under UTC matches the native table.
GET http://{{host}}/moment_reference?stamp=gt.2026-03-08T02:30:00&order=id
Prefer: timezone=UTC

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under UTC.
GET http://{{host}}/moments?stamp=gt.2026-03-08T02:30:00&order=id
Prefer: timezone=UTC

HTTP 200
[Asserts]
body == {{reference}}

# stamp lte under UTC matches the native table.
GET http://{{host}}/moment_reference?stamp=lte.2026-11-01T01:30:00&order=id
Prefer: timezone=UTC

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under UTC.
GET http://{{host}}/moments?stamp=lte.2026-11-01T01:30:00&order=id
Prefer: timezone=UTC

HTTP 200
[Asserts]
body == {{reference}}

# stamp in under UTC matches the native table.
GET http://{{host}}/moment_reference?stamp=in.(1970-01-01T00:00:00,2026-01-01T00:00:00.123456)&order=id
Prefer: timezone=UTC

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under UTC.
GET http://{{host}}/moments?stamp=in.(1970-01-01T00:00:00,2026-01-01T00:00:00.123456)&order=id
Prefer: timezone=UTC

HTTP 200
[Asserts]
body == {{reference}}

# stamp is null under UTC matches the native table.
GET http://{{host}}/moment_reference?stamp=is.null&order=id
Prefer: timezone=UTC

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under UTC.
GET http://{{host}}/moments?stamp=is.null&order=id
Prefer: timezone=UTC

HTTP 200
[Asserts]
body == {{reference}}

# at eq in UTC under UTC matches the native table.
GET http://{{host}}/moment_reference?at=eq.2026-11-01T05:30:00Z&order=id
Prefer: timezone=UTC

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under UTC.
GET http://{{host}}/moments?at=eq.2026-11-01T05:30:00Z&order=id
Prefer: timezone=UTC

HTTP 200
[Asserts]
body == {{reference}}

# at gt the instant before the gap under UTC matches the native table.
GET http://{{host}}/moment_reference?at=gt.2026-03-08T06:59:59.999999Z&order=id
Prefer: timezone=UTC

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under UTC.
GET http://{{host}}/moments?at=gt.2026-03-08T06:59:59.999999Z&order=id
Prefer: timezone=UTC

HTTP 200
[Asserts]
body == {{reference}}

# at lte under UTC matches the native table.
GET http://{{host}}/moment_reference?at=lte.2026-11-01T06:30:00Z&order=id
Prefer: timezone=UTC

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under UTC.
GET http://{{host}}/moments?at=lte.2026-11-01T06:30:00Z&order=id
Prefer: timezone=UTC

HTTP 200
[Asserts]
body == {{reference}}

# at in under UTC matches the native table.
GET http://{{host}}/moment_reference?at=in.(1970-01-01T00:00:00Z,2026-11-01T06:30:00Z)&order=id
Prefer: timezone=UTC

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under UTC.
GET http://{{host}}/moments?at=in.(1970-01-01T00:00:00Z,2026-11-01T06:30:00Z)&order=id
Prefer: timezone=UTC

HTTP 200
[Asserts]
body == {{reference}}

# at not null under UTC matches the native table.
GET http://{{host}}/moment_reference?at=not.is.null&order=id
Prefer: timezone=UTC

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under UTC.
GET http://{{host}}/moments?at=not.is.null&order=id
Prefer: timezone=UTC

HTTP 200
[Asserts]
body == {{reference}}

# at given with an offset under UTC matches the native table.
GET http://{{host}}/moment_reference?at=eq.2026-11-01T01:30:00-04:00&order=id
Prefer: timezone=UTC

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under UTC.
GET http://{{host}}/moments?at=eq.2026-11-01T01:30:00-04:00&order=id
Prefer: timezone=UTC

HTTP 200
[Asserts]
body == {{reference}}

# order by day desc under UTC matches the native table.
GET http://{{host}}/moment_reference?order=day.desc.nullslast
Prefer: timezone=UTC

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under UTC.
GET http://{{host}}/moments?order=day.desc.nullslast
Prefer: timezone=UTC

HTTP 200
[Asserts]
body == {{reference}}

# order by stamp asc under UTC matches the native table.
GET http://{{host}}/moment_reference?order=stamp.asc.nullsfirst
Prefer: timezone=UTC

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under UTC.
GET http://{{host}}/moments?order=stamp.asc.nullsfirst
Prefer: timezone=UTC

HTTP 200
[Asserts]
body == {{reference}}

# order by at desc under UTC matches the native table.
GET http://{{host}}/moment_reference?order=at.desc.nullslast
Prefer: timezone=UTC

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under UTC.
GET http://{{host}}/moments?order=at.desc.nullslast
Prefer: timezone=UTC

HTTP 200
[Asserts]
body == {{reference}}

# day eq under America/Sao_Paulo matches the native table.
GET http://{{host}}/moment_reference?day=eq.2024-02-29&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/Sao_Paulo.
GET http://{{host}}/moments?day=eq.2024-02-29&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Asserts]
body == {{reference}}

# day neq under America/Sao_Paulo matches the native table.
GET http://{{host}}/moment_reference?day=neq.1970-01-01&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/Sao_Paulo.
GET http://{{host}}/moments?day=neq.1970-01-01&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Asserts]
body == {{reference}}

# day gt under America/Sao_Paulo matches the native table.
GET http://{{host}}/moment_reference?day=gt.2026-03-08&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/Sao_Paulo.
GET http://{{host}}/moments?day=gt.2026-03-08&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Asserts]
body == {{reference}}

# day gte under America/Sao_Paulo matches the native table.
GET http://{{host}}/moment_reference?day=gte.2026-03-08&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/Sao_Paulo.
GET http://{{host}}/moments?day=gte.2026-03-08&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Asserts]
body == {{reference}}

# day lt under America/Sao_Paulo matches the native table.
GET http://{{host}}/moment_reference?day=lt.2026-11-01&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/Sao_Paulo.
GET http://{{host}}/moments?day=lt.2026-11-01&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Asserts]
body == {{reference}}

# day lte under America/Sao_Paulo matches the native table.
GET http://{{host}}/moment_reference?day=lte.2026-11-01&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/Sao_Paulo.
GET http://{{host}}/moments?day=lte.2026-11-01&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Asserts]
body == {{reference}}

# day in under America/Sao_Paulo matches the native table.
GET http://{{host}}/moment_reference?day=in.(1970-01-01,9999-12-31)&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/Sao_Paulo.
GET http://{{host}}/moments?day=in.(1970-01-01,9999-12-31)&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Asserts]
body == {{reference}}

# day is null under America/Sao_Paulo matches the native table.
GET http://{{host}}/moment_reference?day=is.null&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/Sao_Paulo.
GET http://{{host}}/moments?day=is.null&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Asserts]
body == {{reference}}

# stamp eq under America/Sao_Paulo matches the native table.
GET http://{{host}}/moment_reference?stamp=eq.2026-01-01T00:00:00.123456&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/Sao_Paulo.
GET http://{{host}}/moments?stamp=eq.2026-01-01T00:00:00.123456&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Asserts]
body == {{reference}}

# stamp gt under America/Sao_Paulo matches the native table.
GET http://{{host}}/moment_reference?stamp=gt.2026-03-08T02:30:00&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/Sao_Paulo.
GET http://{{host}}/moments?stamp=gt.2026-03-08T02:30:00&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Asserts]
body == {{reference}}

# stamp lte under America/Sao_Paulo matches the native table.
GET http://{{host}}/moment_reference?stamp=lte.2026-11-01T01:30:00&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/Sao_Paulo.
GET http://{{host}}/moments?stamp=lte.2026-11-01T01:30:00&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Asserts]
body == {{reference}}

# stamp in under America/Sao_Paulo matches the native table.
GET http://{{host}}/moment_reference?stamp=in.(1970-01-01T00:00:00,2026-01-01T00:00:00.123456)&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/Sao_Paulo.
GET http://{{host}}/moments?stamp=in.(1970-01-01T00:00:00,2026-01-01T00:00:00.123456)&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Asserts]
body == {{reference}}

# stamp is null under America/Sao_Paulo matches the native table.
GET http://{{host}}/moment_reference?stamp=is.null&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/Sao_Paulo.
GET http://{{host}}/moments?stamp=is.null&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Asserts]
body == {{reference}}

# at eq in UTC under America/Sao_Paulo matches the native table.
GET http://{{host}}/moment_reference?at=eq.2026-11-01T05:30:00Z&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/Sao_Paulo.
GET http://{{host}}/moments?at=eq.2026-11-01T05:30:00Z&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Asserts]
body == {{reference}}

# at gt the instant before the gap under America/Sao_Paulo matches the native table.
GET http://{{host}}/moment_reference?at=gt.2026-03-08T06:59:59.999999Z&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/Sao_Paulo.
GET http://{{host}}/moments?at=gt.2026-03-08T06:59:59.999999Z&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Asserts]
body == {{reference}}

# at lte under America/Sao_Paulo matches the native table.
GET http://{{host}}/moment_reference?at=lte.2026-11-01T06:30:00Z&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/Sao_Paulo.
GET http://{{host}}/moments?at=lte.2026-11-01T06:30:00Z&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Asserts]
body == {{reference}}

# at in under America/Sao_Paulo matches the native table.
GET http://{{host}}/moment_reference?at=in.(1970-01-01T00:00:00Z,2026-11-01T06:30:00Z)&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/Sao_Paulo.
GET http://{{host}}/moments?at=in.(1970-01-01T00:00:00Z,2026-11-01T06:30:00Z)&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Asserts]
body == {{reference}}

# at not null under America/Sao_Paulo matches the native table.
GET http://{{host}}/moment_reference?at=not.is.null&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/Sao_Paulo.
GET http://{{host}}/moments?at=not.is.null&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Asserts]
body == {{reference}}

# at given with an offset under America/Sao_Paulo matches the native table.
GET http://{{host}}/moment_reference?at=eq.2026-11-01T01:30:00-04:00&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/Sao_Paulo.
GET http://{{host}}/moments?at=eq.2026-11-01T01:30:00-04:00&order=id
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Asserts]
body == {{reference}}

# order by day desc under America/Sao_Paulo matches the native table.
GET http://{{host}}/moment_reference?order=day.desc.nullslast
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/Sao_Paulo.
GET http://{{host}}/moments?order=day.desc.nullslast
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Asserts]
body == {{reference}}

# order by stamp asc under America/Sao_Paulo matches the native table.
GET http://{{host}}/moment_reference?order=stamp.asc.nullsfirst
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/Sao_Paulo.
GET http://{{host}}/moments?order=stamp.asc.nullsfirst
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Asserts]
body == {{reference}}

# order by at desc under America/Sao_Paulo matches the native table.
GET http://{{host}}/moment_reference?order=at.desc.nullslast
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/Sao_Paulo.
GET http://{{host}}/moments?order=at.desc.nullslast
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Asserts]
body == {{reference}}

# day eq under America/New_York matches the native table.
GET http://{{host}}/moment_reference?day=eq.2024-02-29&order=id
Prefer: timezone=America/New_York

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/New_York.
GET http://{{host}}/moments?day=eq.2024-02-29&order=id
Prefer: timezone=America/New_York

HTTP 200
[Asserts]
body == {{reference}}

# day neq under America/New_York matches the native table.
GET http://{{host}}/moment_reference?day=neq.1970-01-01&order=id
Prefer: timezone=America/New_York

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/New_York.
GET http://{{host}}/moments?day=neq.1970-01-01&order=id
Prefer: timezone=America/New_York

HTTP 200
[Asserts]
body == {{reference}}

# day gt under America/New_York matches the native table.
GET http://{{host}}/moment_reference?day=gt.2026-03-08&order=id
Prefer: timezone=America/New_York

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/New_York.
GET http://{{host}}/moments?day=gt.2026-03-08&order=id
Prefer: timezone=America/New_York

HTTP 200
[Asserts]
body == {{reference}}

# day gte under America/New_York matches the native table.
GET http://{{host}}/moment_reference?day=gte.2026-03-08&order=id
Prefer: timezone=America/New_York

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/New_York.
GET http://{{host}}/moments?day=gte.2026-03-08&order=id
Prefer: timezone=America/New_York

HTTP 200
[Asserts]
body == {{reference}}

# day lt under America/New_York matches the native table.
GET http://{{host}}/moment_reference?day=lt.2026-11-01&order=id
Prefer: timezone=America/New_York

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/New_York.
GET http://{{host}}/moments?day=lt.2026-11-01&order=id
Prefer: timezone=America/New_York

HTTP 200
[Asserts]
body == {{reference}}

# day lte under America/New_York matches the native table.
GET http://{{host}}/moment_reference?day=lte.2026-11-01&order=id
Prefer: timezone=America/New_York

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/New_York.
GET http://{{host}}/moments?day=lte.2026-11-01&order=id
Prefer: timezone=America/New_York

HTTP 200
[Asserts]
body == {{reference}}

# day in under America/New_York matches the native table.
GET http://{{host}}/moment_reference?day=in.(1970-01-01,9999-12-31)&order=id
Prefer: timezone=America/New_York

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/New_York.
GET http://{{host}}/moments?day=in.(1970-01-01,9999-12-31)&order=id
Prefer: timezone=America/New_York

HTTP 200
[Asserts]
body == {{reference}}

# day is null under America/New_York matches the native table.
GET http://{{host}}/moment_reference?day=is.null&order=id
Prefer: timezone=America/New_York

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/New_York.
GET http://{{host}}/moments?day=is.null&order=id
Prefer: timezone=America/New_York

HTTP 200
[Asserts]
body == {{reference}}

# stamp eq under America/New_York matches the native table.
GET http://{{host}}/moment_reference?stamp=eq.2026-01-01T00:00:00.123456&order=id
Prefer: timezone=America/New_York

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/New_York.
GET http://{{host}}/moments?stamp=eq.2026-01-01T00:00:00.123456&order=id
Prefer: timezone=America/New_York

HTTP 200
[Asserts]
body == {{reference}}

# stamp gt under America/New_York matches the native table.
GET http://{{host}}/moment_reference?stamp=gt.2026-03-08T02:30:00&order=id
Prefer: timezone=America/New_York

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/New_York.
GET http://{{host}}/moments?stamp=gt.2026-03-08T02:30:00&order=id
Prefer: timezone=America/New_York

HTTP 200
[Asserts]
body == {{reference}}

# stamp lte under America/New_York matches the native table.
GET http://{{host}}/moment_reference?stamp=lte.2026-11-01T01:30:00&order=id
Prefer: timezone=America/New_York

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/New_York.
GET http://{{host}}/moments?stamp=lte.2026-11-01T01:30:00&order=id
Prefer: timezone=America/New_York

HTTP 200
[Asserts]
body == {{reference}}

# stamp in under America/New_York matches the native table.
GET http://{{host}}/moment_reference?stamp=in.(1970-01-01T00:00:00,2026-01-01T00:00:00.123456)&order=id
Prefer: timezone=America/New_York

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/New_York.
GET http://{{host}}/moments?stamp=in.(1970-01-01T00:00:00,2026-01-01T00:00:00.123456)&order=id
Prefer: timezone=America/New_York

HTTP 200
[Asserts]
body == {{reference}}

# stamp is null under America/New_York matches the native table.
GET http://{{host}}/moment_reference?stamp=is.null&order=id
Prefer: timezone=America/New_York

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/New_York.
GET http://{{host}}/moments?stamp=is.null&order=id
Prefer: timezone=America/New_York

HTTP 200
[Asserts]
body == {{reference}}

# at eq in UTC under America/New_York matches the native table.
GET http://{{host}}/moment_reference?at=eq.2026-11-01T05:30:00Z&order=id
Prefer: timezone=America/New_York

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/New_York.
GET http://{{host}}/moments?at=eq.2026-11-01T05:30:00Z&order=id
Prefer: timezone=America/New_York

HTTP 200
[Asserts]
body == {{reference}}

# at gt the instant before the gap under America/New_York matches the native table.
GET http://{{host}}/moment_reference?at=gt.2026-03-08T06:59:59.999999Z&order=id
Prefer: timezone=America/New_York

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/New_York.
GET http://{{host}}/moments?at=gt.2026-03-08T06:59:59.999999Z&order=id
Prefer: timezone=America/New_York

HTTP 200
[Asserts]
body == {{reference}}

# at lte under America/New_York matches the native table.
GET http://{{host}}/moment_reference?at=lte.2026-11-01T06:30:00Z&order=id
Prefer: timezone=America/New_York

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/New_York.
GET http://{{host}}/moments?at=lte.2026-11-01T06:30:00Z&order=id
Prefer: timezone=America/New_York

HTTP 200
[Asserts]
body == {{reference}}

# at in under America/New_York matches the native table.
GET http://{{host}}/moment_reference?at=in.(1970-01-01T00:00:00Z,2026-11-01T06:30:00Z)&order=id
Prefer: timezone=America/New_York

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/New_York.
GET http://{{host}}/moments?at=in.(1970-01-01T00:00:00Z,2026-11-01T06:30:00Z)&order=id
Prefer: timezone=America/New_York

HTTP 200
[Asserts]
body == {{reference}}

# at not null under America/New_York matches the native table.
GET http://{{host}}/moment_reference?at=not.is.null&order=id
Prefer: timezone=America/New_York

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/New_York.
GET http://{{host}}/moments?at=not.is.null&order=id
Prefer: timezone=America/New_York

HTTP 200
[Asserts]
body == {{reference}}

# at given with an offset under America/New_York matches the native table.
GET http://{{host}}/moment_reference?at=eq.2026-11-01T01:30:00-04:00&order=id
Prefer: timezone=America/New_York

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/New_York.
GET http://{{host}}/moments?at=eq.2026-11-01T01:30:00-04:00&order=id
Prefer: timezone=America/New_York

HTTP 200
[Asserts]
body == {{reference}}

# order by day desc under America/New_York matches the native table.
GET http://{{host}}/moment_reference?order=day.desc.nullslast
Prefer: timezone=America/New_York

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/New_York.
GET http://{{host}}/moments?order=day.desc.nullslast
Prefer: timezone=America/New_York

HTTP 200
[Asserts]
body == {{reference}}

# order by stamp asc under America/New_York matches the native table.
GET http://{{host}}/moment_reference?order=stamp.asc.nullsfirst
Prefer: timezone=America/New_York

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/New_York.
GET http://{{host}}/moments?order=stamp.asc.nullsfirst
Prefer: timezone=America/New_York

HTTP 200
[Asserts]
body == {{reference}}

# order by at desc under America/New_York matches the native table.
GET http://{{host}}/moment_reference?order=at.desc.nullslast
Prefer: timezone=America/New_York

HTTP 200
[Captures]
reference: body

# The foreign table returns the same rows as the native table under America/New_York.
GET http://{{host}}/moments?order=at.desc.nullslast
Prefer: timezone=America/New_York

HTTP 200
[Asserts]
body == {{reference}}

# Control: a timestamptz is printed in the zone of the request. If PostgREST ignored the header, the three
# texts would be equal, and the zone cases above would prove nothing.
GET http://{{host}}/moment_reference?id=eq.3&select=at
Prefer: timezone=UTC

HTTP 200
[Asserts]
jsonpath "$[0].at" == "2026-03-08T07:00:00+00:00"

GET http://{{host}}/moment_reference?id=eq.3&select=at
Prefer: timezone=America/Sao_Paulo

HTTP 200
[Asserts]
jsonpath "$[0].at" == "2026-03-08T04:00:00-03:00"

GET http://{{host}}/moment_reference?id=eq.3&select=at
Prefer: timezone=America/New_York

HTTP 200
[Asserts]
jsonpath "$[0].at" == "2026-03-08T03:00:00-04:00"
