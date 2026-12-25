import {
  NEW_SCHEMA,
  NEW_SCHEMA_SOURCE,
  consoleCall,
  postgrestCall,
  readRows,
  scenario,
  stable,
  waitUntil,
  appSchemaGone,
  catalogSchemaGone,
  filesGone,
  identityMade,
  identityGone,
  cacheHeader,
  tokenClaims,
  SLOW_WAIT_SECONDS,
  LONG_WAIT_SECONDS,
} from "../lib/index.js";
import { accepted, acceptedRows, gateway, synchronize } from "../lib/journey.js";
import { query } from "../lib/emulator.js";
const test = scenario("lifecycle");
/**
 * @param {Context} { k8s }
 * @returns {void}
 */
function lifecycle({ k8s }) {
  const scope = NEW_SCHEMA.replace("__", ".");
  const subject = "test_admin";
  const identity = `sig_${NEW_SCHEMA}`;
  const remove = () => {
    accepted(postgrestCall("access", "DELETE", `/policies?scope=eq.${scope}`, "admin"), [200, 204]);
    accepted(consoleCall("DELETE", `/tables?name=eq.${NEW_SCHEMA_SOURCE}`, "admin"), [200, 204]);
    accepted(consoleCall("DELETE", `/schemas?name=eq.${NEW_SCHEMA}`, "admin"), [200, 204]);
  };
  test.requirePrecondition(
    "the previous project has finished cleanup",
    waitUntil(SLOW_WAIT_SECONDS, () => appSchemaGone(k8s, "e2ejourney__orders")),
    {},
  );
  remove();
  test.requirePrecondition(
    "the earlier schema is absent",
    waitUntil(SLOW_WAIT_SECONDS, () => appSchemaGone(k8s, NEW_SCHEMA)),
    {},
  );
  try {
    accepted(
      consoleCall("POST", "/schemas", "admin", {
        project: "default",
        short_name: NEW_SCHEMA.replace("default__", ""),
        claim: "preferred_username",
        source: "bigquery",
      }),
      201,
    );
    accepted(
      consoleCall("POST", "/tables", "admin", {
        name: NEW_SCHEMA_SOURCE,
        schema: NEW_SCHEMA,
        strategy: "full",
        cache_ttl: 300,
      }),
      201,
    );
    accepted(
      consoleCall("POST", "/rpc/rules", "admin", {
        table: NEW_SCHEMA_SOURCE,
        groups: [{ conditions: [{ column: "unit_id", unit_type: "unit" }] }],
      }),
      204,
    );
    accepted(
      postgrestCall("access", "POST", "/policies", "admin", {
        scope,
        subject,
        unit_type: "unit",
        unit_id: "unit_1",
      }),
      201,
    );
    test.requirePrecondition(
      "the new schema is provisioned",
      waitUntil(
        180,
        () =>
          readRows(consoleCall("GET", `/health?name=eq.${NEW_SCHEMA}`, "admin"))[0]
            ?.schema_exists === true,
      ),
      {},
    );
    synchronize([NEW_SCHEMA_SOURCE], NEW_SCHEMA);
    const path = "/new_schema_table?select=id,unit_id&order=id&limit=100";
    const expected = query(
      `SELECT id, unit_id FROM \`${NEW_SCHEMA_SOURCE}\` WHERE unit_id = 'unit_1' ORDER BY id`,
    );
    test.requirePrecondition(
      "the new schema serves its permitted source rows",
      waitUntil(LONG_WAIT_SECONDS, () => {
        const response = gateway("GET", path, "admin", undefined, NEW_SCHEMA);
        return response.status === 200 && stable(readRows(response)) === stable(expected);
      }),
      {},
    );
    const warm = accepted(gateway("GET", path, "admin", undefined, NEW_SCHEMA));
    const repeated = accepted(gateway("GET", path, "admin", undefined, NEW_SCHEMA));
    test.expect(
      "repeated user reads preserve the answer",
      stable(readRows(warm)) === stable(readRows(repeated)),
    );
    test.expect("the repeated read uses the proxy cache", cacheHeader(repeated) === "HIT");
    test.expect(
      "another schema cannot reuse the cached answer",
      readRows(gateway("GET", path, "api", undefined, NEW_SCHEMA)).length === 0,
    );
    accepted(consoleCall("PATCH", `/schemas?name=eq.${NEW_SCHEMA}`, "admin", { claim: "sub" }));
    synchronize([NEW_SCHEMA_SOURCE], NEW_SCHEMA);
    test.expect(
      "a different claim does not inherit username grants",
      waitUntil(
        30,
        () =>
          acceptedRows(gateway("GET", `${path}&offset=0`, "admin", undefined, NEW_SCHEMA))
            .length === 0,
      ),
    );
    accepted(
      postgrestCall("access", "POST", "/policies", "admin", {
        scope,
        subject: String(tokenClaims("admin").sub),
        unit_type: "unit",
        unit_id: "unit_2",
      }),
      201,
    );
    const claimExpected = query(
      `SELECT id, unit_id FROM \`${NEW_SCHEMA_SOURCE}\` WHERE unit_id = 'unit_2' ORDER BY id`,
    );
    test.requirePrecondition("the alternate unit has source rows", claimExpected.length > 0, {});
    test.expect(
      "the configured claim selects only its own grants",
      waitUntil(
        30,
        () =>
          stable(readRows(gateway("GET", path, "admin", undefined, NEW_SCHEMA))) ===
          stable(claimExpected),
      ),
    );
    test.expect(
      "the catalog lists the published table",
      acceptedRows(consoleCall("GET", "/catalog", "admin")).some((row) =>
        JSON.stringify(row).includes(NEW_SCHEMA),
      ),
    );
    test.requirePrecondition(
      "a schema storage identity exists before cleanup",
      identityMade(k8s, identity),
      {},
    );
  } finally {
    remove();
    test.expect(
      "removed configuration stops serving data",
      waitUntil(
        120,
        () =>
          gateway("GET", "/new_schema_table?limit=1", "admin", undefined, NEW_SCHEMA).status ===
          404,
      ),
    );
    test.expect(
      "provision removes the database schema",
      waitUntil(SLOW_WAIT_SECONDS, () => appSchemaGone(k8s, NEW_SCHEMA)),
    );
    test.expect(
      "provision removes the catalog schema",
      waitUntil(SLOW_WAIT_SECONDS, () => catalogSchemaGone(k8s, NEW_SCHEMA)),
    );
    test.expect(
      "provision removes data files",
      waitUntil(SLOW_WAIT_SECONDS, () => filesGone(k8s, NEW_SCHEMA)),
    );
    test.expect(
      "provision removes the schema storage identity",
      waitUntil(SLOW_WAIT_SECONDS, () => identityGone(k8s, identity)),
    );
  }
}

/** @type {Step[]} */
export const steps = [
  {
    scenario: "lifecycle",
    name: "publish, cache and remove a schema",
    stage: 90,
    run: lifecycle,
  },
];
