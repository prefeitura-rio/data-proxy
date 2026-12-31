\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;
SET timezone = 'America/Sao_Paulo';
SELECT duckdb.raw_query($q$LOAD httpfs; LOAD postgres_scanner; LOAD ducklake;
ATTACH 'ducklake:ducklake_catalog' AS auto_writer (DATA_PATH 's3://test-bucket/plugin/', METADATA_SCHEMA 'default__plugin');
CREATE TABLE auto_writer.transport_auto_rows (
 "id" BIGINT,
 "wide_int" INTEGER,
 "narrow_int" INTEGER,
 "rounded" DECIMAL(10,5),
 "stamp" TIMESTAMP,
 "instant" TIMESTAMPTZ,
 "clock" TIME,
 "offset" TIMETZ,
 "period" INTERVAL,
 "bytes" BLOB,
 "numbers" INTEGER[],
 "words" VARCHAR[],
 "parsed" VARCHAR,
 "nested" VARIANT,
 "nanos" TIMESTAMP_NS,
 "nanos_text" TIMESTAMP_NS,
 "real" FLOAT,
 "matrix" INTEGER[][],
 "whole" BIGINT);
INSERT INTO auto_writer.transport_auto_rows VALUES
 (1,'-2147483648'::INTEGER,-32768,1.23556,TIMESTAMP '2026-01-01 12:34:56.123567',TIMESTAMPTZ '2026-01-01 12:34:56.123567+03',TIME '23:59:59.123567',TIMETZ '12:34:56.123567+03',
  INTERVAL '2 months 3 days 04:05:06.654000','\x00\xAB'::BLOB,[1,NULL,3],['comma, quote" back\slash',NULL],'+1.23556',{'values':[1,NULL]}::VARIANT,TIMESTAMP_NS
  '2026-01-01 00:00:00.123456789',TIMESTAMP_NS '2026-01-01 00:00:00.123456789',1.1234568,[[1,NULL],[2,3]],9223372036854775807),
 (2,2147483647,32767,-1.23556,TIMESTAMP '2026-01-01 12:34:56.123456',TIMESTAMPTZ '2026-01-01 12:34:56.123456+03',TIME '23:59:59.123456',TIMETZ '12:34:56.123456-03',INTERVAL
  '1 months 2 days 03:04:05.123000','\x5C'::BLOB,[],[],'-1.23556',[1,2]::VARIANT,TIMESTAMP_NS '1969-12-31 23:59:59.999999999',TIMESTAMP_NS '1969-12-31 23:59:59.999999999',
  '-0'::FLOAT,[],-9223372036854775808),
 (3,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL)$q$);
CREATE TABLE plugin_test.transport_auto_reference (
 "id" bigint,
 "wide_int" bigint,
 "narrow_int" smallint,
 "rounded" numeric(9,2),
 "stamp" timestamp(3),
 "instant" timestamptz(3),
 "clock" time(3),
 "offset" timetz(3),
 "period" interval(0),
 "bytes" bytea,
 "numbers" integer[],
 "words" text[],
 "parsed" numeric(9,2),
 "nested" jsonb,
 "nanos" timestamp,
 "nanos_text" text,
 "real" double precision,
 "matrix" integer[],
 "whole" numeric(20,0));
INSERT INTO plugin_test.transport_auto_reference VALUES
 (1,-2147483648,-32768,1.23556,'2026-01-01 12:34:56.123567','2026-01-01 12:34:56.123567+03','23:59:59.123567','12:34:56.123567+03','2 months 3 days 04:05:06.654000',decode('00ab',
  'hex'),ARRAY[1,NULL,3],ARRAY['comma, quote" back\slash',NULL],1.23556,'{"values":[1,null]}','2026-01-01 00:00:00.123456','2026-01-01 00:00:00.123456789',1.1234568::real::double
  precision,ARRAY[[1,NULL],[2,3]],9223372036854775807),
 (2,2147483647,32767,-1.23556,'2026-01-01 12:34:56.123456','2026-01-01 12:34:56.123456+03','23:59:59.123456','12:34:56.123456-03','1 months 2 days 03:04:05.123000',decode('5c',
  'hex'),ARRAY[]::integer[],ARRAY[]::text[],-1.23556,'[1,2]','1970-01-01 00:00:00','1969-12-31 23:59:59.999999999','-0'::double precision,ARRAY[]::integer[],-9223372036854775808),
 (3,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL);
