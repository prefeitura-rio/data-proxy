-- Fixtures for the PostgREST tests.
-- Each foreign table has a plain twin with the same rows. Hurl sends one request to
-- both and requires identical bodies. Read COMMENT ON for each object.
-- Order in each section: tables, data, functions, foreign tables, comments, grants.


-- 0. Setup

-- HTTP response fixtures intentionally allow anonymous access to their synthetic sources.
CREATE OR REPLACE FUNCTION data_proxy.access(target regclass)
RETURNS TABLE(source text, include jsonb, exclude jsonb, policy jsonb, snapshot bigint, backend text, reference text)
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE entry text;
BEGIN
  SELECT o.option_value INTO STRICT entry FROM pg_foreign_table t,
    LATERAL pg_options_to_table(t.ftoptions) o WHERE t.ftrelid = target AND o.option_name = 'backends';
  RETURN QUERY SELECT entry, '[{"type":"all"}]'::jsonb, '[]'::jsonb,
    '{"all":true}'::jsonb, NULL::bigint, entry, target::text;
END $$;
REVOKE ALL ON FUNCTION data_proxy.access(regclass) FROM PUBLIC;

CREATE ROLE plugin_http NOLOGIN;
COMMENT ON ROLE plugin_http IS
$$Anonymous role of PostgREST
PostgREST connects as this role. It reads only the objects that this file grants.$$;

CREATE SCHEMA api;
COMMENT ON SCHEMA api IS
$$Fixture API
The schema that PostgREST exposes. It holds each foreign table and its plain twin.$$;

GRANT USAGE ON SCHEMA api, data_proxy TO plugin_http;

CREATE SERVER plugin_http FOREIGN DATA WRAPPER pg_data_proxy;
COMMENT ON SERVER plugin_http IS
'The one server of every foreign table in this file.';


-- 1. rows (reads.hurl, counts.hurl)

CREATE TABLE api.reference (
    id      bigint,
    flag    boolean,
    name    text,
    amount  numeric,
    payload jsonb,
    stamp   timestamp
);

INSERT INTO api.reference (id, flag, name, amount, payload, stamp)
VALUES
    (1, true, 'alpha', 1.25, '{"text":"á","items":[1,null]}', '2026-01-02 03:04:05'),
    (2, false, 'beta', NULL, NULL, NULL),
    (3, NULL, 'charlie', -3.75, '[1,2]', '2026-01-03 03:04:05'),
    (4, true, 'delta', 2.50, NULL, NULL),

    -- The id is NULL: tests NULL in filters and in ordering.
    (NULL, true, 'null-id', NULL, NULL, NULL),

    -- The smallest and the largest bigint: tests exact 64-bit values.
    ('-9223372036854775808', false, 'minimum', 0, NULL, NULL),
    ('9223372036854775807', NULL, 'maximum', 0, NULL, NULL);

-- Ids 10001 to 12100. Even n has flag = true.
INSERT INTO api.reference (id, flag, name, amount, payload, stamp)
SELECT
    10000 + n,
    n % 2 = 0,
    'group-' || n,
    0,
    NULL,
    NULL
FROM generate_series(1, 2100) AS series (n);

CREATE FUNCTION backends.http_read(request jsonb) RETURNS SETOF record
LANGUAGE sql STABLE SET search_path = pg_catalog AS $$ SELECT * FROM api.reference $$;

COMMENT ON FUNCTION backends.http_read(jsonb) IS
$$Reader of api.rows
Returns every row and ignores the request, because PostgreSQL rechecks every filter.
Returns payload as text, as the real readers do.$$;

CREATE FOREIGN TABLE api.rows (
    id      bigint,
    flag    boolean,
    name    text,
    amount  numeric,
    payload jsonb,
    stamp   timestamp
)
SERVER plugin_http
OPTIONS (backends 'http_read', rows '1000');
SELECT data_proxy.sdk_bind('api.rows', 'backends.http_read(jsonb)');

COMMENT ON FOREIGN TABLE api.rows IS
$$Foreign table under test
Must answer every request as api.reference does. The rows option is the estimate that planned counts report.$$;

COMMENT ON TABLE api.reference IS
$$Plain twin of api.rows
Seven edge-case rows, then 2,100 numbered rows. The 1,000-row PostgREST cap splits them into three pages.$$;

REVOKE ALL ON FUNCTION backends.http_read(jsonb) FROM public;
GRANT SELECT ON api.rows TO plugin_http;
GRANT SELECT ON api.reference TO plugin_http;


