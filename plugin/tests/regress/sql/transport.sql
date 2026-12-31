\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;
SET timezone = 'America/Sao_Paulo';
SELECT duckdb.raw_query($q$LOAD httpfs; LOAD postgres_scanner; LOAD ducklake;
ATTACH 'ducklake:ducklake_catalog' AS transport_writer
(DATA_PATH 's3://test-bucket/plugin/', METADATA_SCHEMA 'default__plugin');
CREATE TABLE transport_writer.transport_rows (
 id BIGINT, small SMALLINT, middle INTEGER, flag BOOLEAN, identity UUID, day DATE,
 stamp TIMESTAMP, instant TIMESTAMPTZ, amount DECIMAL(10,5), wide DECIMAL(38,9),
 rounded DECIMAL(10,5), label VARCHAR, payload VARIANT, fraction DOUBLE, nanos TIMESTAMP_NS);
INSERT INTO transport_writer.transport_rows VALUES
 (-9223372036854775808,-32768,-2147483648,true,'00000000-0000-0000-0000-000000000000',DATE '0001-01-01 (BC)',
 TIMESTAMP '0001-01-01 (BC)',TIMESTAMPTZ '2026-01-01 00:00:00.123456+03',1.23456,
 99999999999999999999999999999.123456789,1.23456,'á''quote',{'items':[1,NULL]}::VARIANT,'NaN'::DOUBLE,TIMESTAMP_NS '2026-01-01 00:00:00.123456789'),
 (9223372036854775807,32767,2147483647,false,'ffffffff-ffff-ffff-ffff-ffffffffffff',DATE 'infinity',
 TIMESTAMP 'infinity',TIMESTAMPTZ 'infinity',-99999.99999,
 -99999999999999999999999999999.123456789,-1.23556,'',NULL,'Infinity'::DOUBLE,NULL),
 (0,0,0,NULL,NULL,DATE '-infinity',TIMESTAMP '-infinity',TIMESTAMPTZ '-infinity',NULL,NULL,NULL,NULL,NULL,'-Infinity'::DOUBLE,NULL),
 (1,1,1,true,'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11',DATE '2026-01-01',TIMESTAMP '2026-01-01 00:00:00.123456',NULL,0,0,0,'minus zero',NULL,-0.0::DOUBLE,NULL),
 (NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL)$q$);
CREATE TABLE plugin_test.transport_reference (
 id bigint, small smallint, middle integer, flag boolean, identity uuid, day date,
 stamp timestamp, instant timestamptz, amount numeric(10,5), wide numeric(38,9),
 rounded numeric(9,2), label text, payload jsonb, fraction double precision, nanos timestamp);
INSERT INTO plugin_test.transport_reference VALUES
 (-9223372036854775808,-32768,-2147483648,true,'00000000-0000-0000-0000-000000000000','0001-01-01 BC',
 '0001-01-01 BC','2026-01-01 00:00:00.123456+03',1.23456,99999999999999999999999999999.123456789,1.23456,'á''quote','{"items":[1,null]}','NaN','2026-01-01 00:00:00.123456'),
 (9223372036854775807,32767,2147483647,false,'ffffffff-ffff-ffff-ffff-ffffffffffff','infinity',
 'infinity','infinity',-99999.99999,-99999999999999999999999999999.123456789,-1.23556,'',NULL,'Infinity',NULL),
 (0,0,0,NULL,NULL,'-infinity','-infinity','-infinity',NULL,NULL,NULL,NULL,NULL,'-Infinity',NULL),
 (1,1,1,true,'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11','2026-01-01','2026-01-01 00:00:00.123456',NULL,0,0,0,'minus zero',NULL,'-0',NULL),
 (NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL);
