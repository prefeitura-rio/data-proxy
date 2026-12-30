-- DuckDB is an ordinary library backend. PostgreSQL tracks every object in this script.
CREATE TABLE backends.duckdb__sources (
    name text PRIMARY KEY CHECK (name <> ''),
    type text NOT NULL CHECK (type IN ('ducklake', 'bigquery'))
        CHECK ((name = 'ducklake') = (type = 'ducklake')),
    load text NOT NULL,
    scan_function text
);
COMMENT ON TABLE backends.duckdb__sources IS
'Owner-controlled source connections, loaders and scan functions.';
COMMENT ON COLUMN backends.duckdb__sources.type IS
'Adapter type, independent of the connection name.';
COMMENT ON COLUMN backends.duckdb__sources.scan_function IS
'Scan function for the source reference. DuckLake uses its attached catalog instead.';
INSERT INTO backends.duckdb__sources VALUES
('ducklake', 'ducklake', 'LOAD ducklake', NULL);

ALTER TABLE backends.duckdb__sources ADD CONSTRAINT sources_scan_identifier
CHECK ((type = 'ducklake' AND scan_function IS NULL)
  OR (
      type <> 'ducklake'
      AND scan_function ~ '^[a-z_][a-z0-9_]*$'
      AND scan_function IS NOT NULL
  )
  );
REVOKE ALL ON backends.duckdb__sources FROM public;
CREATE TRIGGER invalidate_sources AFTER INSERT OR UPDATE OR DELETE OR TRUNCATE
ON backends.duckdb__sources FOR EACH STATEMENT
EXECUTE FUNCTION data_proxy.invalidate_backends();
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
'Replace named connections with mounted credentials and per-instance secrets.';
REVOKE ALL ON FUNCTION backends.duckdb__provision_connections(jsonb) FROM public;

CREATE FUNCTION backends.duckdb(internal) RETURNS internal
AS 'MODULE_PATHNAME', 'pg_data_proxy_duckdb_handler' LANGUAGE c STABLE;
COMMENT ON FUNCTION backends.duckdb(
    internal
) IS 'Return the public backend routine to the core.';
REVOKE ALL ON FUNCTION backends.duckdb(internal) FROM public;
CREATE FUNCTION backends.duckdb__policy_filter(jsonb) RETURNS text
AS 'MODULE_PATHNAME', 'pg_data_proxy_policy_filter' LANGUAGE c STABLE;
COMMENT ON FUNCTION backends.duckdb__policy_filter(
    jsonb
) IS 'Owner-only DuckDB policy renderer.';
REVOKE ALL ON FUNCTION backends.duckdb__policy_filter(jsonb) FROM public;

-- Shared SQL RPCs depend on platform metadata.
-- ABI scans receive this metadata in their requests.
CREATE FUNCTION backends.duckdb__attach_ducklake(text, text) RETURNS text
AS 'MODULE_PATHNAME', 'pg_data_proxy_duckdb_attach' LANGUAGE c STRICT STABLE;
COMMENT ON FUNCTION backends.duckdb__attach_ducklake(text, text) IS
'Attach the published DuckLake catalog through the scan implementation.';
REVOKE ALL ON FUNCTION backends.duckdb__attach_ducklake(text, text) FROM public;

CREATE FUNCTION backends.duckdb__attach_schema(p_schema text) RETURNS text
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE path text; paths bigint;
BEGIN
  IF NOT coalesce((SELECT enabled FROM data_proxy.backends WHERE name='duckdb'),false) THEN
    RAISE EXCEPTION 'DuckDB is unavailable' USING ERRCODE='object_not_in_prerequisite_state';
  END IF;
  SELECT min(settings->>'data_path'),count(DISTINCT settings->>'data_path') INTO path,paths
    FROM data_proxy.meta WHERE schema_name=p_schema;
  IF paths=0 THEN RETURN NULL; END IF;
  IF paths<>1 THEN RAISE EXCEPTION 'Conflicting schema data paths' USING ERRCODE='invalid_parameter_value'; END IF;
  RETURN backends.duckdb__attach_ducklake(p_schema,path);
END $$;
COMMENT ON FUNCTION backends.duckdb__attach_schema(text) IS
'Attach a published DuckLake catalog with consistent paths and an enabled backend.';