-- 2. typed (types.hurl)

CREATE TABLE api.typed_reference (
    id     bigint PRIMARY KEY,
    n      numeric(38, 9),
    d      double precision,
    day    date,
    ts     timestamp(6),
    tz     timestamptz(6),
    t      text,
    j      jsonb,
    nested jsonb
);

INSERT INTO api.typed_reference (id, n, d, day, ts, tz, t, j, nested)
VALUES
    -- Above 2^53: a JavaScript number cannot hold these values.
    (
        1,
        9007199254740993.000000001,
        0.1,
        '2024-02-29',
        '2024-02-29 12:34:56.123456',
        '2024-02-29 12:49:56.123456+05:45',
        'São Paulo',
        '{"k":"value"}',
        '{"x":{"y":"nested","items":[1,null]}}'
    ),

    -- The jsonb value null is not SQL NULL.
    (
        2,
        -9007199254740993.000000001,
        -1.25,
        '1970-01-01',
        '1970-01-01 00:00:00',
        '1970-01-01 00:00:00-03',
        'quote'' comma, slash\',
        'null',
        '[1,{"x":null}]'
    ),

    (3, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL),

    (
        4,
        0,
        1e100,
        '2025-01-01',
        '2025-01-01 00:00:00.000001',
        '2025-01-01 00:00:00.000001+00',
        '',
        '{"k":"other"}',
        '[]'
    );

CREATE FUNCTION backends.http_typed_read(request jsonb) RETURNS SETOF record
LANGUAGE sql STABLE SET search_path = pg_catalog AS $$ SELECT * FROM api.typed_reference $$;

COMMENT ON FUNCTION backends.http_typed_read(jsonb) IS
$$Reader of api.typed
Returns every row. Returns the jsonb columns as text, and the foreign table converts them back.$$;

CREATE FOREIGN TABLE api.typed (
    id     bigint,
    n      numeric(38, 9),
    d      double precision,
    day    date,
    ts     timestamp(6),
    tz     timestamptz(6),
    t      text,
    j      jsonb,
    nested jsonb
)
SERVER plugin_http
OPTIONS (backends 'http_typed_read');
SELECT data_proxy.sdk_bind('api.typed', 'backends.http_typed_read(jsonb)');

COMMENT ON FOREIGN TABLE api.typed IS
$$Foreign table under test
Must answer every request as api.typed_reference does.$$;

COMMENT ON TABLE api.typed_reference IS
$$Plain twin of api.typed
One column of each type that PostgREST renders in its own way. The rows hold values above 2^53, a +05:45 zone, the jsonb value null, and a row of only NULL values.$$;

REVOKE ALL ON FUNCTION backends.http_typed_read(jsonb) FROM public;
GRANT SELECT ON api.typed TO plugin_http;
GRANT SELECT ON api.typed_reference TO plugin_http;


-- 3. Aggregate helper (used by sections 4 and 5)







-- 4. count_rows (reads.hurl)

CREATE TABLE api.count_reference (
    id    bigint,
    flag  boolean,
    label text
);

INSERT INTO api.count_reference (id, flag, label)
VALUES
    (1, true, 'one'),
    (NULL, false, 'null-id'),
    (NULL, NULL, NULL);

CREATE FUNCTION backends.http_count_read(request jsonb) RETURNS SETOF record
LANGUAGE sql STABLE SET search_path = pg_catalog AS $$ SELECT * FROM api.count_reference $$;

COMMENT ON FUNCTION backends.http_count_read(jsonb) IS
$$Reader of api.count_rows
Returns every row and ignores the request.$$;





CREATE FOREIGN TABLE api.count_rows (
    id    bigint,
    flag  boolean,
    label text
)
SERVER plugin_http
OPTIONS (backends 'http_count_read');
SELECT data_proxy.sdk_bind('api.count_rows', 'backends.http_count_read(jsonb)');

COMMENT ON FOREIGN TABLE api.count_rows IS
$$Foreign table under test
Must answer every request as api.count_reference does.$$;

COMMENT ON TABLE api.count_reference IS
$$Plain twin of api.count_rows
PostgREST writes select=n:count() as count(table.*). A row of only NULL values counts there, and count(id) skips it.$$;

REVOKE ALL ON FUNCTION backends.http_count_read(jsonb) FROM public;
GRANT SELECT ON api.count_rows TO plugin_http;
GRANT SELECT ON api.count_reference TO plugin_http;


-- 5. tally_rows (aggregates.hurl)

