import {
  consoleCall,
  postgrestCall,
  readRows,
  safeJson,
  isRecord,
  scenario,
  waitUntil,
  readRun,
  waitForRun,
  SCHEMA,
  FULL_SOURCE,
  FULL_TABLE,
  CONFIG_VIEWS,
  SYNCS_VIEWS,
  API_VIEWS,
  SLOW_WAIT_SECONDS,
  WAIT_SECONDS,
} from "../lib/index.js";
import { accepted, acceptedRows, gateway, postgrestRpc } from "../lib/journey.js";
const test = scenario("operations");
/**
 * Starts, cancels, resumes and retries one run, and returns the identifier of the first run, or undefined when a
 * precondition fails.
 * @returns {string | undefined}
 */
function runLifecycle() {
  const begun = safeJson(
    accepted(
      consoleCall("POST", "/rpc/run", "admin", {
        action: "start",
        schemas: [SCHEMA],
        tables: [FULL_SOURCE],
      }),
    ),
  );
  test.requirePrecondition(
    "start returns an execution id",
    isRecord(begun) && typeof begun.id === "string",
    begun,
  );
  if (!isRecord(begun) || typeof begun.id !== "string") return undefined;
  const id = begun.id;
  accepted(consoleCall("POST", "/rpc/run", "admin", { action: "cancel", id }));
  test.requirePrecondition(
    "the cancellation reaches the worker",
    waitForRun(id) === "CANCELLED",
    {},
  );
  accepted(consoleCall("POST", "/rpc/run", "admin", { action: "resume", id }));
  test.requirePrecondition(
    "resume leaves the cancelled state",
    waitUntil(WAIT_SECONDS, () => {
      const status = readRun(id)?.status;
      return status !== undefined && status !== "CANCELLED";
    }),
    {},
  );
  test.expect("the same execution resumes and finishes", waitForRun(id) === "SUCCESS");
  const retried = safeJson(
    accepted(consoleCall("POST", "/rpc/run", "admin", { action: "retry", id })),
  );
  test.requirePrecondition(
    "retry creates a different execution",
    isRecord(retried) && typeof retried.id === "string" && retried.id !== id,
    retried,
  );
  if (!isRecord(retried) || typeof retried.id !== "string") return undefined;
  test.expect("the retried execution finishes", waitForRun(retried.id) === "SUCCESS");
  test.expect(
    "the run retains its requested scope",
    String(JSON.stringify(readRun(retried.id))).includes(SCHEMA),
  );

  return id;
}

/**
 * Verifies who may control a run.
 * @param {string} id
 */
function runPermissions(id) {
  test.expect(
    "a data reader cannot start synchronization",
    consoleCall("POST", "/rpc/run", "api", { action: "start", schemas: [SCHEMA] }).status === 403,
  );
  for (const action of ["cancel", "resume", "retry"]) {
    test.expect(
      `a data reader cannot ${action} synchronization`,
      consoleCall("POST", "/rpc/run", "api", { action, id }).status === 403,
    );
    test.expect(
      `another scope cannot ${action} this execution`,
      consoleCall("POST", "/rpc/run", "admin_other", { action, id }).status === 404,
    );
  }
  test.expect(
    "unknown run actions fail",
    consoleCall("POST", "/rpc/run", "admin", { action: "unknown" }).status === 400,
  );
}

/**
 * Verifies that every console view answers, and that the data stays readable.
 */
function readableViews() {
  const schema = encodeURIComponent(SCHEMA);
  for (const [profile, views] of /** @type {const} */ ([
    ["config", CONFIG_VIEWS],
    ["syncs", SYNCS_VIEWS],
    ["api", API_VIEWS],
  ])) {
    for (const view of views) accepted(postgrestCall(profile, "GET", `/${view}?limit=5`, "admin"));
  }
  const tasks = acceptedRows(consoleCall("GET", "/tasks?limit=5", "admin"));
  test.expect("the run has scoped tasks", tasks.length > 0);
  test.expect(
    "the worker produces readable execution logs",
    acceptedRows(consoleCall("GET", `/logs?schema_name=eq.${SCHEMA}&limit=5`, "admin")).length > 0,
  );
  test.expect(
    "health reports the published schema",
    acceptedRows(postgrestCall("api", "GET", `/health?name=eq.${schema}`, "admin"))[0]
      ?.schema_exists === true,
  );
  test.expect(
    "synced reports the table state",
    acceptedRows(postgrestCall("api", "GET", `/synced?name=eq.${FULL_SOURCE}`, "admin"))[0]
      ?.synced === true,
  );
  test.expect(
    "users can still read after run controls",
    acceptedRows(gateway("GET", `/${FULL_TABLE}?limit=1`)).length === 1,
  );
}

/**
 * Verifies that a function answers the same to a GET and to a POST.
 * @param {string} id
 */
function rpcForms(id) {
  for (const method of /** @type {const} */ (["GET", "POST"])) {
    test.expect(
      `${method} workflow visibility matches the run scope`,
      safeJson(postgrestRpc("syncs", method, "sees", { workflow: id, partition_key: SCHEMA })) ===
        true,
    );
    const scheduleSchema = safeJson(
      postgrestRpc("syncs", method, "schedule_schema", { schedule_name: `sync-${SCHEMA}` }),
    );
    test.expect(`${method} resolves a schema schedule`, scheduleSchema === SCHEMA);
    test.expect(
      `${method} reports the token actor`,
      typeof safeJson(postgrestRpc("syncs", method, "username", {})) === "string",
    );
    postgrestRpc("console", method, "permissions", {});
  }
}

/**
 * Verifies that the console views refuse every write.
 */