CREATE FUNCTION api.files(schema text, "table" text)
RETURNS TABLE (path text, size_bytes bigint, delete_file text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  selected text := schema;
  requested text := "table";
  metadata data_proxy.meta;
  reference text;
  catalog text;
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
  catalog:=backends.duckdb__attach_schema(selected);
  IF catalog IS NULL THEN RETURN; END IF;
  RETURN QUERY EXECUTE format(
    'SELECT r[''data_file'']::text,r[''data_file_size_bytes'']::bigint,r[''delete_file'']::text FROM duckdb.query(%L) r',
    format('SELECT data_file,data_file_size_bytes,delete_file FROM ducklake_list_files(%L,%L)', catalog, reference));
END $$;
COMMENT ON FUNCTION api.files(text, text) IS
'List DuckLake files after access, configuration and encryption checks';
REVOKE ALL ON FUNCTION api.files(text, text) FROM public;

CREATE FUNCTION backends.duckdb__setup() RETURNS void
AS 'MODULE_PATHNAME', 'pg_data_proxy_duckdb_setup' LANGUAGE c STABLE;
COMMENT ON FUNCTION backends.duckdb__setup() IS
'Initialize the DuckDB extensions and allocator settings.';
REVOKE ALL ON FUNCTION backends.duckdb__setup() FROM public;

CREATE FUNCTION backends.duckdb__configure_ducklake(
 p_key text,
 p_secret text,
 p_endpoint text,
 p_use_ssl boolean,
 p_port integer,
 p_password text
) RETURNS void LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  PERFORM backends.duckdb__setup();
  PERFORM duckdb.raw_query(format(
    'CREATE OR REPLACE PERSISTENT SECRET s3 (TYPE S3, KEY_ID %L, SECRET %L, ENDPOINT %L, URL_STYLE ''path'', USE_SSL %s, REGION ''us-east-1'')',
    p_key,p_secret,p_endpoint,p_use_ssl));
  PERFORM duckdb.raw_query(format(
    'CREATE OR REPLACE PERSISTENT SECRET ducklake_catalog_pg (TYPE postgres, HOST ''localhost'', PORT %s, DATABASE ''ducklake'', USER ''duckdb'', PASSWORD %L)',
    p_port,p_password));
  PERFORM duckdb.raw_query(
    'CREATE OR REPLACE PERSISTENT SECRET ducklake_catalog (TYPE ducklake, METADATA_PATH '''', METADATA_PARAMETERS MAP {''TYPE'': ''postgres'', ''SECRET'': ''ducklake_catalog_pg''})');
END $$;
COMMENT ON FUNCTION backends.duckdb__configure_ducklake(
    text, text, text, boolean, integer, text
) IS
'Configure persistent DuckLake catalog and storage secrets for new backend sessions';
REVOKE ALL ON FUNCTION backends.duckdb__configure_ducklake(
    text, text, text, boolean, integer, text
) FROM public;

CREATE FUNCTION api.current_snapshot() RETURNS bigint
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE selected text:=data_proxy.rpc_schema(); snapshot_id bigint; catalog text;
BEGIN
  catalog:=backends.duckdb__attach_schema(selected);
  IF catalog IS NULL THEN RETURN NULL; END IF;
  EXECUTE format('SELECT r[''id'']::bigint FROM duckdb.query(%L) r',
    format('SELECT id FROM %I.current_snapshot()',catalog)) INTO snapshot_id;
  RETURN snapshot_id;
END $$;
COMMENT ON FUNCTION api.current_snapshot() IS
'Return the DuckLake snapshot for the routed schema.';

CREATE FUNCTION api.changes("table" text, "start" bigint, "end" bigint DEFAULT NULL)
RETURNS TABLE (
    change_snapshot_id bigint, change_row_id bigint, change_type text, data jsonb
)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  selected text:=data_proxy.rpc_schema('read_ducklake');
  metadata data_proxy.meta;
  condition text; reference text; upper_bound bigint; found_snapshots bigint;
  fields text; query text; item record; catalog text;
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
  catalog:=backends.duckdb__attach_schema(selected);
  upper_bound:=coalesce("end",api.current_snapshot());
  IF "start" IS NULL OR "start"<0 OR upper_bound<"start" THEN
    RAISE EXCEPTION 'Invalid snapshot range' USING ERRCODE='invalid_parameter_value';
  END IF;
  EXECUTE format('SELECT r[''n'']::bigint FROM duckdb.query(%L) r',format(
    'SELECT count(*) AS n FROM %I.snapshots() WHERE snapshot_id IN (%s,%s)',
    catalog,"start",upper_bound)) INTO found_snapshots;
  IF found_snapshots<>(CASE WHEN "start"=upper_bound THEN 1 ELSE 2 END) THEN
    RAISE EXCEPTION 'Requested snapshot does not exist' USING ERRCODE='PT404';
  END IF;
  SELECT string_agg(format('"%s" := "%s"',replace(name,'"','""'),replace(name,'"','""')),',' ORDER BY ordinality)
    INTO fields FROM unnest(metadata.column_names) WITH ORDINALITY c(name,ordinality);
  query:=format('SELECT snapshot_id AS change_snapshot_id, rowid AS change_row_id, change_type, '
    ||'to_json(struct_pack(%s))::VARCHAR AS data FROM %I.table_changes(%L,%s,%s) WHERE %s',
    fields,catalog,reference,"start",upper_bound,condition);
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
'Read DuckLake changes within snapshot bounds under the current policy.';

REVOKE ALL ON FUNCTION backends.duckdb__attach_schema(text),
api.current_snapshot(),
api.changes(text, bigint, bigint) FROM public;
CREATE FUNCTION backends.duckdb__approximate_state(bigint, anyelement, integer) RETURNS bigint
LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  RAISE EXCEPTION 'This aggregate requires exact backend pushdown' USING ERRCODE='feature_not_supported';
END $$;
COMMENT ON FUNCTION backends.duckdb__approximate_state(bigint, anyelement, integer) IS
'Reject local execution of the backend aggregate.';
REVOKE ALL ON FUNCTION backends.duckdb__approximate_state(bigint, anyelement, integer) FROM public;

CREATE AGGREGATE api.approx_count_distinct(anyelement, integer) (
  SFUNC = backends.duckdb__approximate_state,
  STYPE = bigint,
  INITCOND = '0'
);
COMMENT ON AGGREGATE api.approx_count_distinct(anyelement, integer) IS
'Estimate distinct values through an exact backend aggregate path.';
REVOKE ALL ON FUNCTION api.approx_count_distinct(anyelement, integer) FROM public;

CREATE FUNCTION api.approx_count_distinct(
 "schema" text,
 "table" text,
 "column" text,
 group_by text[] DEFAULT '{}',
 "precision" integer DEFAULT 14,
 filter jsonb DEFAULT '[]'
) RETURNS SETOF jsonb
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  target regclass;
  groups text := '';
  conditions text := 'true';
  seen text[] := ARRAY[]::text[];
  name text;
  term jsonb;
  operation text;
  target_type oid;
  literal text;
  item jsonb;
  literals text[];
BEGIN
  IF "schema" IS NULL OR "table" IS NULL OR "column" IS NULL
    OR coalesce("precision",14) NOT BETWEEN 4 AND 21 THEN
    RAISE EXCEPTION 'Schema, table, column and precision in 4..21 are required' USING ERRCODE='invalid_parameter_value';
  END IF;
  IF NOT coalesce(rbac.reaches("schema") AND rbac.can('read_api'),false) THEN
    RAISE EXCEPTION 'The token cannot read the requested schema' USING ERRCODE='insufficient_privilege';
  END IF;
  target:=format('%I.%I',"schema","table")::regclass;
  FOREACH name IN ARRAY coalesce(group_by,ARRAY[]::text[]) LOOP
    IF name IS NULL OR name='approx_count_distinct' OR name=ANY(seen) THEN
      RAISE EXCEPTION 'Invalid or duplicate aggregate group' USING ERRCODE='invalid_parameter_value';
    END IF;
    seen:=array_append(seen,name);
    groups:=groups||CASE WHEN groups='' THEN '' ELSE ',' END||format('%I',name);
  END LOOP;
  IF filter IS NOT NULL THEN
    IF jsonb_typeof(filter)<>'array' THEN
      RAISE EXCEPTION 'Aggregate filter must be an array' USING ERRCODE='invalid_parameter_value';
    END IF;
    FOR term IN SELECT value FROM jsonb_array_elements(filter) LOOP
      IF jsonb_typeof(term)<>'object' THEN
        RAISE EXCEPTION 'Aggregate filter terms must be objects' USING ERRCODE='invalid_parameter_value';
      END IF;
      IF NOT term ?& ARRAY['column','op','value'] OR (term-ARRAY['column','op','value'])<>'{}'::jsonb
        OR jsonb_typeof(term->'column')<>'string' OR jsonb_typeof(term->'op')<>'string' THEN
        RAISE EXCEPTION 'Aggregate filters require only column, op and value' USING ERRCODE='invalid_parameter_value';
      END IF;
      name:=term->>'column';
      SELECT atttypid INTO target_type FROM pg_attribute
      WHERE attrelid=target AND attname=name AND attnum>0 AND NOT attisdropped;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'Unknown aggregate filter column' USING ERRCODE='invalid_parameter_value';
      END IF;
      operation:=term->>'op';
      literals:=ARRAY[]::text[];
      IF operation='in' AND jsonb_typeof(term->'value')<>'array' THEN
        RAISE EXCEPTION 'IN requires an array value' USING ERRCODE='invalid_parameter_value';
      END IF;
      IF operation<>'is' THEN
        FOR item IN SELECT value FROM jsonb_array_elements(
          CASE WHEN operation='in' THEN term->'value' ELSE jsonb_build_array(term->'value') END) LOOP
          IF jsonb_typeof(item)<>'null' AND jsonb_typeof(item)<>'string'
            AND NOT (jsonb_typeof(item)='number' AND target_type IN ('bigint'::regtype,'numeric'::regtype))
            AND NOT (jsonb_typeof(item)='boolean' AND target_type='boolean'::regtype) THEN
            RAISE EXCEPTION 'Invalid aggregate filter value type' USING ERRCODE='invalid_text_representation';
          END IF;
          literals:=array_append(literals,format('%L::%s',item #>> '{}',format_type(target_type,NULL)));
        END LOOP;
      END IF;
      CASE operation
        WHEN 'in' THEN
          conditions:=conditions||format(' AND %I = ANY(ARRAY[%s]::%s[])',name,array_to_string(literals,','),format_type(target_type,NULL));
        WHEN 'is' THEN
          IF term->'value'='null'::jsonb THEN literal:='NULL';
          ELSIF target_type='boolean'::regtype AND jsonb_typeof(term->'value')='boolean' THEN literal:=upper(term->>'value');
          ELSE RAISE EXCEPTION 'IS requires NULL or a boolean column and value' USING ERRCODE='invalid_parameter_value';
          END IF;
          conditions:=conditions||format(' AND %I IS %s',name,literal);
        ELSE
          operation:=CASE operation WHEN 'eq' THEN '=' WHEN 'neq' THEN '<>' WHEN 'lt' THEN '<'
            WHEN 'lte' THEN '<=' WHEN 'gt' THEN '>' WHEN 'gte' THEN '>=' WHEN 'like' THEN 'LIKE' WHEN 'ilike' THEN 'ILIKE' END;
          IF operation IS NULL THEN
            RAISE EXCEPTION 'Unsupported aggregate filter operator' USING ERRCODE='invalid_parameter_value';
          END IF;
          literal:=literals[1];
          conditions:=conditions||format(' AND %I %s %s',name,operation,literal);
      END CASE;
    END LOOP;
  END IF;
  RETURN QUERY EXECUTE format('SELECT to_jsonb(r) FROM (SELECT %sapi.approx_count_distinct(%I,%L::integer) AS approx_count_distinct FROM %s WHERE %s%s) r',
    CASE WHEN groups='' THEN '' ELSE groups||',' END,"column",coalesce("precision",14),target,conditions,
    CASE WHEN groups='' THEN '' ELSE ' GROUP BY '||groups END);
END $$;

COMMENT ON FUNCTION api.approx_count_distinct(
    text, text, text, text[], integer, jsonb
) IS
'Approximate distinct counts for an explicit schema and structured predicates.';
REVOKE ALL ON FUNCTION api.approx_count_distinct(
    text, text, text, text[], integer, jsonb
) FROM public;
-- Inherit the platform request-role ACL.
-- Deployment role names remain outside the extension artifact.
DO $$ DECLARE item record; BEGIN
  FOR item IN SELECT DISTINCT a.grantee::regrole::text AS role_name FROM pg_proc p
    CROSS JOIN LATERAL aclexplode(coalesce(p.proacl, acldefault('f',p.proowner))) a
    WHERE p.oid='api.approx_count_distinct(text,text,text,text[],integer,jsonb)'::regprocedure
      AND a.privilege_type='EXECUTE' AND a.grantee<>0 AND a.grantee<>p.proowner
  LOOP
    EXECUTE format('GRANT EXECUTE ON FUNCTION api.files(text,text), api.current_snapshot(), api.changes(text,bigint,bigint), api.approx_count_distinct(anyelement,integer) TO %s',item.role_name);
  END LOOP;
END $$;
SELECT backends.register('duckdb', 'backends.duckdb(internal)'::regprocedure,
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
}'::jsonb);