CREATE TABLE api.tally_reference (
    id    bigint,
    flag  boolean,
    label text
);

INSERT INTO api.tally_reference (id, flag, label)
VALUES
    (1, true, 'a'),
    (2, true, 'b'),
    (3, true, 'c'),
    (4, true, 'd'),
    (10, false, 'e'),
    (20, false, 'f'),
    (100, NULL, 'g'),

    -- No id: count() counts these rows, id.count() and id.sum() skip them.
    (NULL, true, 'h'),
    (NULL, false, 'i');

CREATE FUNCTION backends.http_tally_read(request jsonb) RETURNS SETOF record
LANGUAGE sql STABLE SET search_path = pg_catalog AS $$ SELECT * FROM api.tally_reference $$;

COMMENT ON FUNCTION backends.http_tally_read(jsonb) IS
$$Reader of api.tally_rows
Returns every row and ignores the request.$$;





CREATE FOREIGN TABLE api.tally_rows (
    id    bigint,
    flag  boolean,
    label text
)
SERVER plugin_http
OPTIONS (backends 'http_tally_read');
SELECT data_proxy.sdk_bind('api.tally_rows', 'backends.http_tally_read(jsonb)');

COMMENT ON FOREIGN TABLE api.tally_rows IS
$$Foreign table under test
Must answer every request as api.tally_reference does.$$;

COMMENT ON TABLE api.tally_reference IS
$$Plain twin of api.tally_rows
Groups of different sizes and sums, so a wrong order or page changes the answer.
Group true has five rows and the id sum 10. Group false has three rows and the sum 30. Group NULL has one row and the sum 100.$$;

REVOKE ALL ON FUNCTION backends.http_tally_read(jsonb) FROM public;
GRANT SELECT ON api.tally_rows TO plugin_http;
GRANT SELECT ON api.tally_reference TO plugin_http;


-- 6. parents and children (embeds.hurl)

CREATE TABLE api.parent_reference (
    id   bigint,
    name text
);

CREATE TABLE api.child_reference (
    id        bigint,
    parent_id bigint,
    label     text
);

INSERT INTO api.parent_reference (id, name)
VALUES
    (1, 'p1'),
    (2, 'p2'),
    (3, 'p3-no-children'),
    (NULL, 'null-parent');

INSERT INTO api.child_reference (id, parent_id, label)
VALUES
    (10, 1, 'c1'),
    (11, 1, 'c2'),
    (12, 2, 'c3'),
    (14, NULL, 'null-key'),
    (15, 99, 'orphan');

CREATE FUNCTION backends.http_parent_read(request jsonb) RETURNS SETOF record
LANGUAGE sql STABLE SET search_path = pg_catalog AS $$ SELECT * FROM api.parent_reference $$;

CREATE FUNCTION backends.http_child_read(request jsonb) RETURNS SETOF record
LANGUAGE sql STABLE SET search_path = pg_catalog AS $$ SELECT * FROM api.child_reference $$;

CREATE FOREIGN TABLE api.parents (
    id   bigint,
    name text
)
SERVER plugin_http
OPTIONS (backends 'http_parent_read');
SELECT data_proxy.sdk_bind('api.parents', 'backends.http_parent_read(jsonb)');

CREATE FOREIGN TABLE api.children (
    id        bigint,
    parent_id bigint,
    label     text
)
SERVER plugin_http
OPTIONS (backends 'http_child_read');
SELECT data_proxy.sdk_bind('api.children', 'backends.http_child_read(jsonb)');

CREATE FUNCTION api.children(api.parents)
RETURNS SETOF api.children
LANGUAGE sql STABLE ROWS 1000
AS $$
    SELECT c.* FROM api.children AS c WHERE c.parent_id = $1.id
$$;

CREATE FUNCTION api.parent(api.children)
RETURNS SETOF api.parents
LANGUAGE sql STABLE ROWS 1
AS $$
    SELECT p.* FROM api.parents AS p WHERE p.id = $1.parent_id
$$;

CREATE FUNCTION api.children_ref(api.parent_reference)
RETURNS SETOF api.child_reference
LANGUAGE sql STABLE ROWS 1000
AS $$
    SELECT c.* FROM api.child_reference AS c WHERE c.parent_id = $1.id
$$;

CREATE FUNCTION api.parent_ref(api.child_reference)
RETURNS SETOF api.parent_reference
LANGUAGE sql STABLE ROWS 1
AS $$
    SELECT p.* FROM api.parent_reference AS p WHERE p.id = $1.parent_id
