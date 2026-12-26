import {
  SNAPSHOT_SOURCE,
  SNAPSHOT_TABLE,
  PARTITIONED_SOURCE,
  PARTITIONED_TABLE,
  readRows,
  cacheHeader,
  scenario,
} from "../lib/index.js";
import { accepted, acceptedRows, gateway, snapshot, synchronize } from "../lib/journey.js";
import { addColumn, insertRows, query, resetSnapshot, updateRows } from "../lib/emulator.js";
const test = scenario("source_change");
/**
 * @returns {void}
 */
function change() {
  const path = `/${SNAPSHOT_TABLE}?id=eq.snapshot-row&select=version`;
  resetSnapshot();
  synchronize([SNAPSHOT_SOURCE]);
  const before = acceptedRows(gateway("GET", path, "admin"));
  const originalSnapshot = snapshot();
  test.requirePrecondition("the published row starts at A", before[0]?.version === "A", {});
  accepted(gateway("GET", path, "admin"));
  try {
    updateRows(SNAPSHOT_SOURCE, "version = 'B'", "id = 'snapshot-row'");
    test.expect(
      "an unsynchronized source update does not alter published data",
      acceptedRows(gateway("GET", path, "admin"))[0]?.version === "A",
    );
    synchronize([SNAPSHOT_SOURCE]);
    const latest = accepted(gateway("GET", path, "admin"));
    test.expect("the next sync publishes B", readRows(latest)[0]?.version === "B");
    test.expect("publication advances the snapshot", snapshot() > originalSnapshot);
    test.expect("publication invalidates the cached old row", cacheHeader(latest) !== "HIT");
    const changes = acceptedRows(
      gateway("GET", `/rpc/changes?table=${SNAPSHOT_TABLE}&start=${originalSnapshot}`, "admin"),
    );
    test.expect(
      "the change feed includes the updated value",
      changes.some((row) => JSON.stringify(row).includes('"B"')),
    );
    const unchanged = snapshot();
    synchronize([SNAPSHOT_SOURCE]);
    test.expect("a no-change sync keeps its published snapshot", snapshot() === unchanged);
  } finally {
    resetSnapshot();
    synchronize([SNAPSHOT_SOURCE]);
  }
  const date = new Date(Date.now() + 86400000).toISOString().slice(0, 10);
  let columnAdded = false;
  try {
    addColumn(PARTITIONED_SOURCE, "journey_note");
    columnAdded = true;
    const catalogBeforeInsert = snapshot();
    insertRows(PARTITIONED_SOURCE, [
      { id: "e2e-new-partition", date, status: "active", unit_id: "unit_1", journey_note: "fresh" },
    ]);
    const filter = `/${PARTITIONED_TABLE}?id=eq.e2e-new-partition&select=id,date`;
    const live = accepted(gateway("GET", filter, "admin"));
    test.expect(
      "an uncovered partition is readable from the external source",
      readRows(live).length === 1 && snapshot() === catalogBeforeInsert,
    );
    synchronize([PARTITIONED_SOURCE]);
    const published = accepted(
      gateway(
        "GET",
        `/${PARTITIONED_TABLE}?id=eq.e2e-new-partition&select=id,date,journey_note`,
        "admin",
      ),
    );
    test.expect(
      "the new schema and partition reach the published table",
      readRows(published)[0]?.journey_note === "fresh",
    );
    query(`DELETE FROM \`${PARTITIONED_SOURCE}\` WHERE id = 'e2e-new-partition'`);
    const retained = accepted(
      gateway(
        "GET",
        `/${PARTITIONED_TABLE}?id=eq.e2e-new-partition&select=journey_note,id&limit=2`,
        "admin",
      ),
    );
    test.expect(
      "published data survives an unsynchronized source deletion",
      readRows(retained)[0]?.journey_note === "fresh",
    );
  } finally {
    query(`DELETE FROM \`${PARTITIONED_SOURCE}\` WHERE id = 'e2e-new-partition'`);
    if (columnAdded) query(`ALTER TABLE \`${PARTITIONED_SOURCE}\` DROP COLUMN journey_note`);
    synchronize([PARTITIONED_SOURCE]);
  }
}

/** @type {Step[]} */
export const steps = [
  {
    scenario: "source_change",
    name: "publish changed rows, partitions and columns",
    stage: 50,
    run: change,
  },
];
