-- DuckDB is an ordinary library backend. PostgreSQL tracks every object in this script.
CREATE TABLE backends.duckdb__sources (
    name text PRIMARY KEY CHECK (name <> ''),
    type text NOT NULL CHECK (type IN ('ducklake','bigquery'))
        CHECK ((name = 'ducklake') = (type = 'ducklake')),
    load text NOT NULL,
    scan_function text
);
COMMENT ON TABLE backends.duckdb__sources IS
'Named source connections with owner-controlled adapter types, loaders and scan functions.';
COMMENT ON COLUMN backends.duckdb__sources.type IS
'Adapter type, independent of the connection name.';
COMMENT ON COLUMN backends.duckdb__sources.scan_function IS
'Scan function for the source reference. DuckLake uses its attached catalog instead.';
INSERT INTO backends.duckdb__sources VALUES
('ducklake', 'ducklake', 'LOAD ducklake', NULL);

ALTER TABLE backends.duckdb__sources ADD CONSTRAINT sources_scan_identifier
CHECK ((type = 'ducklake' AND scan_function IS NULL)
  OR (type <> 'ducklake' AND scan_function ~ '^[a-z_][a-z0-9_]*$' AND scan_function IS NOT NULL));
REVOKE ALL ON backends.duckdb__sources FROM public;
CREATE TRIGGER invalidate_sources AFTER INSERT OR UPDATE OR DELETE OR TRUNCATE
ON backends.duckdb__sources FOR EACH STATEMENT EXECUTE FUNCTION data_proxy.invalidate_backends();
COMMENT ON TRIGGER invalidate_sources ON backends.duckdb__sources IS
'Invalidate foreign table plans after a DuckDB source definition changes.';

CREATE FUNCTION backends.duckdb__provision_connections(document jsonb) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE item record; directory text; loader text; identity text;
BEGIN
  IF document IS NULL OR jsonb_typeof(document)<>'object' THEN
    RAISE EXCEPTION 'Connections must be a JSON object' USING ERRCODE='invalid_parameter_value';
  END IF;
  FOR item IN SELECT key AS name,value FROM jsonb_each(document) LOOP
    IF item.name='' OR item.name='ducklake'
      OR jsonb_typeof(item.value)<>'object' THEN
      RAISE EXCEPTION 'Invalid source connection name or definition: %',item.name USING ERRCODE='invalid_parameter_value';
    END IF;
    IF item.value->>'type' IS DISTINCT FROM 'bigquery'
      OR coalesce(item.value->'settings','{}'::jsonb)<>'{}'::jsonb
      OR EXISTS (SELECT FROM jsonb_object_keys(item.value) k WHERE k NOT IN ('type','settings','credentialsDirectory')) THEN
      RAISE EXCEPTION 'Unsupported source connection type, settings or keys: %',item.name USING ERRCODE='invalid_parameter_value';
    END IF;
    IF item.value ? 'credentialsDirectory' AND item.value->'credentialsDirectory'<>'null'::jsonb
      AND (jsonb_typeof(item.value->'credentialsDirectory')<>'string'
        OR item.value->>'credentialsDirectory' NOT LIKE '/%') THEN
      RAISE EXCEPTION 'Connection credentialsDirectory must be an absolute directory: %',item.name USING ERRCODE='invalid_parameter_value';
    END IF;
  END LOOP;
  LOCK TABLE backends.duckdb__sources IN SHARE ROW EXCLUSIVE MODE;
  DELETE FROM backends.duckdb__sources WHERE type<>'ducklake' AND NOT document ? name;
  FOR item IN SELECT key AS name,value FROM jsonb_each(document) LOOP
    directory := item.value->>'credentialsDirectory';
    identity := 'data_proxy_source_'||item.name;
    IF directory IS NULL THEN
      loader := format('LOAD bigquery; DROP SECRET IF EXISTS %I',identity);
    ELSE
      -- Only explicit ATTACH may select these secrets, including for the same project.
      loader := format('LOAD bigquery; CREATE OR REPLACE SECRET %I (TYPE bigquery, SERVICE_ACCOUNT_PATH %L, SCOPE %L)',
        identity,rtrim(directory,'/')||'/key.json','bq://connection/'||item.name);
    END IF;
    INSERT INTO backends.duckdb__sources(name,type,load,scan_function)
      VALUES(item.name,'bigquery',loader,'bigquery_scan')
      ON CONFLICT(name) DO UPDATE SET type=excluded.type,load=excluded.load,scan_function=excluded.scan_function;
  END LOOP;