$$;

COMMENT ON FUNCTION backends.http_parent_read(jsonb) IS
$$Reader of api.parents
Returns every row and ignores the request.$$;

COMMENT ON FUNCTION backends.http_child_read(jsonb) IS
$$Reader of api.children
Returns every row and ignores the request.$$;

COMMENT ON FOREIGN TABLE api.parents IS
$$Foreign table under test
Must answer every request as api.parent_reference does.$$;

COMMENT ON FOREIGN TABLE api.children IS
$$Foreign table under test
Must answer every request as api.child_reference does.$$;

COMMENT ON TABLE api.parent_reference IS
$$Plain twin of api.parents
A parent without children, and a parent with a NULL key that no child matches.$$;

COMMENT ON TABLE api.child_reference IS
$$Plain twin of api.children
A child with a NULL parent key, and a child whose parent id does not exist.$$;

COMMENT ON FUNCTION api.children(api.parents) IS
$$Computed relationship from a parent to its children
PostgREST uses the function name as the embed name. The function is SECURITY INVOKER, so each side applies its own reader and policy. ROWS 1000 marks it to-many.$$;

COMMENT ON FUNCTION api.parent(api.children) IS
$$Computed relationship from a child to its parent
ROWS 1 marks it to-one, so the embed is an object and not an array.$$;

COMMENT ON FUNCTION api.children_ref(api.parent_reference) IS
$$Computed relationship from a parent to its children, on the plain tables
Gives the reference response that api.children must match.$$;

COMMENT ON FUNCTION api.parent_ref(api.child_reference) IS
$$Computed relationship from a child to its parent, on the plain tables
Gives the reference response that api.parent must match.$$;

REVOKE ALL ON FUNCTION backends.http_parent_read(jsonb) FROM public;
REVOKE ALL ON FUNCTION backends.http_child_read(jsonb) FROM public;

GRANT EXECUTE ON FUNCTION api.children(api.parents) TO plugin_http;
GRANT EXECUTE ON FUNCTION api.parent(api.children) TO plugin_http;
GRANT EXECUTE ON FUNCTION api.children_ref(api.parent_reference) TO plugin_http;
GRANT EXECUTE ON FUNCTION api.parent_ref(api.child_reference) TO plugin_http;

GRANT SELECT ON api.parents TO plugin_http;
GRANT SELECT ON api.children TO plugin_http;
GRANT SELECT ON api.parent_reference TO plugin_http;
GRANT SELECT ON api.child_reference TO plugin_http;


-- 7. slow_rows (timeouts.hurl)

-- PostgreSQL applies a role setting only at login, and PostgREST switches roles with SET LOCAL ROLE.
-- So the timeout goes on the login role that PostgREST connects as. The fixture uses 2 s.
ALTER ROLE plugin_test SET statement_timeout = '2s';

CREATE TABLE api.slow_reference (
    id bigint
);

INSERT INTO api.slow_reference (id)
VALUES (1), (2), (3);

CREATE FUNCTION backends.http_slow_read(jsonb)
RETURNS SETOF record
LANGUAGE sql STABLE
SET search_path = pg_catalog
AS $$
    SELECT s.* FROM api.slow_reference AS s, pg_sleep(10)
$$;

COMMENT ON FUNCTION backends.http_slow_read(jsonb) IS
$$Reader of api.slow_rows
Sleeps 10 seconds and then returns every row. The role timeout of 2 seconds must end the request first.$$;





CREATE FOREIGN TABLE api.slow_rows (
    id bigint
)
SERVER plugin_http
OPTIONS (backends 'http_slow_read');
SELECT data_proxy.sdk_bind('api.slow_rows', 'backends.http_slow_read(jsonb)');

COMMENT ON FOREIGN TABLE api.slow_rows IS
$$Foreign table under test
Every read takes longer than the role timeout.$$;

COMMENT ON TABLE api.slow_reference IS
$$Rows of api.slow_rows
Three rows. Nothing compares them, because every request on api.slow_rows ends with the timeout.$$;

CREATE FUNCTION api.effective_timeout()
RETURNS text
LANGUAGE sql STABLE
AS $$
    SELECT current_setting('statement_timeout')
$$;

COMMENT ON FUNCTION api.effective_timeout() IS
$$The statement_timeout of the serving session
SECURITY INVOKER, so it reports the setting of the role that PostgREST switched to.$$;

