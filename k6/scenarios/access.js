import http from "k6/http";
import {
  API_URL,
  HOST,
  SCHEMA,
  FULL_TABLE,
  PARTITIONED_TABLE,
  PARTITIONED_SOURCE,
  tokenClaims,
  postgrestCall,
  consoleCall,
  readRows,
  safeJson,
  scenario,
  waitUntil,
  stable,
  CONFIG_VIEWS,
  SYNCS_VIEWS,
  API_VIEWS,
  LONG_WAIT_SECONDS,
  SHORT_WAIT_SECONDS,
} from "../lib/index.js";
import { accepted, acceptedRows, gateway, postgrestRpc, synchronize } from "../lib/journey.js";
const test = scenario("access");
const scope = SCHEMA.replace("__", ".");
const rules = JSON.parse(open("../rbac.json"));

/**
 * Returns the permissions that a role holds, with the ones that it inherits from its parent roles.
 * @param {RbacRules} rbac
 * @param {string} name The role.
 * @param {Set<string>} [seen] The roles on the path so far. It stops a cycle of inheritance.
 * @returns {Set<string>}
 */
export function rbacClosure(rbac, name, seen = new Set()) {
  const role = rbac.roles.find((candidate) => candidate.name === name);
  if (role === undefined || seen.has(name)) return new Set();
  seen.add(name);
  const held = new Set(role.permissions ?? []);
  for (const parent of role.inherits ?? []) {
    for (const permission of rbacClosure(rbac, parent, seen)) held.add(permission);
  }
  return held;
}

/**
 * @returns {void}
 */
function access() {
  for (const client of ["api", "policy", "console", "admin", "operator", "admin_other"]) {
    const role = String(tokenClaims(client).role);
    const permissions = safeJson(
      accepted(postgrestCall("config", "GET", "/rpc/permissions", client)),
    );
    test.expect(
      `${client} receives exactly its role permissions`,
      stable(permissions) === stable([...rbacClosure(rules, role)].toSorted()) ||
        (Array.isArray(permissions) &&
          stable(permissions.toSorted()) === stable([...rbacClosure(rules, role)].toSorted())),
    );
  }
  const allowed = acceptedRows(gateway("GET", `/${FULL_TABLE}?select=id,unit_id&limit=20`));
  test.expect(
    "the user sees its own unit",
    allowed.length > 0 && allowed.every((r) => r.unit_id === "unit_1"),
  );
  test.expect(
    "a token without policy sees no rows",
    acceptedRows(gateway("GET", `/${FULL_TABLE}?limit=1`, "api_no_policy")).length === 0,
  );
  test.expect(
    "a token without read_api is refused",
    gateway("GET", `/${FULL_TABLE}?limit=1`, "policy").status === 403,
  );
  test.expect(
    "a token scoped to another schema cannot read the fixture",
    readRows(gateway("GET", `/${FULL_TABLE}?limit=1`, "admin_other")).length === 0,
  );
  for (const authorization of [undefined, "Bearer not-a-token"]) {
    const response = http.get(`${API_URL}/default/test/${FULL_TABLE}`, {
      headers: {
        Host: HOST,
        ...(authorization === undefined ? {} : { Authorization: authorization }),
      },
    });
    test.expect(
      "the gateway refuses missing or invalid credentials",
      [401, 403].includes(response.status),
    );
  }
  for (const profile of ["config", "syncs", "access", "api", "console", "data_proxy"]) {
    const response = gateway("GET", "/rpc/permissions", "operator", undefined, SCHEMA, {
      "Accept-Profile": profile,
    });
    test.expect(
      `the gateway never serves the ${profile} management profile`,
      [400, 403, 404].includes(response.status),
    );
  }
  const subject = String(tokenClaims("api_no_policy").preferred_username);
  for (const resource of ["policy", "policies"]) {
    const target = `/${resource}?scope=eq.${scope}&subject=eq.${encodeURIComponent(subject)}`;
    accepted(postgrestCall("access", "DELETE", target, "admin"), [200, 204]);
    try {
      accepted(
        postgrestCall("access", "POST", `/${resource}`, "admin", {
          scope,
          subject,
          unit_type: "unit",
          unit_id: "unit_2",
        }),
        201,
      );
      test.expect(
        "the policy owner reads the committed grant",
        waitUntil(SHORT_WAIT_SECONDS, () =>
          readRows(postgrestCall("access", "GET", target, "admin")).some(
            (r) => r.unit_id === "unit_2",
          ),
        ),
      );
      test.expect(
        "a new grant changes the user's data",
        waitUntil(LONG_WAIT_SECONDS, () => {
          const rows = readRows(
            gateway("GET", `/${FULL_TABLE}?select=unit_id&limit=20`, "api_no_policy"),
          );
          return rows.length > 0 && rows.every((r) => r.unit_id === "unit_2");
        }),
      );
      accepted(
        postgrestCall("access", "PATCH", `${target}&unit_id=eq.unit_2`, "admin", {
          unit_id: "unit_3",
        }),
      );
      test.expect(
        "an edited grant invalidates cached authorization",
        waitUntil(LONG_WAIT_SECONDS, () => {
          const rows = readRows(
            gateway("GET", `/${FULL_TABLE}?select=unit_id&limit=20`, "api_no_policy"),
          );
          return rows.length > 0 && rows.every((r) => r.unit_id === "unit_3");
        }),
      );
      test.expect(
        "grant changes appear in the audit",
        acceptedRows(
          postgrestCall(
            "access",
            "GET",
            `/audit?subject=eq.${encodeURIComponent(subject)}`,
            "admin",
          ),
        ).length > 0,
      );
    } finally {
      accepted(postgrestCall("access", "DELETE", target, "admin"), [200, 204]);
    }
    test.expect(
      "revocation removes the previously cached rows",
      waitUntil(
        120,
        () =>
          readRows(gateway("GET", `/${FULL_TABLE}?select=unit_id&limit=20`, "api_no_policy"))
            .length === 0,
      ),
    );
  }
  test.expect(
    "a data user cannot create its own grants",
    postgrestCall("access", "POST", "/policy", "api", {
      scope,
      subject,
      unit_type: "*",
      unit_id: "*",
    }).status === 403,
  );
  test.expect(
    "another schema cannot grant fixture access",
    postgrestCall("access", "POST", "/policy", "admin_other", {
      scope,
      subject,
      unit_type: "*",
      unit_id: "*",
    }).status === 403,
  );
  for (const [profile, views] of /** @type {const} */ ([
    ["config", CONFIG_VIEWS],
    ["syncs", SYNCS_VIEWS],
    ["api", API_VIEWS],
  ])) {
    for (const view of views.filter((name) => !["projects", "queues"].includes(name))) {
      const rows = readRows(postgrestCall(profile, "GET", `/${view}?limit=10`, "admin_other"));
      test.expect(
        `another scope reads no ${profile}.${view} fixture rows`,
        rows.every((row) => !JSON.stringify(row).includes(SCHEMA)),
      );
    }
  }
}

