/* global __VU */
import http from "k6/http";
import { isRecord, safeJson } from "./http.js";
import { waitUntil } from "./wait.js";
const API = "https://bigquery.googleapis.com/bigquery/v2";
/** @typedef {{ name: string; type: string; mode?: string; fields?: Field[] }} Field */
/** @typedef {{ v: unknown }} Cell */
/** @typedef {{ metadata: Record<string, unknown>; rows: Record<string, unknown>[] }} SavedTable */
let token = "";
let jobs = 0;
/**
 * @param {string} method
 * @param {string} path
 * @param {unknown} [body]
 * @returns {Record<string, unknown>}
 */
function request(method, path, body) {
  if (token === "") {
    const response = http.post("https://oauth2.googleapis.com/token", {
      grant_type: "refresh_token",
      client_id: "emulator",
      client_secret: "emulator",
      refresh_token: "emulator",
    });
    const result = safeJson(response);
    if (response.status !== 200 || !isRecord(result) || typeof result.access_token !== "string") {
      throw new Error(`Emulator token request failed: ${response.status}`);
    }
    token = result.access_token;
  }
  const response = http.request(
    method,
    `${API}${path}`,
    body === undefined ? null : JSON.stringify(body),
    {
      headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
      tags: { name: `emulator:${method}:${path.split("?")[0]}` },
    },
  );
  if (response.status < 200 || response.status >= 300) {
    throw new Error(
      `Emulator ${method} ${path}: ${response.status}: ${String(response.body).slice(0, 500)}`,
    );
  }
  const result = safeJson(response);
  return isRecord(result) ? result : {};
}

/**
 * @param {string} table
 * @returns {string}
 */
function reference(table) {
  if (!/^test\.datasets\.[a-z_][a-z0-9_]*$/.test(table))
    throw new Error(`Not a local fixture: ${table}`);
  return `/projects/test/datasets/datasets/tables/${table.split(".")[2]}`;
}

/**
 * @param {Field} field
 * @param {unknown} value
 * @returns {unknown}
 */
function decode(field, value) {
  if (value === null || value === undefined) return null;
  if (field.mode === "REPEATED" && Array.isArray(value)) {
    return value.map((cell) => decode({ ...field, mode: "NULLABLE" }, cell.v));
  }
  if (
    (field.type === "RECORD" || field.type === "STRUCT") &&
    isRecord(value) &&
    Array.isArray(value.f)
  ) {
    const cells = value.f;

    return Object.fromEntries(
      (field.fields ?? []).map((child, index) => [child.name, decode(child, cells[index]?.v)]),
    );
  }
  if (["INTEGER", "INT64", "FLOAT", "FLOAT64", "NUMERIC"].includes(field.type))
    return Number(value);
  if (["BOOLEAN", "BOOL"].includes(field.type)) return value === true || value === "true";
  return value;
}

/**
 * @param {string} sql
 * @returns {Record<string, unknown>[]}
 */
export function query(sql) {
  const job = request("POST", "/projects/test/jobs", {
    jobReference: { projectId: "test", jobId: `k6_${__VU}_${Date.now()}_${jobs++}` },
    configuration: { query: { query: sql, useLegacySql: false } },
  });
  const id = isRecord(job.jobReference) ? job.jobReference.jobId : undefined;
  if (typeof id !== "string") throw new Error("Emulator returned no job id");
  /** @type {Record<string, unknown>} */
  let result = {};
  if (
    !waitUntil(
      30,
      () => {
        result = request("GET", `/projects/test/queries/${id}?maxResults=100000`);
        return result.jobComplete === true;
      },
      "emulator query completion",
    )
  )
    throw new Error("Emulator query timed out");
  const fields =
    isRecord(result.schema) && Array.isArray(result.schema.fields) ? result.schema.fields : [];
  const rows = Array.isArray(result.rows) ? result.rows : [];
  if (result.pageToken !== undefined && result.pageToken !== "")
    throw new Error("Emulator fixture query exceeds one page");
  return rows.map((row) =>
    Object.fromEntries(fields.map((field, index) => [field.name, decode(field, row.f[index]?.v)])),
  );
}

/**
 * @param {string} table
 * @param {Record<string, unknown>[]} rows
 * @returns {void}
 */
export function insertRows(table, rows) {
  const result = request("POST", `${reference(table)}/insertAll`, {
    rows: rows.map((json) => ({ json })),
  });
  if (Array.isArray(result.insertErrors) && result.insertErrors.length > 0)
    throw new Error(JSON.stringify(result.insertErrors));
}

/**
 * Quotes a value as a GoogleSQL string literal, so a value with a quote or a backslash stays one literal.
 * @param {unknown} value
 * @returns {string}
 */
export function sqlString(value) {
  return `'${String(value).replace(/[\\']/g, "\\$&")}'`;
}

/**
 * @param {string} table
 * @param {string} assignments
 * @param {string} condition
 * @returns {void}
 */
export function updateRows(table, assignments, condition) {
  reference(table);
  query(`UPDATE \`${table}\` SET ${assignments} WHERE ${condition}`);
}

/**
 * @param {string} table
 * @returns {SavedTable}
 */
export function dropTable(table) {
  const metadata = request("GET", reference(table));
  const rows = query(`SELECT * FROM \`${table}\``);
  request("DELETE", reference(table));
  return { metadata, rows };
}

/**
 * @param {string} table
 * @param {SavedTable} saved
 * @returns {void}
 */
export function restoreTable(table, saved) {
  reference(table);
  const metadata = Object.fromEntries(
    [
      "tableReference",
      "schema",
      "timePartitioning",
      "rangePartitioning",
      "requirePartitionFilter",
      "clustering",
    ]
      .filter((key) => saved.metadata[key] !== undefined)
      .map((key) => [key, saved.metadata[key]]),
  );
  request("POST", "/projects/test/datasets/datasets/tables", metadata);
  if (saved.rows.length > 0) insertRows(table, saved.rows);
}

/**
 * @param {string} table
 * @param {string} name
 * @returns {void}
 */
export function addColumn(table, name) {
  reference(table);
  if (!/^[a-z_][a-z0-9_]*$/.test(name)) throw new Error("Invalid fixture column");
  query(`ALTER TABLE \`${table}\` ADD COLUMN ${name} STRING`);
}

/**
 * @returns {void}
 */
export function resetSnapshot() {
  updateRows("test.datasets.snapshot_table", "version = 'A'", "id = 'snapshot-row'");
}