REVOKE ALL ON FUNCTION backends.http_slow_read(jsonb) FROM public;
GRANT EXECUTE ON FUNCTION api.effective_timeout() TO plugin_http;
GRANT SELECT ON api.slow_rows TO plugin_http;
GRANT SELECT ON api.slow_reference TO plugin_http;


-- 8. keys (keys.hurl)

CREATE TABLE api.key_reference (
    id    uuid,
    label text
);

INSERT INTO api.key_reference (id, label)
VALUES
    ('00000000-0000-0000-0000-000000000000', 'nil'),
    ('00000000-0000-0000-0000-000000000001', 'one'),

    -- The text form is lowercase, whatever the input case.
    ('A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11', 'mixed-case'),
    ('ffffffff-ffff-ffff-ffff-ffffffffffff', 'max'),
    (NULL, 'null-key');

CREATE FUNCTION backends.http_key_read(request jsonb) RETURNS SETOF record
LANGUAGE sql STABLE SET search_path = pg_catalog AS $$ SELECT * FROM api.key_reference $$;

COMMENT ON FUNCTION backends.http_key_read(jsonb) IS
$$Reader of api.keys
Returns every row, because PostgreSQL rechecks every filter.
Sorts as the request says, because the table sets ordering and PostgreSQL then adds no sort.$$;

CREATE FOREIGN TABLE api.keys (
    id    uuid,
    label text
)
SERVER plugin_http
OPTIONS (backends 'http_key_read');
SELECT data_proxy.sdk_bind('api.keys', 'backends.http_key_read(jsonb)');

COMMENT ON FOREIGN TABLE api.keys IS
$$Foreign table under test
Must answer every request as api.key_reference does.$$;

COMMENT ON TABLE api.key_reference IS
$$Plain twin of api.keys
A uuid column with the nil and the maximum value, a mixed-case input and a NULL key.$$;

REVOKE ALL ON FUNCTION backends.http_key_read(jsonb) FROM public;
GRANT SELECT ON api.keys TO plugin_http;
GRANT SELECT ON api.key_reference TO plugin_http;


-- 9. moments (moments.hurl)

CREATE TABLE api.moment_reference (
    id    bigint,
    day   date,
    stamp timestamp,
    at    timestamptz
);

INSERT INTO api.moment_reference (id, day, stamp, at)
VALUES
    -- The epoch.
    (1, '1970-01-01', '1970-01-01 00:00:00', '1970-01-01 00:00:00+00'),

    -- A leap day, and microseconds in the last digit.
    (2, '2024-02-29', '2026-01-01 00:00:00.123456', '2026-03-08 06:59:59.999999+00'),

    -- New York skips 02:30 on this day and repeats 01:30 on 2026-11-01.
    (3, '2026-03-08', '2026-03-08 02:30:00', '2026-03-08 07:00:00+00'),
    (4, '2026-11-01', '2026-11-01 01:30:00', '2026-11-01 05:30:00+00'),

    -- The largest values.
    (5, '9999-12-31', '9999-12-31 23:59:59.999999', '2026-11-01 06:30:00+00'),
    (6, NULL, NULL, NULL);

CREATE FUNCTION backends.http_moment_read(request jsonb) RETURNS SETOF record
LANGUAGE sql STABLE SET search_path = pg_catalog AS $$ SELECT * FROM api.moment_reference $$;

COMMENT ON FUNCTION backends.http_moment_read(jsonb) IS
$$Reader of api.moments
Returns every row, because PostgreSQL rechecks every filter.
Sorts as the request says, because the table sets ordering and PostgreSQL then adds no sort.$$;

CREATE FOREIGN TABLE api.moments (
    id    bigint,
    day   date,
    stamp timestamp,
    at    timestamptz
)
SERVER plugin_http
OPTIONS (backends 'http_moment_read');
SELECT data_proxy.sdk_bind('api.moments', 'backends.http_moment_read(jsonb)');

COMMENT ON FOREIGN TABLE api.moments IS
$$Foreign table under test
Must answer every request as api.moment_reference does, in every time zone.$$;

COMMENT ON TABLE api.moment_reference IS
$$Plain twin of api.moments
A date, a timestamp and a timestamptz column with the epoch, a leap day, microseconds, the largest values, the New York skipped and repeated hours, and a NULL row.$$;

REVOKE ALL ON FUNCTION backends.http_moment_read(jsonb) FROM public;
GRANT SELECT ON api.moments TO plugin_http;
GRANT SELECT ON api.moment_reference TO plugin_http;


-- 10. texts (texts.hurl)

