/* global __VU */
/**
 * The load test of the data proxy. It sends read traffic through the proxy, the console schema and the policy writer, and
 * it gates the run on latency and failure thresholds.
 *
 * Scenarios:
 * - `default` runs the traffic. The `smoke` profile ramps one virtual user for 40 seconds. The `load` and `load10`
 *   profiles ramp the arrival rate to the peak rate over 33 and 10 minutes.
 * - `scaling_observer` runs on the arrival-rate profiles. It polls the deployments and counts each autoscaling increase.
 *
 * Traffic of one iteration, by random pick: a bottleneck case (heavy DuckLake routes and selective lookups), a console
 * read, a policy read, or a weighted route of the proxy. The shares are the settings below, and the proxy routes take the rest.
 *
 * Settings, as environment variables:
 * - `K6_PROFILE`: `smoke` (default), `load` or `load10`.
 * - `K6_THRESHOLD_MODE`: `strict` (default) or `capacity`, which widens the gates and requires one autoscaling event.
 * - `K6_PEAK_RATE`: the arrival rate of the peak, in iterations for each second. The default is 25.
 * - `K6_BOTTLENECK_SHARE`, `K6_CONSOLE_SHARE`, `K6_POLICY_SHARE`: the share of each traffic kind.
 * - `K6_MAX_VUS_MULTIPLIER`: the pool of virtual users, as a multiple of the peak rate.
 * - `K6_GATE_CLIENT_RISK`: `true` also gates the heavy and selective DuckLake latency.
 *
 * Gates in strict mode: every check passes, fewer than 1% of the requests fail, the cache p95 stays under 50 ms, the
 * DuckLake p95 under 300 ms, the console p95 under 1 s, the policy p95 under 500 ms, and no iteration drops.
 * `lib/loadconfig.js` holds all the bounds.
 *
 * Log events: `load_started`, `load_table_synchronized`, `load_check_failed` (the first 25 only),
 * `load_check_failures_suppressed`, `autoscaling_observed` and `autoscaling_read_failed`, plus the step events of
 * `lib/log.js`.
 */

/** @import { Response as K6Response } from 'k6/http' */
import http from "k6/http";
import { check, sleep } from "k6";
import { Kubernetes } from "k6/x/kubernetes";
import { Counter, Rate, Trend } from "k6/metrics";
import {
  consoleProfile,
  CONSOLE_ROUTES,
  API_URL,
  DATA_URL,
  schemaPath,
  authHeaders,
  CONSOLE_ADMIN_CLIENT_ID,
  CONSOLE_VIEWER_CLIENT_ID,
  durationSeconds,
  ensureToken,
  filterRecords,
  readHeader,
  ROUTES,
  HEAVY_LIMIT_MIN,
  info,
  importFixture,
  inStep,
  NAMESPACE,
  OIDC_NO_POLICY_CLIENT_ID,
  OIDC_USER_CLIENT_ID,
  POLICY_CLIENT_ID,
  POSTGREST_URL,
  randomItem,
  safeJson,
  scalingReplicaCounts,
  SCHEMA,
  seedAccessPolicy,
  setScenario,
  setupGet,
  tokenWithExpiry,
  uniqueLimit,
  visibleIds,
  waitForAccessPolicyReplication,
  waitForLocalTables,
  consoleCall,
  warn,
} from "./lib/index.js";
import { accepted, synchronize } from "./lib/journey.js";
import {
  buildScenarios,
  BOTTLENECK_SHARE,
  CLIENT_IDS,
  CONSOLE_SHARE,
  IS_ARRIVAL_RATE,
  K6_PROFILE,
  POLICY_SHARE,
  PROFILE,
  THRESHOLDS,
} from "./lib/loadconfig.js";

setScenario("load");

/** The share of the bottleneck cases that read a heavy route. A selective lookup takes the rest. */
const HEAVY_SHARE = 0.5;

/** The share of the console reads that use the viewer client. The admin client takes the rest. */
const VIEWER_SHARE = 0.7;

