/** @typedef {import("k6/http").Response} Response */
import http from "k6/http";
import { API_URL, SCHEMA, SYNC_TIMEOUT_SECONDS, schemaPath } from "./env.js";
import { authHeaders, isRecord, readRows, rpcQuery, safeJson } from "./http.js";
import { clientToken } from "./auth.js";
import { consoleCall, postgrestCall, startRun, waitForRun } from "./console.js";
import { rememberRequest } from "./log.js";

/**
 * Returns the response when its status is one of the expected ones, and throws with the start of the body otherwise.
 * @param {Response} response
 * @param {number | number[]} [status=200]
 * @returns {Response}
 */
export function accepted(response, status = 200) {
  const expected = Array.isArray(status) ? status : [status];
  if (!expected.includes(response.status))
    throw new Error(
      `Expected ${expected.join("/")}, got ${response.status}: ${String(response.body).slice(0, 500)}`,
    );
  return response;
}

/**
 * Sends one request through the proxy with the token of a client, and remembers it for the log of a failed check.
 * @param {string} method
 * @param {string} path The path under the schema, with its query.
 * @param {string} [client="api"] The OIDC client whose token the request carries.
 * @param {unknown} [body] Sent as JSON.
 * @param {string} [schema] The physical schema name. The default is the test schema.
 * @param {Record<string, string>} [headers] Extra headers. They replace the defaults.
 * @returns {Response}
 */
export function gateway(method, path, client = "api", body, schema = SCHEMA, headers = {}) {
  return rememberRequest(
    http.request(
      method,
      `${API_URL}${schemaPath(schema)}${path}`,
      body === undefined ? null : JSON.stringify(body),
      {
        headers: {
          ...authHeaders(clientToken(client)),
          "Accept-Profile": schema,
          "Content-Profile": schema,
          "Content-Type": "application/json",
          ...headers,
        },
        tags: { name: `proxy:${method}:${path.split("?")[0]}` },
      },
    ),
  );
}

/**
 * Starts a sync run and waits until it succeeds. It throws when the run does not start or does not succeed.
 * @param {string[]} [tables=[]] The tables to sync. An empty list syncs the schema.
 * @param {string} [schema] The physical schema name. The default is the test schema.
 * @param {string} [client="admin"]
 * @returns {string} The identifier of the run.
 */
export function synchronize(tables = [], schema = SCHEMA, client = "admin") {
  const id = startRun([schema], tables, client);
  if (id === null) throw new Error(`Sync did not start for ${schema}`);
  const status = waitForRun(id, SYNC_TIMEOUT_SECONDS, client);
  if (status !== "SUCCESS") throw new Error(`Sync ${id} ended as ${status}`);
  return id;
}

/**
 * Reads the current DuckLake snapshot through the proxy.
 * @param {string} [client="admin"]
 * @param {string} [schema] The physical schema name. The default is the test schema.
 * @returns {number}
 */
export function snapshot(client = "admin", schema = SCHEMA) {
  const result = safeJson(accepted(gateway("GET", "/rpc/snapshot", client, undefined, schema)));
  const value = Number(result);
  if (!Number.isFinite(value)) throw new Error(`Invalid snapshot: ${JSON.stringify(result)}`);
  return value;
}

/**
 * Reads the exported configuration document of the console.
 * @returns {Record<string, unknown>}
 */
export function currentConfiguration() {
  const result = safeJson(accepted(consoleCall("GET", "/rpc/current", "operator")));
  if (!isRecord(result)) throw new Error("Expected a configuration document");
  return result;
}

/**
 * Returns the rows of a response that has an expected status.
 * @param {Response} response
 * @returns {Record<string, unknown>[]}
 */
export function acceptedRows(response) {
  return readRows(accepted(response));
}

/**
 * Calls a PostgREST function through the proxy and accepts a 200. A GET sends the arguments in the query string, and a
 * POST sends them as JSON, so one scenario checks both forms.
 * @param {"GET" | "POST"} method
 * @param {string} name The function, such as `changes`.
 * @param {Record<string, unknown>} args
 * @param {string} [client="admin"]
 * @returns {Response}
 */
export function gatewayRpc(method, name, args, client = "admin") {
  return accepted(
    method === "GET"
      ? gateway("GET", `/rpc/${name}${rpcQuery(args)}`, client)
      : gateway("POST", `/rpc/${name}`, client, args),
  );
}

/**
 * Calls a PostgREST function in a schema of the console and accepts a 200, with the same GET and POST forms as
 * `gatewayRpc`.
 * @param {string} profile The schema of PostgREST.
 * @param {"GET" | "POST"} method
 * @param {string} name
 * @param {Record<string, unknown>} args
 * @param {string} [client="admin"]
 * @returns {Response}
 */
export function postgrestRpc(profile, method, name, args, client = "admin") {
  return accepted(
    method === "GET"
      ? postgrestCall(profile, "GET", `/rpc/${name}${rpcQuery(args)}`, client)
      : postgrestCall(profile, "POST", `/rpc/${name}`, client, args),
  );
}