CREATE TABLE api.text_reference (
    id     bigint,
    label  text,
    code   text COLLATE "C",
    amount numeric(18,4)
);

INSERT INTO api.text_reference (id, label, code, amount)
VALUES
    (1, 'plain', 'plain', 1.5000),
    (2, 'trailing ', 'trailing ', -12.0001),
    (3, '', '', 0.0000),
    (4, 'it''s', 'it''s', 99999999999999.9999),
    (5, 'back\slash', 'back\slash', -99999999999999.9999),
    (6, 'é', 'é', 2.5000),
    (7, 'é', 'é', 7.0000),
    (8, 'Zed', 'Zed', NULL),
    (9, NULL, NULL, 0.1000);

CREATE FUNCTION backends.http_text_read(request jsonb) RETURNS SETOF record
LANGUAGE sql STABLE SET search_path = pg_catalog AS $$ SELECT * FROM api.text_reference $$;

COMMENT ON FUNCTION backends.http_text_read(jsonb) IS
$$Reader of api.texts
Returns every row, because PostgreSQL rechecks every filter.
Sorts as the request says, because the table sets ordering and PostgreSQL then adds no sort.$$;

CREATE FOREIGN TABLE api.texts (
    id     bigint,
    label  text,
    code   text COLLATE "C",
    amount numeric(18,4)
)
SERVER plugin_http
OPTIONS (backends 'http_text_read');
SELECT data_proxy.sdk_bind('api.texts', 'backends.http_text_read(jsonb)');

COMMENT ON FOREIGN TABLE api.texts IS
$$Foreign table under test
Must answer every request as api.text_reference does.$$;

COMMENT ON TABLE api.text_reference IS
$$Plain twin of api.texts
Text with a trailing space, an empty value, a quote, a backslash, a composed and a decomposed accent, a NULL, and a numeric(18,4) column with both extremes.$$;

REVOKE ALL ON FUNCTION backends.http_text_read(jsonb) FROM public;
GRANT SELECT ON api.texts TO plugin_http;
GRANT SELECT ON api.text_reference TO plugin_http;


-- 11. trees (trees.hurl)

CREATE TABLE api.tree_reference (
    id    bigint,
    flag  boolean,
    label text,
    day   date
);

INSERT INTO api.tree_reference (id, flag, label, day)
VALUES
    (1, true, 'a', '2024-01-01'),
    (2, false, 'b', '2024-02-29'),
    (3, NULL, 'c', NULL),
    (NULL, true, 'a', '2024-01-01'),
    (NULL, NULL, NULL, NULL),
    (1, NULL, 'b', '2025-03-04'),
    (2, true, NULL, '2024-01-01'),
    (3, false, 'a', NULL);

CREATE FUNCTION backends.http_tree_read(request jsonb) RETURNS SETOF record
LANGUAGE sql STABLE SET search_path = pg_catalog AS $$ SELECT * FROM api.tree_reference $$;

COMMENT ON FUNCTION backends.http_tree_read(jsonb) IS
$$Reader of api.trees
Returns every row, because PostgreSQL rechecks every filter.$$;

CREATE FOREIGN TABLE api.trees (
    id    bigint,
    flag  boolean,
    label text,
    day   date
)
SERVER plugin_http
OPTIONS (backends 'http_tree_read');
SELECT data_proxy.sdk_bind('api.trees', 'backends.http_tree_read(jsonb)');

COMMENT ON FOREIGN TABLE api.trees IS
$$Foreign table under test
Must answer every request as api.tree_reference does.$$;

COMMENT ON TABLE api.tree_reference IS
$$Plain twin of api.trees
Four column types with a NULL in each, so an OR, a NOT and an AND meet NULL in every branch.$$;

REVOKE ALL ON FUNCTION backends.http_tree_read(jsonb) FROM public;
GRANT SELECT ON api.trees TO plugin_http;
GRANT SELECT ON api.tree_reference TO plugin_http;


-- 12. summary_rows (summaries.hurl)

CREATE TABLE api.summary_reference (
    id     bigint,
    day    date,
    at     timestamptz,
    code   text COLLATE "C",
    amount numeric(18,4)
);

INSERT INTO api.summary_reference (id, day, at, code, amount)
VALUES
    (1, '2024-01-01', '2024-01-01 10:00:00+00', 'a', 1.5000),
    (2, '2024-02-29', '2024-03-10 07:30:00+00', 'a ', -12.0001),
    (3, NULL, NULL, NULL, NULL),
    (NULL, '2024-01-01', '2024-01-01 10:00:00+00', 'a', 1.5000),
    (1, '9999-12-31', '2026-11-01 06:30:00+00', '', 99999999999999.9999),
    (2, '1970-01-01', '1970-01-01 00:00:00+00', 'it''s', 0.0000);