/** The pause of a smoke virtual user between iterations, in seconds. */
const THINK_TIME_MIN_SECONDS = 0.5;
const THINK_TIME_SPREAD_SECONDS = 3;

/** How often the scaling observer reads the deployments, in seconds. */
const SCALING_POLL_SECONDS = 5;

const loadRequestFailed = new Rate("load_request_failed");
const loadCheckFailed = new Counter("load_check_failed");

const sourceDuration = {
  cache: new Trend("cache_duration_ms"),
  ducklake: new Trend("ducklake_duration_ms"),
};

const consoleDuration = new Trend("console_duration_ms");
const policyDuration = new Trend("policy_duration_ms");
const ducklakeHeavyDuration = new Trend("ducklake_heavy_duration_ms");
const ducklakeSelectiveDuration = new Trend("ducklake_selective_duration_ms");
const scalingEvents = new Counter("autoscaling_events");

export const options = {
  summaryTrendStats: ["avg", "min", "med", "max", "p(90)", "p(95)", "p(99)"],
  setupTimeout: "20m",
  teardownTimeout: "20m",
  scenarios: buildScenarios(),
  thresholds: THRESHOLDS,
};

const ACCESS_POLICY_ROWS = [
  { subject: "test_user_1", attribute: "unit", value: "unit_1" },
  { subject: "test_user_1", attribute: "region", value: "region_1" },
  { subject: "test_user_1", attribute: "group", value: "group_1" },
];

const SECOND_ACCESS_POLICY_ROWS = [{ subject: "test_user_2", attribute: "unit", value: "unit_2" }];

/**
 * Verifies that a user without a policy gets a 200 with zero rows.
 */
function verifyNoAccess() {
  const token = tokenWithExpiry(OIDC_NO_POLICY_CLIENT_ID);

  const response = setupGet(`${DATA_URL}/full_table?limit=1`, {
    headers: authHeaders(token.token),
    tags: { name: "no_access_check" },
  });

  const body = safeJson(response);

  check(response, {
    "user without policy gets 200": /** @param {K6Response} item */ (item) => item.status === 200,
    "no-access returns zero rows": () => Array.isArray(body) && body.length === 0,
  });
}

/**
 * Reads every console route once with each client that may read it, and stops the run if one of them fails.
 * @param {Record<string, TokenData>} tokens
 */
function verifyConsole(tokens) {
  /** @type {string[]} */
  const failures = [];

  for (const route of CONSOLE_ROUTES) {
    for (const clientId of route.clients) {
      const session = tokens[clientId];
      if (session === undefined)
        throw new Error(`No setup token for the console client ${clientId}`);

      const response = setupGet(`${POSTGREST_URL}${route.path}`, {
        headers: {
          Authorization: `Bearer ${session.token}`,
          "Accept-Profile": consoleProfile(route.path),
        },
        tags: { name: `load_setup:console:${route.name}` },
      });

      if (response.status !== 200)
        failures.push(`${route.name} as ${clientId}: ${response.status}`);
    }
  }

  if (failures.length > 0)
    throw new Error(`The console routes of the load test fail: ${failures.join("; ")}`);
}

/**
 * Fetches tokens for every test user before the load test starts.
 * @returns {SetupData}
 */
export function setup() {
  importFixture();
  synchronize();
  return inStep("load", "setup", prepare);
}

/**
 * @returns {SetupData}
 */