SELECT data_proxy.publish('default__plugin','transport', '{
  "source": "p.default__plugin.transport_rows",
  "scope": "default.plugin.rows",
  "claim": "app.claim_sub",
  "settings": {
    "data_path": "s3://test-bucket/plugin/"
  },
  "rls": [],
  "columns": [
    {
      "name": "id",
      "type": "bigint",
      "source_type": "BIGINT"
    },
    {
      "name": "small",
      "type": "smallint",
      "source_type": "SMALLINT"
    },
    {
      "name": "middle",
      "type": "integer",
      "source_type": "INTEGER"
    },
    {
      "name": "flag",
      "type": "boolean",
      "source_type": "BOOLEAN"
    },
    {
      "name": "identity",
      "type": "uuid",
      "source_type": "UUID"
    },
    {
      "name": "day",
      "type": "date",
      "source_type": "DATE"
    },
    {
      "name": "stamp",
      "type": "timestamp",
      "source_type": "TIMESTAMP"
    },
    {
      "name": "instant",
      "type": "timestamptz",
      "source_type": "TIMESTAMPTZ"
    },
    {
      "name": "amount",
      "type": "numeric(10,5)",
      "source_type": "DECIMAL(10,5)"
    },
    {
      "name": "wide",
      "type": "numeric(38,9)",
      "source_type": "DECIMAL(38,9)"
    },
    {
      "name": "rounded",
      "type": "numeric(9,2)",
      "source_type": "DECIMAL(10,5)"
    },
    {
      "name": "label",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "payload",
      "type": "jsonb",
      "source_type": "VARIANT"
    },
    {
      "name": "fraction",
      "type": "double precision",
      "source_type": "DOUBLE"
    },
    {
      "name": "nanos",
      "type": "timestamp",
      "source_type": "TIMESTAMP_NS"
    }
  ],
  "backends": [
    {
      "backend": "duckdb",
      "source": "ducklake",
      "coverage": "synced"
    }
  ]
}');
ALTER FOREIGN TABLE default__plugin.transport ALTER COLUMN amount TYPE numeric(10,5), ALTER COLUMN wide TYPE numeric(38,9), ALTER COLUMN rounded TYPE numeric(9,2);
INSERT INTO data_proxy.state VALUES ('p.default__plugin.transport_rows','{"strategy":"full","signature":"transport"}');
SELECT plugin_test.authenticate('all');
DO $$
DECLARE actual record; expected record;
BEGIN
  IF EXISTS(SELECT * FROM default__plugin.transport EXCEPT ALL SELECT * FROM plugin_test.transport_reference)
    OR EXISTS(SELECT * FROM plugin_test.transport_reference EXCEPT ALL SELECT * FROM default__plugin.transport) THEN
    RAISE EXCEPTION 'transport differs from native rows';
  END IF;
  IF (SELECT float8send(fraction) FROM default__plugin.transport WHERE id=1)
    IS DISTINCT FROM (SELECT float8send(fraction) FROM plugin_test.transport_reference WHERE id=1) THEN
    RAISE EXCEPTION 'transport changes negative zero';
  END IF;
  SELECT avg(id) AS ids,avg(amount) AS amounts INTO actual FROM default__plugin.transport;
  SELECT avg(id) AS ids,avg(amount) AS amounts INTO expected FROM plugin_test.transport_reference;
  IF actual IS DISTINCT FROM expected
    OR actual.ids::text IS DISTINCT FROM expected.ids::text
    OR actual.amounts::text IS DISTINCT FROM expected.amounts::text THEN
    RAISE EXCEPTION 'native averages differ: % / %',actual,expected;
  END IF;
END$$;
SELECT duckdb.raw_query('INSERT INTO transport_writer.transport_rows(id,day) VALUES (42, DATE ''5000-01-01 (BC)'')');
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
SELECT id FROM default__plugin.transport;
\set ON_ERROR_STOP on
SELECT :'SQLSTATE' = 'XX000' AS date_rejected \gset
\if :date_rejected
\else
  DO $$ BEGIN RAISE EXCEPTION 'native transport accepted a date outside PostgreSQL bounds'; END $$;
\endif
SELECT duckdb.raw_query('UPDATE transport_writer.transport_rows SET day=NULL,stamp=TIMESTAMP ''5000-01-01 (BC)'' WHERE id=42');
\set ON_ERROR_STOP off
SELECT id FROM default__plugin.transport;
\set ON_ERROR_STOP on
SELECT :'SQLSTATE' = 'XX000' AS timestamp_rejected \gset
\if :timestamp_rejected
\else
  DO $$ BEGIN RAISE EXCEPTION 'native transport accepted a timestamp outside PostgreSQL bounds'; END $$;
\endif
\set VERBOSITY default
SELECT duckdb.raw_query('DELETE FROM transport_writer.transport_rows WHERE id=42');
SELECT duckdb.raw_query('DELETE FROM transport_writer.transport_rows; ALTER TABLE transport_writer.transport_rows ALTER COLUMN amount TYPE DECIMAL(38,1)');
ALTER FOREIGN TABLE default__plugin.transport ALTER COLUMN amount TYPE smallint;
SELECT duckdb.raw_query('DELETE FROM transport_writer.transport_rows; INSERT INTO transport_writer.transport_rows(amount) VALUES (1.9),(-1.9),(32767.9),(-32768.9),(NULL)');
DO $$ DECLARE actual text; BEGIN
  SELECT string_agg(coalesce(amount::text,'NULL'),',' ORDER BY amount NULLS LAST) INTO actual FROM default__plugin.transport;
  IF actual IS DISTINCT FROM '-32768,-1,1,32767,NULL' THEN
    RAISE EXCEPTION 'smallint truncation differs: %',actual;
  END IF;
END $$;
ALTER FOREIGN TABLE default__plugin.transport ALTER COLUMN amount TYPE integer;
SELECT duckdb.raw_query('DELETE FROM transport_writer.transport_rows; INSERT INTO transport_writer.transport_rows(amount) VALUES (1.9),(-1.9),(2147483647.9),(-2147483648.9),(NULL)');
DO $$ DECLARE actual text; BEGIN
  SELECT string_agg(coalesce(amount::text,'NULL'),',' ORDER BY amount NULLS LAST) INTO actual FROM default__plugin.transport;
  IF actual IS DISTINCT FROM '-2147483648,-1,1,2147483647,NULL' THEN
    RAISE EXCEPTION 'integer truncation differs: %',actual;
  END IF;