CREATE FUNCTION backends.http_summary_read(request jsonb) RETURNS SETOF record
LANGUAGE sql STABLE SET search_path = pg_catalog AS $$ SELECT * FROM api.summary_reference $$;

COMMENT ON FUNCTION backends.http_summary_read(jsonb) IS
$$Reader of api.summary_rows
Returns every row and ignores the request.$$;





CREATE FOREIGN TABLE api.summary_rows (
    id     bigint,
    day    date,
    at     timestamptz,
    code   text COLLATE "C",
    amount numeric(18,4)
)
SERVER plugin_http
OPTIONS (backends 'http_summary_read');
SELECT data_proxy.sdk_bind('api.summary_rows', 'backends.http_summary_read(jsonb)');

COMMENT ON FOREIGN TABLE api.summary_rows IS
$$Foreign table under test
Must answer every request as api.summary_reference does.$$;

COMMENT ON TABLE api.summary_reference IS
$$Plain twin of api.summary_rows
A date, a timestamptz, a text under C and a numeric(18,4) column with NULLs, a trailing space, both extremes and a duplicate.$$;

REVOKE ALL ON FUNCTION backends.http_summary_read(jsonb) FROM public;
GRANT SELECT ON api.summary_rows TO plugin_http;
GRANT SELECT ON api.summary_reference TO plugin_http;


-- 13. page_rows (pages.hurl)

CREATE TABLE api.page_reference (
    id    bigint NOT NULL,
    grp   bigint,
    label text COLLATE "C"
);

INSERT INTO api.page_reference (id, grp, label)
VALUES
    (1, 1, 'a'), (2, 1, 'b'), (3, 1, 'c'), (4, 2, 'd'), (5, 2, 'e'),
    (6, 3, 'f'), (7, NULL, 'g'), (8, NULL, 'h'), (9, 4, 'i'), (10, 4, NULL);





CREATE FUNCTION backends.http_page_read(request jsonb) RETURNS SETOF record
LANGUAGE sql STABLE SET search_path = pg_catalog AS $$ SELECT * FROM api.page_reference $$;

COMMENT ON FUNCTION backends.http_page_read(jsonb) IS
$$Reader of api.pages
Applies the pushed predicates, sorts as the request says and cuts the rows at the limit, as the real reader does.$$;

CREATE FOREIGN TABLE api.pages (
    id    bigint NOT NULL,
    grp   bigint,
    label text COLLATE "C"
)
SERVER plugin_http
OPTIONS (backends 'http_page_read', unique_key 'id');
SELECT data_proxy.sdk_bind('api.pages', 'backends.http_page_read(jsonb)');

COMMENT ON FOREIGN TABLE api.pages IS
$$Foreign table under test
Must answer every page request as api.page_reference does.$$;

COMMENT ON TABLE api.page_reference IS
$$Plain twin of api.pages
Ten rows in four groups, so the first order key has ties, with a NULL group and a NULL label.$$;

REVOKE ALL ON FUNCTION backends.http_page_read(jsonb) FROM public;
GRANT SELECT ON api.pages TO plugin_http;
GRANT SELECT ON api.page_reference TO plugin_http;


-- 14. ops (operators.hurl)

CREATE TABLE api.ops_reference (
    id   bigint,
    flag boolean,
    name text,
    tags text[],
    doc  jsonb,
    ts   tsvector,
    span int4range
);

INSERT INTO api.ops_reference (id, flag, name, tags, doc, ts, span)
VALUES
    (1, true, 'alpha', ARRAY['a', 'b'], '{"k":1,"j":2}', 'alpha beta'::tsvector, '[1,5)'),
    (2, false, 'Beta', ARRAY['b'], '{"k":2}', 'beta gamma'::tsvector, '[3,9)'),
    (3, NULL, 'gamma', ARRAY['c', 'd'], '{"j":2}', 'delta'::tsvector, '[10,20)'),

    -- Every column is NULL but the flag: tests NULL under isdistinct, not.in and the array operators.
    (NULL, true, NULL, NULL, NULL, NULL, NULL);

CREATE FUNCTION backends.http_ops_read(jsonb)
RETURNS SETOF record
LANGUAGE sql STABLE
SET search_path = pg_catalog
AS $$
    SELECT id, flag, name, tags, doc, ts, span
    FROM api.ops_reference