function prepare() {
  info("load_started", {
    profile: K6_PROFILE,
    executor: PROFILE.executor,
    duration: PROFILE.duration,
  });
  const k8s = new Kubernetes();
  seedAccessPolicy(ACCESS_POLICY_ROWS);
  const tokens = CLIENT_IDS.map((id) => tokenWithExpiry(id));

  const otherTokens = Object.fromEntries(
    [CONSOLE_VIEWER_CLIENT_ID, CONSOLE_ADMIN_CLIENT_ID, POLICY_CLIENT_ID].map((id) => [
      id,
      tokenWithExpiry(id),
    ]),
  );

  accepted(
    consoleCall("POST", "/tables", "admin", {
      name: "test.datasets.load_table",
      schema: SCHEMA,
      strategy: "full",
      backends: [{ backend: "duckdb", source: "ducklake", coverage: "synced" }],
    }),
    [201, 409],
  );
  accepted(
    consoleCall("POST", "/rpc/rules", "admin", {
      table: "test.datasets.load_table",
      groups: [{ conditions: [{ column: "unit_id", attribute: "unit" }] }],
    }),
    204,
  );
  const syncStarted = Date.now();
  synchronize(["test.datasets.load_table"]);
  info("load_table_synchronized", { seconds: (Date.now() - syncStarted) / 1000 });
  const [primary] = tokens;
  if (primary === undefined) throw new Error("No load client is configured");

  waitForLocalTables(primary.token);
  verifyNoAccess();
  verifyConsole(otherTokens);
  seedAccessPolicy(SECOND_ACCESS_POLICY_ROWS);
  tokens.forEach(({ token }) => waitForAccessPolicyReplication(token));

  /** @type {Record<string, string[]>} */
  const idsByClient = {};

  CLIENT_IDS.forEach((clientId, index) => {
    const session = tokens[index];
    if (session !== undefined && !(clientId in idsByClient)) {
      idsByClient[clientId] = visibleIds(session.token);
    }
  });

  return {
    tokens,
    idsByClient,
    otherTokens,
    replicaBaseline: scalingReplicaCounts(k8s),
  };
}

/**
 * Picks a weighted route that the selected client can read.
 * @param {string} clientId
 * @returns {Route}
 */
function pickRoute(clientId) {
  const candidates = ROUTES.filter((route) => !route.heavy && route.clients.includes(clientId));
  const totalWeight = candidates.reduce((sum, route) => sum + route.weight, 0);
  let value = Math.random() * totalWeight;

  for (const route of candidates) {
    value -= route.weight;
    if (value < 0) return route;
  }

  throw new Error(`No load route is configured for client: ${clientId}`);
}

/**
 * Records latency by cache status and configured workload.
 * @param {K6Response} response
 * @param {Trend} [ducklakeTrend]
 */
function recordSourceDuration(response, ducklakeTrend) {
  if (readHeader(response, "X-Cache") === "HIT") {
    sourceDuration.cache.add(response.timings.duration);
  } else {
    (ducklakeTrend ?? sourceDuration.ducklake).add(response.timings.duration);
  }
}

/**
 * How many failed checks one virtual user prints, so a bad run doesn't flood the log.
 */
const FAILURE_LOG_LIMIT = 25;
let failuresLogged = 0;

/**
 * @param {string} route
 * @param {string} reason
 * @param {K6Response} response
 */
function recordLoadCheckFailure(route, reason, response) {
  if (failuresLogged === FAILURE_LOG_LIMIT) {
    failuresLogged += 1;
    warn("load_check_failures_suppressed", {
      limit: FAILURE_LOG_LIMIT,
      note: "the metrics keep counting",
    });
  }

  if (failuresLogged < FAILURE_LOG_LIMIT) {
    failuresLogged += 1;

    warn("load_check_failed", {
      route,
      reason,
      status: response.status,
      cache: readHeader(response, "X-Cache") || "none",
      duration_ms: Math.round(response.timings.duration),
      body: String(response.body).slice(0, 160),
    });
  }

  loadCheckFailed.add(1, {
    route,
    reason,
    status: String(response.status),
    cache: readHeader(response, "X-Cache") || "none",
  });
}

/**
 * Records one response of the traffic: the failure rate, one k6 check for each outcome, and a log line and a counter
 * for each outcome that fails.
 * @param {string} route The name that the metrics and the log lines carry.
 * @param {K6Response} response
 * @param {{ reason: string; description: string; ok: boolean }[]} outcomes
 */