/**
 * @returns {void}
 */
function ranges() {
  const subject = String(tokenClaims("api_no_policy").preferred_username);
  const unit = "journey_dates";
  const saved = acceptedRows(consoleCall("GET", "/rpc/rules", "admin")).find(
    (r) => r.table === PARTITIONED_SOURCE,
  )?.groups;
  test.requirePrecondition("the published partitioned table has rules", Array.isArray(saved), {});
  const dates = acceptedRows(
    gateway("GET", `/${PARTITIONED_TABLE}?select=date,count()&order=date.desc&limit=2`, "admin"),
  ).map((r) => String(r.date));
  test.requirePrecondition("the fixture spans distinct dates", dates.length === 2, {});
  for (const method of /** @type {const} */ (["GET", "POST"])) {
    const value = { type: "date", lower: dates[0], upper: dates[0], bounds: "[]" };
    postgrestRpc("access", method, "validate_range", { value });
    test.expect(
      `${method} permits the policy owner scope`,
      safeJson(postgrestRpc("access", method, "reaches", { p_scope: scope })) === true,
    );
  }
  test.expect(
    "invalid range types are refused",
    postgrestCall("access", "POST", "/rpc/validate_range", "admin", { value: { type: "invalid" } })
      .status === 400,
  );
  const target = `/policy?scope=eq.${scope}.${PARTITIONED_TABLE}&subject=eq.${encodeURIComponent(subject)}&unit_type=eq.${unit}`;
  try {
    accepted(
      postgrestCall("access", "POST", "/policy", "admin", {
        scope: `${scope}.${PARTITIONED_TABLE}`,
        subject,
        unit_type: unit,
        range: { type: "date", lower: dates[0], upper: dates[0], bounds: "[]" },
      }),
      201,
    );
    accepted(
      consoleCall("POST", "/rpc/rules", "admin", {
        table: PARTITIONED_SOURCE,
        groups: [{ conditions: [{ column: "date", unit_type: unit }] }],
      }),
      204,
    );
    synchronize([PARTITIONED_SOURCE]);
    test.expect(
      "a date grant limits real source and catalog reads",
      waitUntil(LONG_WAIT_SECONDS, () => {
        const response = gateway(
          "GET",
          `/${PARTITIONED_TABLE}?select=date&limit=20`,
          "api_no_policy",
        );
        const rows = readRows(response);
        return response.status === 200 && rows.length > 0 && rows.every((r) => r.date === dates[0]);
      }),
    );
    const counts = acceptedRows(
      gateway("GET", `/${PARTITIONED_TABLE}?select=date,count()`, "api_no_policy"),
    );
    test.expect(
      "aggregation preserves the range restriction",
      counts.length === 1 && counts[0]?.date === dates[0],
    );
  } finally {
    accepted(postgrestCall("access", "DELETE", target, "admin"), [200, 204]);
    accepted(
      consoleCall("POST", "/rpc/rules", "admin", { table: PARTITIONED_SOURCE, groups: saved }),
      204,
    );
    synchronize([PARTITIONED_SOURCE]);
  }
}

/** @type {Step[]} */
export const steps = [
  {
    scenario: "access",
    name: "grant and revoke real user access",
    stage: 10,
    run: access,
  },
  {
    scenario: "access",
    name: "restrict data with a date range",
    stage: 40,
    run: ranges,
  },
];
