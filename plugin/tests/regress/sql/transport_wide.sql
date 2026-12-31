\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages=warning;
SELECT duckdb.raw_query('LOAD ducklake; ATTACH ''ducklake:ducklake_catalog'' AS wide_writer (DATA_PATH ''s3://test-bucket/plugin/'',METADATA_SCHEMA ''default__plugin'')');
SELECT duckdb.raw_query('CREATE TABLE wide_writer.wide_transport AS SELECT
    CASE WHEN (i+0)%7=0 THEN NULL ELSE ''c0-'' || i::VARCHAR || repeat(''x'',1) END AS c0,CASE WHEN (i+1)%7=0 THEN NULL ELSE ''c1-'' ||
  i::VARCHAR || repeat(''x'',2) END AS c1,CASE WHEN (i+2)%7=0 THEN NULL ELSE ''c2-'' || i::VARCHAR || repeat(''x'',3) END AS c2,CASE WHEN (i+3)%7=0 THEN NULL ELSE ''c3-'' || i::VARCHAR ||
  repeat(''x'',4) END AS c3,CASE WHEN (i+4)%7=0 THEN NULL ELSE ''c4-'' || i::VARCHAR || repeat(''x'',5) END AS c4,CASE WHEN (i+5)%7=0 THEN NULL ELSE ''c5-'' || i::VARCHAR || repeat(''x'',6)
  END AS c5,CASE WHEN (i+6)%7=0 THEN NULL ELSE ''c6-'' || i::VARCHAR || repeat(''x'',7) END AS c6,CASE WHEN (i+7)%7=0 THEN NULL ELSE ''c7-'' || i::VARCHAR || repeat(''x'',8) END AS c7,CASE
  WHEN (i+8)%7=0 THEN NULL ELSE ''c8-'' || i::VARCHAR || repeat(''x'',9) END AS c8,CASE WHEN (i+9)%7=0 THEN NULL ELSE ''c9-'' || i::VARCHAR || repeat(''x'',1) END AS c9,CASE WHEN (i+10)%7=0
  THEN NULL ELSE ''c10-'' || i::VARCHAR || repeat(''x'',2) END AS c10,CASE WHEN (i+11)%7=0 THEN NULL ELSE ''c11-'' || i::VARCHAR || repeat(''x'',3) END AS c11,CASE WHEN (i+12)%7=0 THEN NULL
  ELSE ''c12-'' || i::VARCHAR || repeat(''x'',4) END AS c12,CASE WHEN (i+13)%7=0 THEN NULL ELSE ''c13-'' || i::VARCHAR || repeat(''x'',5) END AS c13,CASE WHEN (i+14)%7=0 THEN NULL ELSE
  ''c14-'' || i::VARCHAR || repeat(''x'',6) END AS c14,CASE WHEN (i+15)%7=0 THEN NULL ELSE ''c15-'' || i::VARCHAR || repeat(''x'',7) END AS c15,CASE WHEN (i+16)%7=0 THEN NULL ELSE ''c16-'' ||
  i::VARCHAR || repeat(''x'',8) END AS c16,CASE WHEN (i+17)%7=0 THEN NULL ELSE ''c17-'' || i::VARCHAR || repeat(''x'',9) END AS c17,CASE WHEN (i+18)%7=0 THEN NULL ELSE ''c18-'' ||
  i::VARCHAR || repeat(''x'',1) END AS c18,CASE WHEN (i+19)%7=0 THEN NULL ELSE ''c19-'' || i::VARCHAR || repeat(''x'',2) END AS c19,CASE WHEN (i+20)%7=0 THEN NULL ELSE ''c20-'' ||
  i::VARCHAR || repeat(''x'',3) END AS c20,CASE WHEN (i+21)%7=0 THEN NULL ELSE ''c21-'' || i::VARCHAR || repeat(''x'',4) END AS c21,CASE WHEN (i+22)%7=0 THEN NULL ELSE ''c22-'' ||
  i::VARCHAR || repeat(''x'',5) END AS c22,CASE WHEN (i+23)%7=0 THEN NULL ELSE ''c23-'' || i::VARCHAR || repeat(''x'',6) END AS c23,CASE WHEN (i+24)%7=0 THEN NULL ELSE ''c24-'' ||
  i::VARCHAR || repeat(''x'',7) END AS c24,CASE WHEN (i+25)%7=0 THEN NULL ELSE ''c25-'' || i::VARCHAR || repeat(''x'',8) END AS c25,CASE WHEN (i+26)%7=0 THEN NULL ELSE ''c26-'' ||
  i::VARCHAR || repeat(''x'',9) END AS c26,CASE WHEN (i+27)%7=0 THEN NULL ELSE ''c27-'' || i::VARCHAR || repeat(''x'',1) END AS c27,CASE WHEN (i+28)%7=0 THEN NULL ELSE ''c28-'' ||
  i::VARCHAR || repeat(''x'',2) END AS c28,CASE WHEN (i+29)%7=0 THEN NULL ELSE ''c29-'' || i::VARCHAR || repeat(''x'',3) END AS c29,CASE WHEN (i+30)%7=0 THEN NULL ELSE ''c30-'' ||
  i::VARCHAR || repeat(''x'',4) END AS c30,CASE WHEN (i+31)%7=0 THEN NULL ELSE ''c31-'' || i::VARCHAR || repeat(''x'',5) END AS c31,CASE WHEN (i+32)%7=0 THEN NULL ELSE ''c32-'' ||
  i::VARCHAR || repeat(''x'',6) END AS c32,CASE WHEN (i+33)%7=0 THEN NULL ELSE ''c33-'' || i::VARCHAR || repeat(''x'',7) END AS c33,CASE WHEN (i+34)%7=0 THEN NULL ELSE ''c34-'' ||
  i::VARCHAR || repeat(''x'',8) END AS c34,CASE WHEN (i+35)%7=0 THEN NULL ELSE ''c35-'' || i::VARCHAR || repeat(''x'',9) END AS c35,CASE WHEN (i+36)%7=0 THEN NULL ELSE ''c36-'' ||
  i::VARCHAR || repeat(''x'',1) END AS c36,CASE WHEN (i+37)%7=0 THEN NULL ELSE ''c37-'' || i::VARCHAR || repeat(''x'',2) END AS c37,CASE WHEN (i+38)%7=0 THEN NULL ELSE ''c38-'' ||
  i::VARCHAR || repeat(''x'',3) END AS c38,CASE WHEN (i+39)%7=0 THEN NULL ELSE ''c39-'' || i::VARCHAR || repeat(''x'',4) END AS c39,CASE WHEN (i+40)%7=0 THEN NULL ELSE ''c40-'' ||
  i::VARCHAR || repeat(''x'',5) END AS c40,CASE WHEN (i+41)%7=0 THEN NULL ELSE ''c41-'' || i::VARCHAR || repeat(''x'',6) END AS c41,CASE WHEN (i+42)%7=0 THEN NULL ELSE ''c42-'' ||
  i::VARCHAR || repeat(''x'',7) END AS c42,CASE WHEN (i+43)%7=0 THEN NULL ELSE ''c43-'' || i::VARCHAR || repeat(''x'',8) END AS c43,CASE WHEN (i+44)%7=0 THEN NULL ELSE ''c44-'' ||
  i::VARCHAR || repeat(''x'',9) END AS c44,CASE WHEN (i+45)%7=0 THEN NULL ELSE ''c45-'' || i::VARCHAR || repeat(''x'',1) END AS c45,CASE WHEN (i+46)%7=0 THEN NULL ELSE ''c46-'' ||
  i::VARCHAR || repeat(''x'',2) END AS c46,CASE WHEN (i+47)%7=0 THEN NULL ELSE ''c47-'' || i::VARCHAR || repeat(''x'',3) END AS c47,CASE WHEN (i+48)%7=0 THEN NULL ELSE ''c48-'' ||
  i::VARCHAR || repeat(''x'',4) END AS c48,CASE WHEN (i+49)%7=0 THEN NULL ELSE ''c49-'' || i::VARCHAR || repeat(''x'',5) END AS c49,CASE WHEN (i+50)%7=0 THEN NULL ELSE ''c50-'' ||
  i::VARCHAR || repeat(''x'',6) END AS c50,CASE WHEN (i+51)%7=0 THEN NULL ELSE ''c51-'' || i::VARCHAR || repeat(''x'',7) END AS c51,CASE WHEN (i+52)%7=0 THEN NULL ELSE ''c52-'' ||
  i::VARCHAR || repeat(''x'',8) END AS c52,CASE WHEN (i+53)%7=0 THEN NULL ELSE ''c53-'' || i::VARCHAR || repeat(''x'',9) END AS c53,CASE WHEN (i+54)%7=0 THEN NULL ELSE ''c54-'' ||
  i::VARCHAR || repeat(''x'',1) END AS c54,CASE WHEN (i+55)%7=0 THEN NULL ELSE ''c55-'' || i::VARCHAR || repeat(''x'',2) END AS c55,CASE WHEN (i+56)%7=0 THEN NULL ELSE ''c56-'' ||
  i::VARCHAR || repeat(''x'',3) END AS c56,CASE WHEN (i+57)%7=0 THEN NULL ELSE ''c57-'' || i::VARCHAR || repeat(''x'',4) END AS c57,CASE WHEN (i+58)%7=0 THEN NULL ELSE ''c58-'' ||
  i::VARCHAR || repeat(''x'',5) END AS c58,CASE WHEN (i+59)%7=0 THEN NULL ELSE ''c59-'' || i::VARCHAR || repeat(''x'',6) END AS c59 FROM range(501) t(i)');
CREATE TABLE plugin_test.wide_reference AS SELECT
    CASE WHEN (i+0)%7=0 THEN NULL ELSE 'c0-' || i::text || repeat('x',1) END AS c0,CASE WHEN (i+1)%7=0 THEN NULL ELSE 'c1-' ||
  i::text || repeat('x',2) END AS c1,CASE WHEN (i+2)%7=0 THEN NULL ELSE 'c2-' || i::text || repeat('x',3) END AS c2,CASE WHEN (i+3)%7=0 THEN NULL ELSE 'c3-' || i::text || repeat('x',
  4) END AS c3,CASE WHEN (i+4)%7=0 THEN NULL ELSE 'c4-' || i::text || repeat('x',5) END AS c4,CASE WHEN (i+5)%7=0 THEN NULL ELSE 'c5-' || i::text || repeat('x',6) END AS c5,CASE
  WHEN (i+6)%7=0 THEN NULL ELSE 'c6-' || i::text || repeat('x',7) END AS c6,CASE WHEN (i+7)%7=0 THEN NULL ELSE 'c7-' || i::text || repeat('x',8) END AS c7,CASE WHEN (i+8)%7=0 THEN
  NULL ELSE 'c8-' || i::text || repeat('x',9) END AS c8,CASE WHEN (i+9)%7=0 THEN NULL ELSE 'c9-' || i::text || repeat('x',1) END AS c9,CASE WHEN (i+10)%7=0 THEN NULL ELSE 'c10-' ||
  i::text || repeat('x',2) END AS c10,CASE WHEN (i+11)%7=0 THEN NULL ELSE 'c11-' || i::text || repeat('x',3) END AS c11,CASE WHEN (i+12)%7=0 THEN NULL ELSE 'c12-' || i::text ||
  repeat('x',4) END AS c12,CASE WHEN (i+13)%7=0 THEN NULL ELSE 'c13-' || i::text || repeat('x',5) END AS c13,CASE WHEN (i+14)%7=0 THEN NULL ELSE 'c14-' || i::text || repeat('x',6)
  END AS c14,CASE WHEN (i+15)%7=0 THEN NULL ELSE 'c15-' || i::text || repeat('x',7) END AS c15,CASE WHEN (i+16)%7=0 THEN NULL ELSE 'c16-' || i::text || repeat('x',8) END AS c16,CASE
  WHEN (i+17)%7=0 THEN NULL ELSE 'c17-' || i::text || repeat('x',9) END AS c17,CASE WHEN (i+18)%7=0 THEN NULL ELSE 'c18-' || i::text || repeat('x',1) END AS c18,CASE WHEN (i+19)%7=0
  THEN NULL ELSE 'c19-' || i::text || repeat('x',2) END AS c19,CASE WHEN (i+20)%7=0 THEN NULL ELSE 'c20-' || i::text || repeat('x',3) END AS c20,CASE WHEN (i+21)%7=0 THEN NULL ELSE
  'c21-' || i::text || repeat('x',4) END AS c21,CASE WHEN (i+22)%7=0 THEN NULL ELSE 'c22-' || i::text || repeat('x',5) END AS c22,CASE WHEN (i+23)%7=0 THEN NULL ELSE 'c23-' ||
  i::text || repeat('x',6) END AS c23,CASE WHEN (i+24)%7=0 THEN NULL ELSE 'c24-' || i::text || repeat('x',7) END AS c24,CASE WHEN (i+25)%7=0 THEN NULL ELSE 'c25-' || i::text ||
  repeat('x',8) END AS c25,CASE WHEN (i+26)%7=0 THEN NULL ELSE 'c26-' || i::text || repeat('x',9) END AS c26,CASE WHEN (i+27)%7=0 THEN NULL ELSE 'c27-' || i::text || repeat('x',1)
  END AS c27,CASE WHEN (i+28)%7=0 THEN NULL ELSE 'c28-' || i::text || repeat('x',2) END AS c28,CASE WHEN (i+29)%7=0 THEN NULL ELSE 'c29-' || i::text || repeat('x',3) END AS c29,CASE
  WHEN (i+30)%7=0 THEN NULL ELSE 'c30-' || i::text || repeat('x',4) END AS c30,CASE WHEN (i+31)%7=0 THEN NULL ELSE 'c31-' || i::text || repeat('x',5) END AS c31,CASE WHEN (i+32)%7=0
  THEN NULL ELSE 'c32-' || i::text || repeat('x',6) END AS c32,CASE WHEN (i+33)%7=0 THEN NULL ELSE 'c33-' || i::text || repeat('x',7) END AS c33,CASE WHEN (i+34)%7=0 THEN NULL ELSE
  'c34-' || i::text || repeat('x',8) END AS c34,CASE WHEN (i+35)%7=0 THEN NULL ELSE 'c35-' || i::text || repeat('x',9) END AS c35,CASE WHEN (i+36)%7=0 THEN NULL ELSE 'c36-' ||
  i::text || repeat('x',1) END AS c36,CASE WHEN (i+37)%7=0 THEN NULL ELSE 'c37-' || i::text || repeat('x',2) END AS c37,CASE WHEN (i+38)%7=0 THEN NULL ELSE 'c38-' || i::text ||
  repeat('x',3) END AS c38,CASE WHEN (i+39)%7=0 THEN NULL ELSE 'c39-' || i::text || repeat('x',4) END AS c39,CASE WHEN (i+40)%7=0 THEN NULL ELSE 'c40-' || i::text || repeat('x',5)
  END AS c40,CASE WHEN (i+41)%7=0 THEN NULL ELSE 'c41-' || i::text || repeat('x',6) END AS c41,CASE WHEN (i+42)%7=0 THEN NULL ELSE 'c42-' || i::text || repeat('x',7) END AS c42,CASE
  WHEN (i+43)%7=0 THEN NULL ELSE 'c43-' || i::text || repeat('x',8) END AS c43,CASE WHEN (i+44)%7=0 THEN NULL ELSE 'c44-' || i::text || repeat('x',9) END AS c44,CASE WHEN (i+45)%7=0
  THEN NULL ELSE 'c45-' || i::text || repeat('x',1) END AS c45,CASE WHEN (i+46)%7=0 THEN NULL ELSE 'c46-' || i::text || repeat('x',2) END AS c46,CASE WHEN (i+47)%7=0 THEN NULL ELSE
  'c47-' || i::text || repeat('x',3) END AS c47,CASE WHEN (i+48)%7=0 THEN NULL ELSE 'c48-' || i::text || repeat('x',4) END AS c48,CASE WHEN (i+49)%7=0 THEN NULL ELSE 'c49-' ||
  i::text || repeat('x',5) END AS c49,CASE WHEN (i+50)%7=0 THEN NULL ELSE 'c50-' || i::text || repeat('x',6) END AS c50,CASE WHEN (i+51)%7=0 THEN NULL ELSE 'c51-' || i::text ||
  repeat('x',7) END AS c51,CASE WHEN (i+52)%7=0 THEN NULL ELSE 'c52-' || i::text || repeat('x',8) END AS c52,CASE WHEN (i+53)%7=0 THEN NULL ELSE 'c53-' || i::text || repeat('x',9)
  END AS c53,CASE WHEN (i+54)%7=0 THEN NULL ELSE 'c54-' || i::text || repeat('x',1) END AS c54,CASE WHEN (i+55)%7=0 THEN NULL ELSE 'c55-' || i::text || repeat('x',2) END AS c55,CASE
  WHEN (i+56)%7=0 THEN NULL ELSE 'c56-' || i::text || repeat('x',3) END AS c56,CASE WHEN (i+57)%7=0 THEN NULL ELSE 'c57-' || i::text || repeat('x',4) END AS c57,CASE WHEN (i+58)%7=0
  THEN NULL ELSE 'c58-' || i::text || repeat('x',5) END AS c58,CASE WHEN (i+59)%7=0 THEN NULL ELSE 'c59-' || i::text || repeat('x',6) END AS c59 FROM generate_series(0,500) i;
SELECT data_proxy.publish('default__plugin','wide_transport','{
  "source": "p.default__plugin.wide_transport",
  "scope": "default.plugin.rows",
  "claim": "app.claim_sub",
  "settings": {
    "data_path": "s3://test-bucket/plugin/"
  },
  "rls": [],
  "columns": [
    {
      "name": "c0",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c1",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c2",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c3",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c4",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c5",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c6",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c7",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c8",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c9",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c10",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c11",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c12",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c13",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c14",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c15",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c16",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c17",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c18",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c19",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c20",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c21",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c22",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c23",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c24",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c25",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c26",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c27",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c28",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c29",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c30",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c31",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c32",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c33",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c34",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c35",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c36",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c37",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c38",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c39",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c40",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c41",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c42",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c43",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c44",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c45",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c46",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c47",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c48",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c49",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c50",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c51",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c52",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c53",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c54",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c55",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c56",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c57",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c58",
      "type": "text",
      "source_type": "VARCHAR"
    },
    {
      "name": "c59",
      "type": "text",
      "source_type": "VARCHAR"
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
INSERT INTO data_proxy.state VALUES('p.default__plugin.wide_transport','{"strategy":"full","signature":"wide"}');
SELECT plugin_test.authenticate('all');
DO $$ BEGIN
 IF EXISTS(SELECT * FROM default__plugin.wide_transport EXCEPT ALL SELECT * FROM plugin_test.wide_reference)
  OR EXISTS(SELECT * FROM plugin_test.wide_reference EXCEPT ALL SELECT * FROM default__plugin.wide_transport) THEN
  RAISE EXCEPTION 'wide nullable transport differs';
 END IF;
END$$;
DROP FOREIGN TABLE default__plugin.wide_transport;
DROP TABLE plugin_test.wide_reference;
DELETE FROM data_proxy.meta WHERE table_name='wide_transport';
DELETE FROM data_proxy.state WHERE table_name='p.default__plugin.wide_transport';
SELECT duckdb.raw_query('DROP TABLE wide_writer.wide_transport');
\o
SELECT 'pg_data_proxy wide transport passed';