function recordResult(route, response, outcomes) {
  loadRequestFailed.add(response.status !== 200);

  for (const { reason, ok } of outcomes) {
    if (!ok) recordLoadCheckFailure(route, reason, response);
  }

  check(
    response,
    Object.fromEntries(outcomes.map(({ description, ok }) => [description, () => ok])),
  );
}

/**
 * Sends one request to a route and checks the status and body shape.
 * @param {Route} route
 * @param {string} token
 */
function request(route, token) {
  const path = route.heavy
    ? `${route.path}&limit=${HEAVY_LIMIT_MIN + Math.floor(Math.random() * HEAVY_LIMIT_MIN)}`
    : route.path;

  const response = http.get(
    route.heavy ? `${POSTGREST_URL}${path}` : `${API_URL}${schemaPath(route.profile)}${path}`,
    {
      headers: { ...authHeaders(token) },
      tags: { name: route.name, tag: route.name },
    },
  );

  recordSourceDuration(response, route.heavy ? ducklakeHeavyDuration : undefined);

  recordResult(route.name, response, [
    { reason: "status", description: `${route.name} returned 200`, ok: response.status === 200 },
    {
      reason: "body",
      description: `${route.name} returned JSON array`,
      ok: route.checkBody(safeJson(response)),
    },
  ]);
}

/**
 * Picks a route and a user, sends one request, then sleeps a random duration.
 * @param {SetupData} data
 */
export default function (data) {
  const vu = (__VU - 1) % CLIENT_IDS.length;
  const clientId = CLIENT_IDS[vu] ?? OIDC_USER_CLIENT_ID;
  const token = ensureToken(clientId, data.tokens[vu]);
  const pick = Math.random();

  if (pick < BOTTLENECK_SHARE) {
    bottleneckCase(clientId, token.token, data);
  } else if (pick < BOTTLENECK_SHARE + CONSOLE_SHARE) {
    consoleTraffic(data);
  } else if (pick < BOTTLENECK_SHARE + CONSOLE_SHARE + POLICY_SHARE) {
    policyTraffic(data);
  } else {
    request(pickRoute(clientId), token.token);
  }

  if (!IS_ARRIVAL_RATE) sleep(THINK_TIME_MIN_SECONDS + Math.random() * THINK_TIME_SPREAD_SECONDS);
}

/**
 * Polls replica counts throughout capacity runs, and records autoscaling increases.
 * @param {SetupData} data
 */
export function observeScaling(data) {
  inStep("load", "observeScaling", () => observe(data));
}

/**
 * @param {SetupData} data
 */
function observe(data) {
  const k8s = new Kubernetes();

  /** @type {Set<string>} */
  const observed = new Set();
  const deadline = Date.now() + durationSeconds(PROFILE.duration ?? "0s") * 1000;

  while (Date.now() < deadline) {
    for (const [name, baseline] of Object.entries(data.replicaBaseline)) {
      if (observed.has(name)) continue;

      try {
        const deployment = k8s.get("Deployment.apps", name, NAMESPACE);
        const replicas = deployment.spec.replicas ?? 0;

        if (replicas > baseline && (deployment.status?.availableReplicas ?? 0) >= replicas) {
          observed.add(name);
          scalingEvents.add(1, { deployment: name });
          info("autoscaling_observed", { deployment: name, from: baseline, to: replicas });
        }
      } catch (error) {
        warn("autoscaling_read_failed", { deployment: name, error: String(error) });
      }
    }

    sleep(SCALING_POLL_SECONDS);
  }
}

/**
 * @param {string} token
 * @param {string[]} ids
 * @param {string} expectedUnit
 */