END $$;
COMMENT ON FUNCTION backends.duckdb__provision_connections(jsonb) IS
'Owner-only replacement of named BigQuery connections. Keep credential contents in mounted files and secrets in each DuckDB instance.';
REVOKE ALL ON FUNCTION backends.duckdb__provision_connections(jsonb) FROM public;

CREATE FUNCTION backends.duckdb(jsonb) RETURNS SETOF record
AS 'MODULE_PATHNAME', 'pg_data_proxy_duckdb_handler' LANGUAGE c STABLE;
COMMENT ON FUNCTION backends.duckdb(jsonb) IS 'Library handler. Dispatch uses the public pg_data_proxy_backend ABI.';
REVOKE ALL ON FUNCTION backends.duckdb(jsonb) FROM public;
CREATE FUNCTION backends.duckdb__interval_filter(jsonb, text, text) RETURNS text
AS 'MODULE_PATHNAME', 'pg_data_proxy_interval_filter' LANGUAGE c STRICT STABLE;
COMMENT ON FUNCTION backends.duckdb__interval_filter(jsonb, text, text) IS
'Owner-only DuckDB interval renderer.';
REVOKE ALL ON FUNCTION backends.duckdb__interval_filter(jsonb, text, text) FROM public;
CREATE FUNCTION backends.duckdb__policy_filter(jsonb) RETURNS text
AS 'MODULE_PATHNAME', 'pg_data_proxy_policy_filter' LANGUAGE c STABLE;
COMMENT ON FUNCTION backends.duckdb__policy_filter(jsonb) IS 'Owner-only DuckDB policy renderer.';
REVOKE ALL ON FUNCTION backends.duckdb__policy_filter(jsonb) FROM public;

-- Shared SQL RPCs depend on platform metadata. ABI scan callbacks receive this metadata in the request instead.
CREATE FUNCTION backends.duckdb__attach_schema(p_schema text) RETURNS boolean
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE path text; paths bigint; loader text;
BEGIN
  IF NOT coalesce((SELECT enabled FROM data_proxy.backends WHERE name='duckdb'),false) THEN
    RAISE EXCEPTION 'DuckDB is unavailable' USING ERRCODE='object_not_in_prerequisite_state';
  END IF;
  SELECT min(settings->>'data_path'),count(DISTINCT settings->>'data_path') INTO path,paths
    FROM data_proxy.meta WHERE schema_name=p_schema;
  IF paths=0 THEN RETURN false; END IF;
  IF paths<>1 THEN RAISE EXCEPTION 'Conflicting schema data paths' USING ERRCODE='invalid_parameter_value'; END IF;
  SELECT load INTO STRICT loader FROM backends.duckdb__sources WHERE name='ducklake';
  PERFORM duckdb.raw_query('LOAD httpfs; LOAD postgres_scanner; '||loader
    ||'; SET allocator_background_threads=true; SET allocator_flush_threshold=''16MiB''');
  PERFORM duckdb.raw_query(format('ATTACH IF NOT EXISTS %L AS %I (DATA_PATH %L, METADATA_SCHEMA %L, READ_ONLY)',
    'ducklake:ducklake_catalog','dl_'||p_schema,path,p_schema));
  RETURN true;
END $$;
COMMENT ON FUNCTION backends.duckdb__attach_schema(text) IS
'Attach the owner-published DuckLake catalog. Refuse conflicting paths and disabled DuckDB.';

