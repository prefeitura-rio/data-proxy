/** @import { Response as K6Response } from 'k6/http' */
import http from "k6/http";
import {
  API_OBJECTS,
  CONFIG_OBJECTS,
  POSTGREST_URL,
  SYNC_TIMEOUT_SECONDS,
  SYNCS_OBJECTS,
} from "./env.js";
import { clientToken } from "./auth.js";
import { isRecord, readRows, safeJson } from "./http.js";
import { rememberRequest } from "./log.js";
import { waitUntil } from "./wait.js";

/**
 * Sends one request to a schema of PostgREST with a token that the caller already has.
 * @param {string} profile
 * @param {Method} method
 * @param {string} path
 * @param {string} token
 * @param {unknown} [body]
 * @returns {K6Response}
 */
function postgrestRequest(profile, method, path, token, body) {
  const response = http.request(
    method,
    `${POSTGREST_URL}${path}`,
    body === undefined ? null : JSON.stringify(body),
    {
      headers: {
        Authorization: `Bearer ${token}`,
        "Accept-Profile": profile,
        "Content-Profile": profile,
        "Content-Type": "application/json",
        Prefer: "return=representation",
      },
      tags: { name: `${profile}:${method}:${path.split("?")[0]}` },
    },
  );

  return rememberRequest(response);
}

/**
 * Sends one request to a schema of PostgREST, as the console does with the token of a user.
 * @param {string} profile
 * @param {Method} method
 * @param {string} path
 * @param {string} clientId
 * @param {unknown} [body]
 * @returns {K6Response}
 */
export function postgrestCall(profile, method, path, clientId, body) {
  return postgrestRequest(profile, method, path, clientToken(clientId), body);
}

/**
 * Tells which schema of PostgREST holds the object of a path: the configuration in `config`, the runs, the
 * schedules, the logs, the queues and the errors in `syncs`, and health, synced and files in `api`.
 * @param {string} path
 * @returns {string}
 */
export function consoleProfile(path) {
  const [pathname = ""] = path.split("?");
  const name = pathname.replace(/^\/(rpc\/)?/, "");

  if (CONFIG_OBJECTS.includes(name)) return "config";

  if (SYNCS_OBJECTS.includes(name)) return "syncs";

  return API_OBJECTS.includes(name) ? "api" : "console";
}

/**
 * Sends one request to the console or the config schema of PostgREST, by the object that the path names.
 * @param {Method} method
 * @param {string} path
 * @param {string} clientId
 * @param {unknown} [body]
 * @returns {K6Response}
 */
export function consoleCall(method, path, clientId, body) {
  return postgrestCall(consoleProfile(path), method, path, clientId, body);
}

const FINAL_STATUSES = ["SUCCESS", "ERROR", "CANCELLED", "MAX_RECOVERY_ATTEMPTS_EXCEEDED"];

/**
 * Reads one run through the console, or undefined when the client doesn't see it.
 * @param {string} runId
 * @param {string} [client="admin"]
 * @returns {Record<string, unknown> | undefined}
 */
export function readRun(runId, client = "admin") {
  return readRows(consoleCall("GET", `/rpc/run?id=${encodeURIComponent(runId)}`, client))[0];
}

/**
 * Starts a run for the given schemas and tables, and returns its identifier, or null when the console refuses.
 * @param {string[]} schemas
 * @param {string[]} [tables=[]]
 * @param {string} [client="admin"]
 * @returns {string | null}
 */
export function startRun(schemas, tables = [], client = "admin") {
  const response = consoleCall("POST", "/rpc/run", client, { action: "start", schemas, tables });
  const document = safeJson(response);
  const runId = isRecord(document) ? document.id : null;

  return response.status === 200 && typeof runId === "string" ? runId : null;
}

/**
 * Waits until a run reaches a final status, and returns that status (undefined if it never did).
 * @param {string} runId
 * @param {number} [timeoutSeconds=SYNC_TIMEOUT_SECONDS]
 * @param {string} [client="admin"]
 * @returns {string | undefined}
 */
export function waitForRun(runId, timeoutSeconds = SYNC_TIMEOUT_SECONDS, client = "admin") {
  waitUntil(
    timeoutSeconds,
    () => FINAL_STATUSES.includes(String(readRun(runId, client)?.status)),
    `run ${runId} to finish`,
  );

  const status = String(readRun(runId, client)?.status);

  return FINAL_STATUSES.includes(status) ? status : undefined;
}
