/* global __ENV */
export const API_URL =
  __ENV.BASE_URL || "http://istio-ingressgateway.istio-ingress.svc.cluster.local";
export const BIG_TABLE = "big_table";
export const FAILING_TABLE = "failing_table";
export const FULL_TABLE = "full_table";
export const FULL_SOURCE = `test.datasets.${FULL_TABLE}`;
export const HOST = __ENV.API_HOST || "data-proxy.local";
export const MAINTENANCE_CRONJOB = __ENV.MAINTENANCE_CRONJOB || "data-proxy-maintenance";
export const MIN_INSTANCES = 2;
export const MULTI_RLS_TABLE = "multi_rls_table";
export const NAMESPACE = __ENV.NAMESPACE || "data-proxy";
export const OIDC_CLIENT_SECRET = __ENV.OIDC_CLIENT_SECRET || "test-secret";
export const OIDC_NO_POLICY_CLIENT_ID = __ENV.OIDC_NO_POLICY_CLIENT_ID || "api_no_policy";
export const OIDC_USER_CLIENT_ID = __ENV.OIDC_USER_CLIENT_ID || "api";
export const PARTITIONED_SOURCE = __ENV.PARTITIONED_SOURCE || "test.datasets.partitioned_table";
export const PARTITIONED_TABLE = "partitioned_table";
export const PARTITION_COLUMN = "date";
export const PG_IMAGE =
  __ENV.PG_IMAGE || "registry.localhost:5001/data-proxy-postgres:18.0.0-local";
export const SYNC_DEPLOYMENT = __ENV.SYNC_DEPLOYMENT || "data-proxy-sync";
export const CONSOLE_VIEWER_CLIENT_ID = __ENV.OIDC_CONSOLE_CLIENT_ID || "console";
export const CONSOLE_ADMIN_CLIENT_ID = __ENV.OIDC_ADMIN_CLIENT_ID || "admin";
export const POLICY_CLIENT_ID = __ENV.OIDC_POLICY_WRITER_CLIENT_ID || "policy";
export const POLICY_REPLICATION_POLL_INTERVAL_SECONDS = Number(
  __ENV.POLICY_REPLICATION_POLL_INTERVAL_SECONDS || "2",
);

export const POLICY_REPLICATION_TIMEOUT_SECONDS = Number(
  __ENV.POLICY_REPLICATION_TIMEOUT_SECONDS || "120",
);

export const POLL_INTERVAL = 2;

/** The bounds of the waits of the scenarios, in seconds: short, normal, long and slow (a deletion or a scheduled run). */
export const SHORT_WAIT_SECONDS = 30;
export const WAIT_SECONDS = 60;
export const LONG_WAIT_SECONDS = 120;
export const SLOW_WAIT_SECONDS = 180;
export const POSTGREST_URL =
  __ENV.POSTGREST_URL || "http://data-proxy-postgrest.data-proxy.svc.cluster.local:3000";
export const SCHEMA = "default__test";

/**
 * The path prefix of a schema, from its physical name: `default__test` is `/default/test`.
 * @param {string} schema
 * @returns {string}
 */
export const schemaPath = (schema) => `/${schema.replace("__", "/")}`;

/**
 * The S3 folder of the data files of a schema, under the catalog path. It keeps the name that the schema had before it
 * carried its project: the short name in the project default, and `<project>_<schema>` in another one.
 * @param {string} schema
 * @returns {string}
 */
export const dataFolder = (schema) => {
  const [project, short] = schema.split("__");

  if (short === undefined) return schema;

  return project === "default" ? short : `${project}_${short}`;
};

/**
 * The project and the short name of a schema, from its physical name, as the console takes them.
 * @param {string} schema
 * @returns {{ project: string, short_name: string }}
 */
export const schemaIdentity = (schema) => {
  const [project = "default", short = schema] = schema.split("__");

  return { project, short_name: short };
};

export const DATA_URL = `${API_URL}${schemaPath(SCHEMA)}`;
export const SNAPSHOT_SOURCE = __ENV.SNAPSHOT_SOURCE || "test.datasets.snapshot_table";
export const SNAPSHOT_TABLE = "snapshot_table";
export const SYNCED_PARTITIONS = 4;

/** How long a sync run may take before a suite gives up on it. */
export const SYNC_TIMEOUT_SECONDS = 600;
export const TABLES = [FULL_TABLE, SNAPSHOT_TABLE, MULTI_RLS_TABLE, PARTITIONED_TABLE];
export const TOKEN_REFRESH_SECONDS = 60;

export const OIDC_TOKEN_URL =
  __ENV.OIDC_TOKEN_URL ||
  "http://keycloak.keycloak.svc.cluster.local:8080/realms/dev/protocol/openid-connect/token";

export const CLUSTER_NAME = __ENV.CLUSTER_NAME || "data-proxy";
export const CLUSTER_SCALER = "data-proxy-cluster-autoscaler";
export const HEAVY_LIMIT_MIN = 1000;
export const LOAD_TABLES = ["full_table", "multi_rls_table", "load_table"];
export const LOAD_TOKEN_REFRESH_SECONDS = 30;
export const NEW_SCHEMA = "default__e2e_new";
export const NEW_SCHEMA_SOURCE = "test.datasets.new_schema_table";
export const PARALLEL_READS = 10;
export const PAUSED_REPLICAS = "autoscaling.keda.sh/paused-replicas";
export const PGDOG = "data-proxy-pgdog";
export const SECRETS_MOUNT = "/var/lib/postgresql/data/.duckdb/stored_secrets";
export const SECRETS_SUBPATH = "duckdb/secrets";
export const SETUP_ATTEMPTS = 6;
export const SETUP_RETRY_SECONDS = 5;
export const VALKEY_POD = "data-proxy-valkey-0";

/** The tables, the view and the functions of the schema config. */
export const CONFIG_OBJECTS = [
  "projects",
  "schemas",
  "tables",
  "rls",
  "catalog",
  "audit",
  "current",
  "rules",
  "permissions",
];

export const CONFIG_VIEWS = ["projects", "schemas", "tables", "catalog", "audit"];

/** The objects of the schema syncs: the runs, the schedules, the logs, the queues and the errors, with the two readers run and schedule. */
export const SYNCS_VIEWS = [
  "queues",
  "schedules",
  "runs",
  "tasks",
  "steps",
  "logs",
  "errors",
  "overview",
];

export const SYNCS_OBJECTS = [...SYNCS_VIEWS, "run", "schedule"];

/** The objects of the schema api: the views health and synced, and the files of a table. */
export const API_VIEWS = ["health", "synced"];

export const API_OBJECTS = [...API_VIEWS, "files"];
