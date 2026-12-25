/** @import { RequestParams, Response as K6Response } from 'k6/http' */
import http from "k6/http";
import { sleep } from "k6";
import {
  CONSOLE_ADMIN_CLIENT_ID,
  CONSOLE_VIEWER_CLIENT_ID,
  FULL_SOURCE,
  HEAVY_LIMIT_MIN,
  LOAD_TABLES,
  LOAD_TOKEN_REFRESH_SECONDS,
  POSTGREST_URL,
  SCHEMA,
  SETUP_ATTEMPTS,
  SETUP_RETRY_SECONDS,
} from "./env.js";
import { isRecord, filterRecords, safeJson } from "./http.js";
import { requestToken } from "./auth.js";
import { waitUntil } from "./wait.js";

/**
 * @param {string} field
 * @param {string[]} allowed
 * @returns {(body: unknown) => boolean}
 */
export function authorizedRows(field, allowed) {
  return /** @param {unknown} body @returns {boolean} */ (body) => {
    if (!Array.isArray(body) || body.length === 0) return false;

    return body.every((row) => isRecord(row) && allowed.includes(String(row[field])));
  };
}

/**
 * @param {string} field
 * @param {string[]} allowed
 * @returns {(body: unknown) => boolean}
 */
export function groupedCounts(field, allowed) {
  return /** @param {unknown} body @returns {boolean} */ (body) => {
    if (!Array.isArray(body) || body.length === 0) return false;

    return body.every(
      (row) =>
        isRecord(row) &&
        allowed.includes(String(row[field])) &&
        typeof row.count === "number" &&
        row.count > 0,
    );
  };
}

/**
 * @param {string} field
 * @returns {(body: unknown) => boolean}
 */
export function sortedDescending(field) {
  return /** @param {unknown} body @returns {boolean} */ (body) => {
    const values = filterRecords(body).map((row) => String(row[field]));

    return values.every((value, index) => index === 0 || (values[index - 1] ?? "") >= value);
  };
}

/**
 * @param {string} status
 * @returns {(body: unknown) => boolean}
 */
export function hasStatus(status) {
  return /** @param {unknown} body @returns {boolean} */ (body) => {
    if (!Array.isArray(body) || body.length === 0) return false;

    return body.every(
      (row) => isRecord(row) && isRecord(row.metadata) && row.metadata.status === status,
    );
  };
}

/**
 * @param {...((body: unknown) => boolean)} checks
 * @returns {(body: unknown) => boolean}
 */
export function combineChecks(...checks) {
  return /** @param {unknown} body @returns {boolean} */ (body) =>
    checks.every((item) => item(body));
}

/**
 * Fetches an OIDC access token with its expiry time.
 * @param {string} clientId
 * @returns {TokenData}
 */
export function tokenWithExpiry(clientId) {
  const { token, lifetime } = requestToken(clientId);

  return { token, expiresAt: Date.now() + lifetime * 1000 };
}

/**
 * Reports whether an answer is not JSON, which is what a proxy returns while a pod restarts.
 * @param {K6Response} response
 * @returns {boolean}
 */
function isTransient(response) {
  if (response.status === 0) return true;

  try {
    JSON.parse(String(response.body));

    return false;
  } catch {
    return true;
  }
}

/**
 * Sends a setup request again while the answer is a transient proxy error, such as during a PostgREST restart.
 * @param {string} url
 * @param {RequestParams} params
 * @returns {K6Response}
 */
export function setupGet(url, params) {
  let response = http.get(url, params);

  for (let attempt = 1; attempt < SETUP_ATTEMPTS && isTransient(response); attempt++) {
    sleep(SETUP_RETRY_SECONDS);
    response = http.get(url, params);
  }

  return response;
}

/**
 * Waits until the sync restores every local load-test table.
 * @param {string} token
 */