SELECT data_proxy.publish('default__plugin','transport_auto','{
  "source": "p.default__plugin.transport_auto_rows",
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
      "name": "wide_int",
      "type": "bigint",
      "source_type": "INTEGER"
    },
    {
      "name": "narrow_int",
      "type": "smallint",
      "source_type": "INTEGER"
    },
    {
      "name": "rounded",
      "type": "numeric(9,2)",
      "source_type": "DECIMAL(10,5)"
    },
    {
      "name": "stamp",
      "type": "timestamp(3)",
      "source_type": "TIMESTAMP"
    },
    {
      "name": "instant",
      "type": "timestamptz(3)",
      "source_type": "TIMESTAMPTZ"
    },
    {
      "name": "clock",
      "type": "time(3)",
      "source_type": "TIME"
    },
    {
      "name": "offset",
      "type": "timetz(3)",
      "source_type": "TIMETZ"
    },
    {
      "name": "period",
      "type": "interval(0)",
      "source_type": "INTERVAL"
    },
    {
      "name": "bytes",
      "type": "bytea",
      "source_type": "BLOB"
    },
    {
      "name": "numbers",
      "type": "integer[]",
      "source_type": "INTEGER[]"
    },
    {
      "name": "words",
      "type": "text[]",
      "source_type": "VARCHAR[]"
    },
    {
      "name": "parsed",
      "type": "numeric(9,2)",
      "source_type": "VARCHAR"
    },
    {
      "name": "nested",
      "type": "jsonb",
      "source_type": "VARIANT"
    },
    {
      "name": "nanos",
      "type": "timestamp",
      "source_type": "TIMESTAMP_NS"
    },
    {
      "name": "nanos_text",
      "type": "text",
      "source_type": "TIMESTAMP_NS"
    },
    {
      "name": "real",
      "type": "double precision",
      "source_type": "FLOAT"
    },
    {
      "name": "matrix",
      "type": "integer[]",
      "source_type": "INTEGER[][]"
    },
    {
      "name": "whole",
      "type": "numeric(20,0)",
      "source_type": "BIGINT"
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
ALTER FOREIGN TABLE default__plugin.transport_auto ALTER COLUMN "rounded" TYPE numeric(9,2), ALTER COLUMN "stamp" TYPE timestamp(3), ALTER COLUMN "instant" TYPE timestamptz(3),
  ALTER COLUMN "clock" TYPE time(3), ALTER COLUMN "offset" TYPE timetz(3), ALTER COLUMN "period" TYPE interval(0), ALTER COLUMN "parsed" TYPE numeric(9,2), ALTER COLUMN "whole" TYPE numeric(20,0);
INSERT INTO data_proxy.state VALUES ('p.default__plugin.transport_auto_rows','{"strategy":"full","signature":"transport-auto"}');
SELECT plugin_test.authenticate('all');
DO $$ BEGIN
  IF EXISTS(SELECT * FROM default__plugin.transport_auto EXCEPT ALL SELECT * FROM plugin_test.transport_auto_reference)
    OR EXISTS(SELECT * FROM plugin_test.transport_auto_reference EXCEPT ALL SELECT * FROM default__plugin.transport_auto) THEN
    RAISE EXCEPTION 'automatic conversions differ from native reference';
  END IF;
  IF (SELECT float8send("real") FROM default__plugin.transport_auto WHERE id=2)
    IS DISTINCT FROM (SELECT float8send("real") FROM plugin_test.transport_auto_reference WHERE id=2) THEN
    RAISE EXCEPTION 'native real widening changes negative zero';
  END IF;
END $$;
SELECT duckdb.raw_query('INSERT INTO auto_writer.transport_auto_rows(id,narrow_int) VALUES(42,32768)');
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
SELECT id FROM default__plugin.transport_auto;
\set ON_ERROR_STOP on
SELECT :'SQLSTATE' = '22003' AS overflow_rejected \gset
\if :overflow_rejected
\else
  DO $$ BEGIN RAISE EXCEPTION 'integer narrowing accepted overflow'; END $$;
\endif
\set VERBOSITY default
DROP FOREIGN TABLE default__plugin.transport_auto;
DROP TABLE plugin_test.transport_auto_reference;
DELETE FROM data_proxy.meta WHERE table_name='transport_auto';
DELETE FROM data_proxy.state WHERE table_name='p.default__plugin.transport_auto_rows';
SELECT duckdb.raw_query('DROP TABLE auto_writer.transport_auto_rows');
RESET timezone;
\o
SELECT 'pg_data_proxy automatic transport passed';