function selectiveLookup(token, ids, expectedUnit) {
  const id = randomItem(ids);

  const response = http.get(
    `${POSTGREST_URL}/load_table?select=id,unit_id&id=eq.${id}&limit=${uniqueLimit()}`,
    {
      headers: authHeaders(token),
      tags: { name: "selective_lookup" },
    },
  );

  recordSourceDuration(response, ducklakeSelectiveDuration);

  const [row, ...others] = filterRecords(safeJson(response));
  const returnedRequestedRow =
    row !== undefined &&
    others.length === 0 &&
    String(row.id) === id &&
    row.unit_id === expectedUnit;

  recordResult("selective_lookup", response, [
    { reason: "status", description: "selective lookup returned 200", ok: response.status === 200 },
    {
      reason: "body",
      description: "selective lookup returned the requested row",
      ok: returnedRequestedRow,
    },
  ]);
}

/**
 * @param {string} clientId
 * @param {string} token
 * @param {SetupData} data
 */
function bottleneckCase(clientId, token, data) {
  const expectedUnit = clientId === OIDC_NO_POLICY_CLIENT_ID ? "unit_2" : "unit_1";
  const pick = Math.random();
  const heavyRoutes = ROUTES.filter((route) => route.heavy && route.clients.includes(clientId));

  if (pick < HEAVY_SHARE && heavyRoutes.length > 0) {
    request(randomItem(heavyRoutes), token);
  } else {
    selectiveLookup(token, data.idsByClient[clientId] ?? [], expectedUnit);
  }
}

/**
 * Sends one read to the console schema of PostgREST with the token of a console client, as the web app does.
 * @param {ConsoleRoute} route
 * @param {string} clientId
 * @param {string} token
 */
function consoleRead(route, clientId, token) {
  const response = http.get(`${POSTGREST_URL}${route.path}`, {
    headers: { Authorization: `Bearer ${token}`, "Accept-Profile": consoleProfile(route.path) },
    tags: { name: `console:${route.name}`, tag: `console:${route.name}` },
  });

  consoleDuration.add(response.timings.duration);

  const body = safeJson(response);
  const rows = filterRecords(body);
  const name = `console:${route.name}:${clientId}`;

  recordResult(name, response, [
    { reason: "status", description: "console read returned 200", ok: response.status === 200 },
    { reason: "body", description: "console read returned a JSON array", ok: Array.isArray(body) },
    {
      reason: "rows",
      description: "console read returned the expected rows",
      ok: (!route.nonEmpty || rows.length > 0) && (route.checkRows?.(rows) ?? true),
    },
  ]);
}

/**
 * Picks a console route that the client may read, and reads it.
 * @param {SetupData} data
 */
function consoleTraffic(data) {
  const clientId =
    Math.random() < VIEWER_SHARE ? CONSOLE_VIEWER_CLIENT_ID : CONSOLE_ADMIN_CLIENT_ID;
  const token = ensureToken(clientId, data.otherTokens[clientId]);
  consoleRead(
    randomItem(CONSOLE_ROUTES.filter((route) => route.clients.includes(clientId))),
    clientId,
    token.token,
  );
}

/**
 * Reads the access policy of the schema through the proxy, as a service that manages its policy does. Reads only.
 * @param {SetupData} data
 */
function policyTraffic(data) {
  const token = ensureToken(POLICY_CLIENT_ID, data.otherTokens[POLICY_CLIENT_ID]);

  const response = http.get(`${POSTGREST_URL}/policies?limit=20`, {
    headers: { Authorization: `Bearer ${token.token}`, "Accept-Profile": "access" },
    tags: { name: "policy_read", tag: "policy_read" },
  });

  policyDuration.add(response.timings.duration);

  const body = safeJson(response);

  recordResult("policy_read", response, [
    { reason: "status", description: "policy read returned 200", ok: response.status === 200 },
    {
      reason: "body",
      description: "policy read returned the policy rows",
      ok: Array.isArray(body) && body.length > 0,
    },
  ]);
}

/** Removes the load table and synchronizes, so the next run starts from the fixture. */
export function teardown() {
  accepted(consoleCall("DELETE", "/tables?name=eq.test.datasets.load_table", "admin"), [200, 204]);
  synchronize();
}