export function waitForLocalTables(token) {
  let missing = LOAD_TABLES;

  const populated = waitUntil(
    1200,
    () => {
      missing = LOAD_TABLES.filter((table) => {
        const response = setupGet(`${POSTGREST_URL}/${table}?limit=1`, {
          headers: {
            Authorization: `Bearer ${token}`,
            "Accept-Profile": "default__test",
          },
          tags: { name: `load_setup:${table}` },
        });

        const body = safeJson(response);

        return response.status !== 200 || !Array.isArray(body) || body.length === 0;
      });

      return missing.length === 0;
    },
    "the sync to restore the load tables",
  );

  if (!populated)
    throw new Error(`Local tables were not populated before load: ${missing.join(", ")}`);
}

/**
 * Returns the first ids that the test user can read from load_table.
 * @param {string} token
 * @returns {string[]}
 */
export function visibleIds(token) {
  const response = setupGet(`${POSTGREST_URL}/load_table?select=id&limit=1000`, {
    headers: { Authorization: `Bearer ${token}`, "Accept-Profile": "default__test" },
    tags: { name: "load_setup:ids" },
  });

  const body = safeJson(response);
  const ids = filterRecords(body).map((row) => String(row.id));

  if (response.status !== 200 || ids.length === 0) {
    throw new Error(`Could not read any load_table id: ${response.body}`);
  }

  return ids;
}

/** @type {Record<string, TokenData>} */
const vuTokens = {};

/**
 * Returns a valid token for the given client, refreshing it before it expires.
 * @param {string} clientId
 * @param {TokenData | undefined} current
 * @returns {TokenData}
 */
export function ensureToken(clientId, current) {
  const known = vuTokens[clientId] ?? current;

  if (known !== undefined && Date.now() < known.expiresAt - LOAD_TOKEN_REFRESH_SECONDS * 1000) {
    vuTokens[clientId] = known;

    return known;
  }

  const next = tokenWithExpiry(clientId);
  vuTokens[clientId] = next;

  return next;
}

const DURATION_UNIT_SECONDS = new Map([
  ["s", 1],
  ["m", 60],
  ["h", 3600],
]);

/**
 * @param {string} value
 * @returns {number}
 */
export function durationSeconds(value) {
  const match = /^(\d+)(s|m|h)$/.exec(value);
  if (!match) throw new Error(`Unsupported profile duration: ${value}`);
  const [, amount = "", unit = ""] = match;
  const scale = DURATION_UNIT_SECONDS.get(unit);
  if (scale === undefined) throw new Error(`Unsupported profile duration unit: ${unit}`);

  return Number(amount) * scale;
}

/**
 * @template T
 * @param {T[]} items
 * @returns {T}
 */
export function randomItem(items) {
  const item = items[Math.floor(Math.random() * items.length)];
  if (item === undefined) throw new Error("Cannot pick from an empty list");

  return item;
}

/**
 * @returns {number}
 */
export function uniqueLimit() {
  return HEAVY_LIMIT_MIN + Math.floor(Math.random() * HEAVY_LIMIT_MIN);
}