END $$;
ALTER FOREIGN TABLE default__plugin.transport ALTER COLUMN amount TYPE bigint;
SELECT duckdb.raw_query('DELETE FROM transport_writer.transport_rows; INSERT INTO transport_writer.transport_rows(amount) VALUES (1.9),(-1.9),(9223372036854775807.9),(-9223372036854775808.9),(NULL)');
DO $$ DECLARE actual text; BEGIN
  SELECT string_agg(coalesce(amount::text,'NULL'),',' ORDER BY amount NULLS LAST) INTO actual FROM default__plugin.transport;
  IF actual IS DISTINCT FROM '-9223372036854775808,-1,1,9223372036854775807,NULL' THEN
    RAISE EXCEPTION 'bigint truncation differs: %',actual;
  END IF;
END $$;
ALTER FOREIGN TABLE default__plugin.transport ALTER COLUMN amount TYPE smallint;
SELECT duckdb.raw_query('DELETE FROM transport_writer.transport_rows; INSERT INTO transport_writer.transport_rows(amount) VALUES (32768.9)');
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
SELECT amount FROM default__plugin.transport;
\set ON_ERROR_STOP on
SELECT :'SQLSTATE' = '22003' AS overflow_rejected \gset
\if :overflow_rejected
\else
  DO $$ BEGIN RAISE EXCEPTION 'smallint overflow did not raise 22003'; END $$;
\endif
\set VERBOSITY default
SELECT duckdb.raw_query('DELETE FROM transport_writer.transport_rows; INSERT INTO transport_writer.transport_rows(amount) VALUES (-32769.9)');
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
SELECT amount FROM default__plugin.transport;
\set ON_ERROR_STOP on
SELECT :'SQLSTATE' = '22003' AS overflow_rejected \gset
\if :overflow_rejected
\else
  DO $$ BEGIN RAISE EXCEPTION 'smallint overflow did not raise 22003'; END $$;
\endif
\set VERBOSITY default
ALTER FOREIGN TABLE default__plugin.transport ALTER COLUMN amount TYPE integer;
SELECT duckdb.raw_query('DELETE FROM transport_writer.transport_rows; INSERT INTO transport_writer.transport_rows(amount) VALUES (2147483648.9)');
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
SELECT amount FROM default__plugin.transport;
\set ON_ERROR_STOP on
SELECT :'SQLSTATE' = '22003' AS overflow_rejected \gset
\if :overflow_rejected
\else
  DO $$ BEGIN RAISE EXCEPTION 'integer overflow did not raise 22003'; END $$;
\endif
\set VERBOSITY default
SELECT duckdb.raw_query('DELETE FROM transport_writer.transport_rows; INSERT INTO transport_writer.transport_rows(amount) VALUES (-2147483649.9)');
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
SELECT amount FROM default__plugin.transport;
\set ON_ERROR_STOP on
SELECT :'SQLSTATE' = '22003' AS overflow_rejected \gset
\if :overflow_rejected
\else
  DO $$ BEGIN RAISE EXCEPTION 'integer overflow did not raise 22003'; END $$;
\endif
\set VERBOSITY default
ALTER FOREIGN TABLE default__plugin.transport ALTER COLUMN amount TYPE bigint;
SELECT duckdb.raw_query('DELETE FROM transport_writer.transport_rows; INSERT INTO transport_writer.transport_rows(amount) VALUES (9223372036854775808.9)');
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
SELECT amount FROM default__plugin.transport;
\set ON_ERROR_STOP on
SELECT :'SQLSTATE' = '22003' AS overflow_rejected \gset
\if :overflow_rejected
\else
  DO $$ BEGIN RAISE EXCEPTION 'bigint overflow did not raise 22003'; END $$;
\endif
\set VERBOSITY default
SELECT duckdb.raw_query('DELETE FROM transport_writer.transport_rows; INSERT INTO transport_writer.transport_rows(amount) VALUES (-9223372036854775809.9)');
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
SELECT amount FROM default__plugin.transport;
\set ON_ERROR_STOP on
SELECT :'SQLSTATE' = '22003' AS overflow_rejected \gset
\if :overflow_rejected
\else
  DO $$ BEGIN RAISE EXCEPTION 'bigint overflow did not raise 22003'; END $$;
\endif
\set VERBOSITY default
DO $$ DECLARE value numeric; BEGIN
  FOREACH value IN ARRAY ARRAY['NaN'::numeric,'Infinity'::numeric,'-Infinity'::numeric] LOOP
    BEGIN
      PERFORM trunc(value)::bigint;
      RAISE EXCEPTION 'non-finite numeric converted to bigint';
    EXCEPTION WHEN feature_not_supported THEN NULL;
    END;
  END LOOP;
END $$;
DROP FOREIGN TABLE default__plugin.transport;
DROP TABLE plugin_test.transport_reference;
DELETE FROM data_proxy.meta WHERE table_name='transport';
DELETE FROM data_proxy.state WHERE table_name='p.default__plugin.transport_rows';
SELECT duckdb.raw_query('DROP TABLE transport_writer.transport_rows');
RESET timezone;
\o
SELECT 'pg_data_proxy native transport passed';
