/** @import { SavedTable } from "../lib/emulator.js" */
import {
  FULL_SOURCE,
  FULL_TABLE,
  SNAPSHOT_SOURCE,
  SNAPSHOT_TABLE,
  SCHEMA,
  consoleCall,
  readRows,
  scenario,
  waitUntil,
  startRun,
  waitForRun,
  stable,
  WAIT_SECONDS,
} from "../lib/index.js";
import { acceptedRows, gateway, synchronize } from "../lib/journey.js";
import { dropTable, query, restoreTable, sqlString, updateRows } from "../lib/emulator.js";
const test = scenario("failure");
/**
 * @returns {void}
 */
function recover() {
  const baseline = acceptedRows(gateway("GET", `/${SNAPSHOT_TABLE}?id=eq.snapshot-row`, "admin"));
  const row = query(`SELECT id, name FROM \`${FULL_SOURCE}\` WHERE unit_id = 'unit_1' LIMIT 1`)[0];
  test.requirePrecondition("another table has a readable fixture row", row !== undefined, {});
  if (row === undefined) return;

  /** @type {SavedTable | undefined} */
  let saved;
  try {
    saved = dropTable(SNAPSHOT_SOURCE);
    updateRows(FULL_SOURCE, "name = 'journey-survives-failure'", `id = ${sqlString(row.id)}`);
    const run = startRun([SCHEMA], [SNAPSHOT_SOURCE, FULL_SOURCE]);
    test.requirePrecondition("the partial-failure run starts", run !== null, {});
    if (run === null) return;
    const status = waitForRun(run);
    test.expect(
      "the partial-failure run reaches a terminal state",
      status === "SUCCESS" || status === "ERROR",
    );
    test.expect(
      "a missing source table appears in run errors",
      waitUntil(WAIT_SECONDS, () =>
        readRows(consoleCall("GET", "/errors?limit=100", "admin")).some((error) =>
          JSON.stringify(error).includes(SNAPSHOT_SOURCE),
        ),
      ),
    );
    const previous = acceptedRows(gateway("GET", `/${SNAPSHOT_TABLE}?id=eq.snapshot-row`, "admin"));
    test.expect(
      "a failed refresh retains the previously published row",
      stable(previous) === stable(baseline),
    );
    test.expect(
      "another table in the same run still publishes",
      acceptedRows(gateway("GET", `/${FULL_TABLE}?id=eq.${row.id}&select=name`, "admin"))[0]
        ?.name === "journey-survives-failure",
    );
    test.expect(
      "run history records the attempted run",
      acceptedRows(consoleCall("GET", `/rpc/run?id=${run}`, "admin")).length === 1,
    );
  } finally {
    if (saved !== undefined) restoreTable(SNAPSHOT_SOURCE, saved);
    updateRows(FULL_SOURCE, `name = ${sqlString(row.name)}`, `id = ${sqlString(row.id)}`);
    synchronize([SNAPSHOT_SOURCE, FULL_SOURCE]);
  }
  test.expect(
    "the restored source becomes readable again",
    acceptedRows(gateway("GET", `/${SNAPSHOT_TABLE}?id=eq.snapshot-row`, "admin")).length === 1,
  );
}

/** @type {Step[]} */
export const steps = [
  {
    scenario: "failure",
    name: "retain old data and recover after a source failure",
    stage: 60,
    run: recover,
  },
];