/** @type {Route[]} */
export const ROUTES = [
  {
    profile: "default__test",
    path: "/full_table?unit_id=eq.unit_1&limit=20",
    name: "test_full_table_unit_1",
    weight: 30,
    clients: ["api"],
    checkBody: authorizedRows("unit_id", ["unit_1"]),
  },
  {
    profile: "default__test",
    path: "/full_table?unit_id=eq.unit_2&limit=20",
    name: "test_full_table_unit_2",
    weight: 30,
    clients: ["api_no_policy"],
    checkBody: authorizedRows("unit_id", ["unit_2"]),
  },
  {
    profile: "default__test",
    path: "/multi_rls_table?region_id=eq.region_1&limit=20",
    name: "test_multi_rls_table_region_1",
    weight: 20,
    clients: ["api"],
    checkBody: authorizedRows("region_id", ["region_1"]),
  },
  {
    profile: "default__test",
    path: "/multi_rls_table?group_id=eq.group_1&limit=20",
    name: "test_multi_rls_table_group_1",
    weight: 15,
    clients: ["api"],
    checkBody: authorizedRows("group_id", ["group_1"]),
  },
  {
    profile: "default__test",
    path: "/multi_rls_table?select=region_id,group_id,count()",
    name: "test_multi_rls_table_group_by",
    heavy: true,
    weight: 5,
    clients: ["api"],
    checkBody: groupedCounts("region_id", ["region_1", "region_2", "region_3"]),
  },
  {
    profile: "default__test",
    path: "/load_table?select=metadata->>status,count()",
    name: "test_load_table_group_by_json",
    heavy: true,
    weight: 5,
    clients: ["api"],
    checkBody: groupedCounts("status", ["active", "inactive", "pending"]),
  },
  {
    profile: "default__test",
    path: "/load_table?select=id,name,unit_id,metadata&order=name.desc",
    name: "test_load_table_scan_sorted",
    heavy: true,
    weight: 5,
    clients: ["api"],
    checkBody: combineChecks(authorizedRows("unit_id", ["unit_1"]), sortedDescending("name")),
  },
  {
    profile: "default__test",
    path: "/load_table?select=id,unit_id,metadata&metadata->>status=eq.active&order=id.desc",
    name: "test_load_table_json_filter_sorted",
    heavy: true,
    weight: 5,
    clients: ["api"],
    checkBody: combineChecks(
      authorizedRows("unit_id", ["unit_1"]),
      hasStatus("active"),
      sortedDescending("id"),
    ),
  },
];

const BOTH_CONSOLE_CLIENTS = [CONSOLE_VIEWER_CLIENT_ID, CONSOLE_ADMIN_CLIENT_ID];

/**
 * What the web app reads from the console schema of PostgREST: the tabs Sync, Config and Query. Reads only.
 * @type {ConsoleRoute[]}
 */
export const CONSOLE_ROUTES = [
  {
    name: "overview",
    path: "/overview",
    clients: BOTH_CONSOLE_CLIENTS,
    nonEmpty: true,
    checkRows: (rows) => rows.some((row) => row.name === SCHEMA),
  },
  {
    name: "runs",
    path: "/rpc/run?order=created_at.desc&limit=20",
    clients: BOTH_CONSOLE_CLIENTS,
    nonEmpty: true,
  },
  { name: "tasks", path: "/tasks?limit=50", clients: BOTH_CONSOLE_CLIENTS, nonEmpty: true },
  { name: "logs", path: "/logs?limit=50", clients: BOTH_CONSOLE_CLIENTS, nonEmpty: false },
  { name: "errors", path: "/errors?limit=20", clients: BOTH_CONSOLE_CLIENTS, nonEmpty: false },
  { name: "health", path: "/health", clients: BOTH_CONSOLE_CLIENTS, nonEmpty: true },
  { name: "synced", path: "/synced?limit=50", clients: BOTH_CONSOLE_CLIENTS, nonEmpty: true },
  { name: "schedules", path: "/rpc/schedule", clients: BOTH_CONSOLE_CLIENTS, nonEmpty: true },
  { name: "queues", path: "/queues", clients: BOTH_CONSOLE_CLIENTS, nonEmpty: true },
  {
    name: "schemas",
    path: "/schemas?select=name",
    clients: BOTH_CONSOLE_CLIENTS,
    nonEmpty: true,
    checkRows: (rows) => rows.some((row) => row.name === SCHEMA),
  },
  {
    name: "tables",
    path: "/tables?select=name,schema&limit=50",
    clients: BOTH_CONSOLE_CLIENTS,
    nonEmpty: true,
  },
  {
    name: "table_files",
    path: `/rpc/files?schema=${SCHEMA}&table=${FULL_SOURCE}`,
    clients: [CONSOLE_ADMIN_CLIENT_ID],
    nonEmpty: true,
    checkRows: (rows) => rows.every((row) => String(row.path).endsWith(".parquet")),
  },
];