CREATE FUNCTION api.files(schema text, "table" text)
RETURNS TABLE(path text, size_bytes bigint, delete_file text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  selected text := schema;
  requested text := "table";
  metadata data_proxy.meta;
  reference text;
BEGIN
  IF NOT rbac.can('read_files') OR NOT rbac.reaches(selected) OR NOT EXISTS (
    SELECT FROM config.tables t WHERE t.schema=selected
      AND (t.name=requested OR split_part(t.name,'.',-1)=requested)
  ) THEN
    RAISE EXCEPTION 'The token has no access to this table' USING ERRCODE='insufficient_privilege';
  END IF;
  IF EXISTS (SELECT FROM config.schemas s WHERE s.name=selected AND s.encrypted) THEN
    RAISE EXCEPTION 'The files of schema % are encrypted', selected USING ERRCODE='PT409';
  END IF;
  SELECT * INTO metadata FROM data_proxy.meta m
    WHERE m.schema_name=selected AND (m.table_name=requested OR m.source_table=requested);
  IF NOT FOUND THEN RETURN; END IF;
  SELECT coalesce(e->>'reference',split_part(metadata.source_table,'.',-1)) INTO reference
    FROM jsonb_array_elements(metadata.backends) e
    WHERE e->>'backend'='duckdb' AND e->>'source'='ducklake' LIMIT 1;
  IF reference IS NULL THEN
    RAISE EXCEPTION 'File listing requires DuckLake' USING ERRCODE='PT409';
  END IF;
  IF NOT backends.duckdb__attach_schema(selected) THEN RETURN; END IF;
  RETURN QUERY EXECUTE format(
    'SELECT r[''data_file'']::text,r[''data_file_size_bytes'']::bigint,r[''delete_file'']::text FROM duckdb.query(%L) r',
    format('SELECT data_file,data_file_size_bytes,delete_file FROM ducklake_list_files(%L,%L)', 'dl_'||selected, reference));
END $$;
COMMENT ON FUNCTION api.files(text,text) IS
'List published DuckLake files after permission, project, schema, configuration and encryption checks';
REVOKE ALL ON FUNCTION api.files(text,text) FROM public;

CREATE FUNCTION backends.duckdb__configure_ducklake(
 p_key text,p_secret text,p_endpoint text,p_use_ssl boolean,p_port integer,p_password text
) RETURNS void LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  PERFORM duckdb.raw_query('LOAD httpfs; LOAD postgres_scanner; LOAD ducklake');
  PERFORM duckdb.raw_query(format(
    'CREATE OR REPLACE PERSISTENT SECRET s3 (TYPE S3, KEY_ID %L, SECRET %L, ENDPOINT %L, URL_STYLE ''path'', USE_SSL %s, REGION ''us-east-1'')',
    p_key,p_secret,p_endpoint,p_use_ssl));
  PERFORM duckdb.raw_query(format(
    'CREATE OR REPLACE PERSISTENT SECRET ducklake_catalog_pg (TYPE postgres, HOST ''localhost'', PORT %s, DATABASE ''ducklake'', USER ''duckdb'', PASSWORD %L)',
    p_port,p_password));
  PERFORM duckdb.raw_query(
    'CREATE OR REPLACE PERSISTENT SECRET ducklake_catalog (TYPE ducklake, METADATA_PATH '''', METADATA_PARAMETERS MAP {''TYPE'': ''postgres'', ''SECRET'': ''ducklake_catalog_pg''})');
END $$;
COMMENT ON FUNCTION backends.duckdb__configure_ducklake(text,text,text,boolean,integer,text) IS
'Configure persistent DuckLake catalog and storage secrets for new backend sessions';
REVOKE ALL ON FUNCTION backends.duckdb__configure_ducklake(text,text,text,boolean,integer,text) FROM public;

CREATE FUNCTION api.current_snapshot() RETURNS bigint
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE selected text:=data_proxy.rpc_schema(); snapshot_id bigint;
BEGIN
  IF NOT backends.duckdb__attach_schema(selected) THEN RETURN NULL; END IF;
  EXECUTE format('SELECT r[''id'']::bigint FROM duckdb.query(%L) r',
    format('SELECT id FROM %I.current_snapshot()','dl_'||selected)) INTO snapshot_id;
  RETURN snapshot_id;
END $$;
COMMENT ON FUNCTION api.current_snapshot() IS
'Current DuckLake snapshot for the checked routed schema. No table-specific function or DuckDB view exists.';

CREATE FUNCTION api.changes("table" text, "start" bigint, "end" bigint DEFAULT NULL)
RETURNS TABLE (
    change_snapshot_id bigint, change_row_id bigint, change_type text, data jsonb
)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  selected text:=data_proxy.rpc_schema('read_ducklake');
  metadata data_proxy.meta;
  condition text; reference text; upper_bound bigint; found_snapshots bigint;
  fields text; query text; item record;
BEGIN
  SELECT * INTO metadata FROM data_proxy.meta m WHERE m.schema_name=selected AND m.table_name="table";
  IF NOT FOUND THEN RAISE EXCEPTION 'Unknown published table' USING ERRCODE='PT404'; END IF;
  SELECT coalesce(e->>'reference',split_part(metadata.source_table,'.',-1)) INTO reference
    FROM jsonb_array_elements(metadata.backends) e
    WHERE e->>'backend'='duckdb' AND e->>'source'='ducklake' LIMIT 1;
  IF reference IS NULL THEN RAISE EXCEPTION 'Changes require DuckLake' USING ERRCODE='PT409'; END IF;
  condition:=backends.duckdb__policy_filter(access.policy(selected,metadata.scope_path,
    current_setting(metadata.claim_setting,true),metadata.rls_mappings));
  IF condition IS NULL THEN RETURN; END IF;
  PERFORM backends.duckdb__attach_schema(selected);
  upper_bound:=coalesce("end",api.current_snapshot());
  IF "start" IS NULL OR "start"<0 OR upper_bound<"start" THEN
    RAISE EXCEPTION 'Invalid snapshot range' USING ERRCODE='invalid_parameter_value';
  END IF;
  EXECUTE format('SELECT r[''n'']::bigint FROM duckdb.query(%L) r',format(
    'SELECT count(*) AS n FROM %I.snapshots() WHERE snapshot_id IN (%s,%s)',
    'dl_'||selected,"start",upper_bound)) INTO found_snapshots;
  IF found_snapshots<>(CASE WHEN "start"=upper_bound THEN 1 ELSE 2 END) THEN
    RAISE EXCEPTION 'Requested snapshot does not exist' USING ERRCODE='PT404';
  END IF;
  SELECT string_agg(format('"%s" := "%s"',replace(name,'"','""'),replace(name,'"','""')),',' ORDER BY ordinality)
    INTO fields FROM unnest(metadata.column_names) WITH ORDINALITY c(name,ordinality);
  query:=format('SELECT snapshot_id AS change_snapshot_id, rowid AS change_row_id, change_type, '
    ||'to_json(struct_pack(%s))::VARCHAR AS data FROM %I.table_changes(%L,%s,%s) WHERE %s',
    fields,'dl_'||selected,reference,"start",upper_bound,condition);
  FOR item IN EXECUTE format('SELECT r[''change_snapshot_id'']::bigint AS snapshot_id,'
    ||'r[''change_row_id'']::bigint AS row_id,r[''change_type'']::text AS kind,'
    ||'r[''data'']::text AS body FROM duckdb.query(%L) r',query) LOOP
    change_snapshot_id:=item.snapshot_id;
    change_row_id:=item.row_id;
    change_type:=item.kind;
    data:=item.body::jsonb;
    RETURN NEXT;
  END LOOP;
END $$;
COMMENT ON FUNCTION api.changes(text, bigint, bigint) IS
'DuckLake changes within inclusive snapshot bounds and the current policy. No caller state or DuckDB view persists.';

REVOKE ALL ON FUNCTION backends.duckdb__attach_schema(text), api.current_snapshot(), api.changes(text, bigint, bigint) FROM public;
CREATE FUNCTION api.approx_count_distinct(
 "table" text,"column" text,group_by text[] DEFAULT '{}',"precision" integer DEFAULT 14,filter text DEFAULT NULL
) RETURNS SETOF jsonb AS 'MODULE_PATHNAME','pg_data_proxy_approx_count_distinct' LANGUAGE c STABLE;
COMMENT ON FUNCTION api.approx_count_distinct(text,text,text[],integer,text) IS
'DuckDB approximate distinct counts through the generic core services ABI, with typed filter terms and precision 4..21.';
REVOKE ALL ON FUNCTION api.approx_count_distinct(text,text,text[],integer,text) FROM public;
-- Inherit the platform request-role ACL, without baking deployment role names into an extension artifact.
DO $$ DECLARE item record; BEGIN
  FOR item IN SELECT DISTINCT a.grantee::regrole::text AS role_name FROM pg_proc p
    CROSS JOIN LATERAL aclexplode(coalesce(p.proacl, acldefault('f',p.proowner))) a
    WHERE p.oid='api.approx_count_distinct(text,text,text[],integer,text)'::regprocedure
      AND a.privilege_type='EXECUTE' AND a.grantee<>0 AND a.grantee<>p.proowner
  LOOP
    EXECUTE format('GRANT EXECUTE ON FUNCTION api.files(text,text), api.current_snapshot(), api.changes(text,bigint,bigint) TO %s',item.role_name);
  END LOOP;
END $$;
SELECT backends.register('duckdb','backends.duckdb(jsonb)'::regprocedure,1,
'{
  "limit": true,
  "predicates": {
    "bigint": [
      "eq",
      "neq",
      "lt",
      "lte",
      "gt",
      "gte",
      "eq_any",
      "neq_all",
      "distinct",
      "is_null",
      "is_not_null"
    ],
    "boolean": [
      "eq",
      "neq",
      "lt",
      "lte",
      "gt",
      "gte",
      "eq_any",
      "neq_all",
      "distinct",
      "is_null",
      "is_not_null",
      "is_true",
      "is_false",
      "is_unknown"
    ],
    "uuid": [
      "eq",
      "neq",
      "lt",
      "lte",
      "gt",
      "gte",
      "eq_any",
      "neq_all",
      "distinct",
      "is_null",
      "is_not_null"
    ],
    "date": [
      "eq",
      "neq",
      "lt",
      "lte",
      "gt",
      "gte",
      "eq_any",
      "neq_all",
      "distinct",
      "is_null",
      "is_not_null"
    ],
    "timestamp": [
      "eq",
      "neq",
      "lt",
      "lte",
      "gt",
      "gte",
      "eq_any",
      "neq_all",
      "distinct",
      "is_null",
      "is_not_null"
    ],
    "timestamptz": [
      "eq",
      "neq",
      "lt",
      "lte",
      "gt",
      "gte",
      "eq_any",
      "neq_all",
      "distinct",
      "is_null",
      "is_not_null"
    ],
    "text": [
      "eq",
      "neq",
      "lt",
      "lte",
      "gt",
      "gte",
      "eq_any",
      "neq_all",
      "distinct",
      "is_null",
      "is_not_null",
      "like",
      "ilike"
    ],
    "numeric": [
      "eq",
      "neq",
      "lt",
      "lte",
      "gt",
      "gte",
      "eq_any",
      "neq_all",
      "distinct",
      "is_null",
      "is_not_null"
    ]
  },
  "order": {
    "bigint": [
      "C",
      "POSIX"
    ],
    "boolean": [
      "C",
      "POSIX"
    ],
    "uuid": [
      "C",
      "POSIX"
    ],
    "date": [
      "C",
      "POSIX"
    ],
    "timestamp": [
      "C",
      "POSIX"
    ],
    "timestamptz": [
      "C",
      "POSIX"
    ],
    "text": [
      "C",
      "POSIX"
    ],
    "numeric": [
      "C",
      "POSIX"
    ]
  },
  "aggregates": [
    "count",
    "sum",
    "avg",
    "min",
    "max",
    "approx_count_distinct"
  ],
  "source_types": {
    "bigint": [
      "BIGINT",
      "INT64",
      "INT8",
      "INTEGER",
      "SMALLINT",
      "TINYINT"
    ],
    "boolean": [
      "BOOLEAN",
      "BOOL"
    ],
    "uuid": [
      "UUID"
    ],
    "date": [
      "DATE"
    ],
    "timestamp": [
      "TIMESTAMP"
    ],
    "timestamptz": [
      "TIMESTAMPTZ",
      "TIMESTAMP WITH TIME ZONE"
    ],
    "text": [
      "VARCHAR",
      "TEXT",
      "STRING"
    ],
    "numeric": [
      "DECIMAL({p},{s})"
    ]
  }
}'::jsonb, '{}'::jsonb);
