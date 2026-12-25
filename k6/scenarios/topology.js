/* global __ENV */
/** @import { Kubernetes } from 'k6/x/kubernetes' */
import {
  DATA_URL,
  authHeaders,
  BIG_TABLE,
  FULL_SOURCE,
  checkSql,
  clusterObject,
  clusterScalerAutoscales,
  clusterSettled,
  MIN_INSTANCES,
  NAMESPACE,
  pgdogAvailable,
  postgresPodsMountSecret,
  POSTGREST_URL,
  readRows,
  runCommandJob,
  scenario,
  SCHEMA,
  seedAccessPolicy,
  sqlEquals,
  TABLES,
  uncachedReads,
  userToken,
  waitForAccessPolicyReplication,
  waitUntil,
} from "../lib/index.js";
import { query } from "../lib/emulator.js";

const { expect } = scenario("topology");
const TOPOLOGY_TIMEOUT_SECONDS = Number(__ENV.TOPOLOGY_TIMEOUT_SECONDS || "900");
const SERVING = "serving";

/**
 * Capture pod identities and restart counts before the sync changes serving definitions.
 * @param {Kubernetes} k8s
 * @returns {string}
 */
export function postgrestState(k8s) {
  return JSON.stringify(
    k8s
      .list("Pod", NAMESPACE)
      .filter((pod) => pod.metadata.labels?.["app.kubernetes.io/component"] === "postgrest")
      .map((pod) => [
        pod.metadata.uid,
        (pod.status?.containerStatuses ?? []).reduce(
          (total, status) => total + (status.restartCount ?? 0),
          0,
        ),
      ])
      .toSorted((a, b) => String(a[0]).localeCompare(String(b[0]))),
  );
}

/**
 * Verifies that PostgREST reloaded its schema after the views changed, without a restart, and is available.
 * @param {Kubernetes} k8s
 * @param {string} baseline
 */
function servingReload(k8s, baseline) {
  const deployments = k8s.list("Deployment.apps", NAMESPACE);

  const postgrests = deployments.filter(
    (item) => item.metadata.labels?.["app.kubernetes.io/component"] === "postgrest",
  );

  expect("the PostgREST Deployment is discoverable by label", postgrests.length === 1);

  expect(
    "PostgREST reloaded without a restart",
    baseline !== "[]" && postgrestState(k8s) === baseline,
  );

  expect(
    "the PostgREST Deployment has all replicas available",
    waitUntil(
      TOPOLOGY_TIMEOUT_SECONDS,
      () =>
        k8s
          .list("Deployment.apps", NAMESPACE)
          .filter((item) => postgrests.some((known) => known.metadata.name === item.metadata.name))
          .every((item) => (item.status?.availableReplicas ?? 0) === (item.spec.replicas ?? 0)),
      "the PostgREST replicas to be available",
    ),
  );
}

/**
 * Shell word of the connection string of a standby: the read-only service of the same cluster.
 * @type {"\"$(echo \"$PG_DATABASE_URL\" | sed 's/-rw:/-ro:/')\""}
 */
const STANDBY_DSN = `"$(echo "$PG_DATABASE_URL" | sed 's/-rw:/-ro:/')"`;

/**
 * Verifies the standbys, and that PgDog sends PostgREST reads to them and its listener to the primary.
 * @param {Kubernetes} k8s
 */
function verifyStandbys(k8s) {
  checkSql(
    k8s,
    "streaming-standbys",
    `SELECT count(*) >= ${MIN_INSTANCES - 1} FROM pg_stat_replication WHERE state = 'streaming'`,
    "t",
  );

  checkSql(
    k8s,
    "postgrest-listener-on-primary",
    `SELECT count(*) > 0 FROM pg_stat_activity WHERE usename = '${SERVING}' AND query LIKE 'LISTEN%'`,
    "t",
  );
}

/**
 * Verifies that parallel reads succeed and that PgDog opened backends on a standby for them.
 * @param {Kubernetes} k8s
 */
function verifyReadsReachStandby(k8s) {
  const reads = uncachedReads(POSTGREST_URL, {
    Authorization: `Bearer ${userToken()}`,
    "Accept-Profile": SCHEMA,
  });

  expect(
    "every parallel read on PostgREST succeeds",
    reads.every((response) => response.status === 200),
  );

  const permittedIds = new Set(
    query(`SELECT id FROM \`${FULL_SOURCE}\` WHERE unit_id = 'unit_1'`).map((row) => row.id),
  );
  expect(
    "every parallel PostgREST read returns only permitted source rows",
    reads.every(
      (response) =>
        readRows(response).length > 0 &&
        readRows(response).every((row) => permittedIds.has(row.id)),
    ),
  );

  runCommandJob(
    k8s,
    "reads-reach-the-standby",
    sqlEquals(
      `SELECT count(*) > 0 FROM pg_stat_activity WHERE usename = '${SERVING}' AND backend_type = 'client backend'`,
      "t",
      STANDBY_DSN,
    ),
  );
}

/**
 * Verifies the deployed topology and the read and write paths.
 * @param {Kubernetes} k8s
 */
export function topology(k8s) {
  const timeout = TOPOLOGY_TIMEOUT_SECONDS;

  expect(
    "the cluster settles on a primary and a standby",
    waitUntil(
      timeout,
      () => clusterSettled(k8s),
      "the cluster to settle on a primary and a standby",
    ),
  );

  expect(
    "PgDog is available",
    waitUntil(timeout, () => pgdogAvailable(k8s), "PgDog to be available"),
  );

  expect(
    "the cluster scaler autoscales the instances",
    waitUntil(
      timeout,
      () => clusterScalerAutoscales(k8s),
      "the cluster scaler to own the instance count",
    ),
  );

  expect(
    "every PostgreSQL pod mounts the shared S3 secret",
    postgresPodsMountSecret(k8s, clusterObject(k8s).spec.instances),
  );

  checkSql(
    k8s,
    "topology-state-intact",
    `SELECT count(*) FROM data_proxy.state WHERE table_name IN (${[...TABLES, BIG_TABLE].map((name) => "'test.datasets." + name + "'").join(",")})`,
    String([...TABLES, BIG_TABLE].length),
    "DBOS_SYSTEM_DATABASE_URL",
  );

  verifyStandbys(k8s);
  seedAccessPolicy();
  waitForAccessPolicyReplication(userToken());
  const read = uncachedReads(DATA_URL, authHeaders(userToken()));

  expect(
    "every read through the proxy succeeds",
    read.every((response) => response.status === 200),
  );

  expect(
    "every read through the proxy returns rows",
    read.every((response) => readRows(response).length > 0),
  );

  const permittedIds = new Set(
    query(`SELECT id FROM \`${FULL_SOURCE}\` WHERE unit_id = 'unit_1'`).map((row) => row.id),
  );
  expect(
    "every proxy read returns only permitted source rows",
    read.every((response) => readRows(response).every((row) => permittedIds.has(row.id))),
  );

  verifyReadsReachStandby(k8s);
}

/** @type {Step[]} */
export const steps = [
  {
    scenario: "topology",
    name: "servingReload",
    stage: 150,
    run: ({ k8s, postgrestBaseline }) => servingReload(k8s, postgrestBaseline),
  },
  {
    scenario: "topology",
    name: "topology",
    stage: 330,
    needsData: false,
    run: ({ k8s }) => topology(k8s),
  },
];
