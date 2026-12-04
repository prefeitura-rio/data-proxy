import { consoleCall } from "./console.js";
import { isRecord, readRows, safeJson } from "./http.js";
import { waitUntil } from "./wait.js";

const FINAL_STATUSES = ["SUCCESS", "ERROR", "CANCELLED", "MAX_RECOVERY_ATTEMPTS_EXCEEDED"];

/**
 * Reads one run through the console, or undefined when the client doesn't see it.
 * @param {string} runId
 * @param {string} [client="admin"]
 * @returns {Record<string, unknown> | undefined}
 */
export function readRun(runId, client = "admin") {
    return readRows(consoleCall("GET", `/rpc/sync?id=${encodeURIComponent(runId)}`, client))[0];
}

/**
 * Starts a run for the given schemas and tables, and returns its identifier, or null when the console refuses.
 * @param {string[]} schemas
 * @param {string[]} [tables=[]]
 * @param {string} [client="admin"]
 * @returns {string | null}
 */
export function startRun(schemas, tables = [], client = "admin") {
    const response = consoleCall("POST", "/rpc/sync", client, { action: "start", schemas, tables });
    const document = safeJson(response);
    const runId = isRecord(document) ? document.id : null;

    return response.status === 200 && typeof runId === "string" ? runId : null;
}

/**
 * Waits until a run reaches a final status, and returns that status (undefined if it never did).
 * @param {string} runId
 * @param {number} [timeoutSeconds=600]
 * @param {string} [client="admin"]
 * @returns {string | undefined}
 */
export function waitForRun(runId, timeoutSeconds = 600, client = "admin") {
    waitUntil(
        timeoutSeconds,
        () => FINAL_STATUSES.includes(String(readRun(runId, client)?.status)),
        `run ${runId} to finish`,
    );

    const status = String(readRun(runId, client)?.status);

    return FINAL_STATUSES.includes(status) ? status : undefined;
}