$$;

COMMENT ON FUNCTION backends.http_ops_read(jsonb) IS
$$Reader of api.ops
Returns every row and ignores the request, because PostgreSQL rechecks every filter.$$;

CREATE FOREIGN TABLE api.ops (
    id   bigint,
    flag boolean,
    name text,
    tags text[],
    doc  jsonb,
    ts   tsvector,
    span int4range
)
SERVER plugin_http
OPTIONS (backends 'http_ops_read');
SELECT data_proxy.sdk_bind('api.ops', 'backends.http_ops_read(jsonb)');

COMMENT ON FOREIGN TABLE api.ops IS
$$Foreign table under test
Must answer every operator that PostgREST sends as api.ops_reference does. Most of them stay local, and the check is that the rows still match.$$;

COMMENT ON TABLE api.ops_reference IS
$$Plain twin of api.ops
Four rows with a text array, jsonb, a text search vector and a range, and one row of NULLs.$$;

REVOKE ALL ON FUNCTION backends.http_ops_read(jsonb) FROM public;
GRANT SELECT ON api.ops TO plugin_http;
GRANT SELECT ON api.ops_reference TO plugin_http;


-- 15. who (identity.hurl)

CREATE FUNCTION backends.http_who_read(jsonb)
RETURNS SETOF record
LANGUAGE sql STABLE
SET search_path = pg_catalog
AS $$
    SELECT n::bigint, nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub'
    FROM generate_series(1, 2) AS series (n)
$$;

COMMENT ON FUNCTION backends.http_who_read(jsonb) IS
$$Reader of api.who
Tags each row with the sub claim of the current request. PostgREST sets request.jwt.claims for each request, so a row of another caller shows at once.$$;

CREATE FOREIGN TABLE api.who (
    id    bigint,
    owner text
)
SERVER plugin_http
OPTIONS (backends 'http_who_read');
SELECT data_proxy.sdk_bind('api.who', 'backends.http_who_read(jsonb)');

COMMENT ON FOREIGN TABLE api.who IS
$$Foreign table under test
Returns two rows that carry the subject of the request. The Hurl file sends several subjects over the one pooled connection.$$;

REVOKE ALL ON FUNCTION backends.http_who_read(jsonb) FROM public;
GRANT SELECT ON api.who TO plugin_http;


-- 16. policy (policy.hurl)

CREATE FUNCTION api.units()
RETURNS text[]
LANGUAGE sql STABLE
AS $$
    SELECT coalesce(
        string_to_array(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'units', ','),
        '{}'
    )
$$;

COMMENT ON FUNCTION api.units() IS
$$Units of the current request
Reads the units claim of the token, as a row-level security policy reads the claims. The policy of api.policy_rows calls it, and the plugin evaluates it again at the start of each scan.$$;

CREATE FUNCTION backends.http_policy_read(jsonb)
RETURNS SETOF record
LANGUAGE sql STABLE
SET search_path = pg_catalog
AS $$
    SELECT n::bigint, (ARRAY['a', 'a', 'b', 'c', 'b'])[n]
    FROM generate_series(1, 5) AS series (n)
$$;

COMMENT ON FUNCTION backends.http_policy_read(jsonb) IS
$$Reader of api.policy_rows
Returns five rows in three units. The reader applies no policy, so the policy of the table is what the test shows.$$;

CREATE TABLE api.policy_rows (
    id   bigint,
    unit text
)
PARTITION BY RANGE (id);

CREATE FOREIGN TABLE api.policy_rows_part
PARTITION OF api.policy_rows FOR VALUES FROM (0) TO (1000)
SERVER plugin_http
OPTIONS (backends 'http_policy_read');
SELECT data_proxy.sdk_bind('api.policy_rows_part', 'backends.http_policy_read(jsonb)');

ALTER TABLE api.policy_rows ENABLE ROW LEVEL SECURITY;

CREATE POLICY units_of_the_token ON api.policy_rows
USING (unit = ANY (api.units()));

COMMENT ON TABLE api.policy_rows IS
$$Table with a row-level security policy
The policy keeps the rows whose unit is in the units claim of the token. The foreign partition returns every row, and the policy does the filtering.$$;

REVOKE ALL ON FUNCTION backends.http_policy_read(jsonb) FROM public;
GRANT EXECUTE ON FUNCTION api.units() TO plugin_http;
GRANT SELECT ON api.policy_rows, api.policy_rows_part TO plugin_http;