function readOnlyViews() {
  for (const view of ["health", "synced"])
    accepted(postgrestCall("console", "GET", `/${view}`, "admin"));
  for (const [profile, resource] of /** @type {const} */ ([
    ["config", "audit"],
    ["access", "audit"],
    ["syncs", "queues"],
    ["syncs", "runs"],
    ["syncs", "schedules"],
    ["syncs", "tasks"],
  ])) {
    const current = acceptedRows(postgrestCall(profile, "GET", `/${resource}?limit=1`, "admin"))[0];
    const body =
      current === undefined
        ? { name: "readonly" }
        : Object.fromEntries(Object.entries(current).filter(([key]) => key !== "id"));
    for (const method of /** @type {const} */ (["POST", "PATCH", "DELETE"])) {
      const response = postgrestCall(
        profile,
        method,
        `/${resource}`,
        "admin",
        method === "DELETE" ? undefined : body,
      );
      test.expect(
        `${method} cannot mutate ${profile}.${resource}`,
        [400, 403, 405].includes(response.status),
      );
    }
  }
  for (const resource of [
    "queues",
    "runs",
    "schedules",
    "tasks",
    "steps",
    "logs",
    "errors",
    "overview",
  ]) {
    const response = postgrestCall("syncs", "PATCH", `/${resource}?limit=0`, "admin", {
      name: "cannot-write",
    });
    const detail = safeJson(response);
    test.expect(
      `${resource} remains read-only`,
      [400, 403, 404, 405].includes(response.status) ||
        (response.status === 500 && isRecord(detail) && detail.code === "55000"),
    );
  }
}

/**
 * @returns {void}
 */
function controls() {
  const id = runLifecycle();
  if (id === undefined) return;

  runPermissions(id);
  readableViews();
  rpcForms(id);
  readOnlyViews();
}

/**
 * Verifies who may change a schedule.
 * @param {string} name The schedule.
 * @param {string} cron The cron expression that a permitted change would set.
 */
function schedulePermissions(name, cron) {
  for (const action of ["set", "pause", "resume"]) {
    test.expect(
      `a data reader cannot ${action} a schedule`,
      consoleCall("POST", "/rpc/schedule", "api", {
        action,
        name,
        ...(action === "set" ? { cron } : {}),
      }).status === 403,
    );
    test.expect(
      `another scope cannot ${action} a schedule`,
      consoleCall("POST", "/rpc/schedule", "admin_other", {
        action,
        name,
        ...(action === "set" ? { cron } : {}),
      }).status === 404,
    );
  }
  test.expect(
    "unknown schedule actions fail",
    consoleCall("POST", "/rpc/schedule", "admin", { action: "unknown", name }).status === 400,
  );
}

/**
 * @returns {void}
 */
function schedules() {
  const name = `sync-${SCHEMA}`;
  const read = () => readRows(consoleCall("GET", `/rpc/schedule?name=${name}`, "admin"))[0];
  test.requirePrecondition(
    "the schema owns a schedule",
    waitUntil(WAIT_SECONDS, () => read() !== undefined),
    {},
  );
  const original = read();
  if (original === undefined) throw new Error(`The schedule ${name} disappeared`);

  const oldCron = String(original.schedule);
  const oldStatus = String(original.status);
  const invoke = /** @param {string} action @param {string} [cron] */ (action, cron) =>
    accepted(
      consoleCall("POST", "/rpc/schedule", "admin", {
        action,
        name,
        ...(cron === undefined ? {} : { cron }),
      }),
    );
  try {
    invoke("pause");
    test.requirePrecondition(
      "pause becomes observable",
      waitUntil(WAIT_SECONDS, () => read()?.status === "PAUSED"),
      {},
    );
    invoke("set", "* * * * *");
    test.expect(
      "a cron edit preserves a paused schedule",
      waitUntil(
        WAIT_SECONDS,
        () => read()?.schedule === "* * * * *" && read()?.status === "PAUSED",
      ),
    );
    const known = new Set(
      readRows(consoleCall("GET", `/rpc/run?schedule_name=eq.${name}&limit=100`, "admin")).map(
        (row) => String(row.id),
      ),
    );
    invoke("resume");
    test.requirePrecondition(
      "resume becomes observable",
      waitUntil(WAIT_SECONDS, () => read()?.status === "ACTIVE"),
      {},
    );
    /** @type {Record<string, unknown> | undefined} */
    let fired;
    test.expect(
      "the schedule starts a real run without a start command",
      waitUntil(SLOW_WAIT_SECONDS, () => {
        fired = readRows(
          consoleCall(
            "GET",
            `/rpc/run?schedule_name=eq.${name}&order=created_at.desc&limit=10`,
            "admin",
          ),
        ).find((row) => !known.has(String(row.id)));
        return fired !== undefined;
      }),
    );
    invoke("set", oldCron);
    if (fired !== undefined)
      test.expect("the scheduled execution completes", waitForRun(String(fired.id)) === "SUCCESS");
    schedulePermissions(name, oldCron);
  } finally {
    invoke("set", oldCron);
    invoke(oldStatus === "PAUSED" ? "pause" : "resume");
    test.expect(
      "the schedule returns to its original state",
      waitUntil(WAIT_SECONDS, () => read()?.schedule === oldCron && read()?.status === oldStatus),
    );
  }
}

/** @type {Step[]} */
export const steps = [
  {
    scenario: "operations",
    name: "start, cancel, resume and retry synchronization",
    stage: 70,
    run: controls,
  },
  {
    scenario: "operations",
    name: "set, pause and resume a real schedule",
    stage: 80,
    run: schedules,
  },
];
