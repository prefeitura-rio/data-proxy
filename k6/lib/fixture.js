/* global open */
import { consoleCall } from "./console.js";
import { SCHEMA, SLOW_WAIT_SECONDS } from "./env.js";
import { readRows } from "./http.js";
import { accepted } from "./journey.js";
import { waitUntil } from "./wait.js";

const document = JSON.parse(open("../fixture.json"));

/** Import the test configuration through the API and wait for schema provisioning. */
export function importFixture() {
  accepted(consoleCall("POST", "/rpc/current", "admin", { document }));
  if (
    !waitUntil(
      SLOW_WAIT_SECONDS,
      () =>
        readRows(consoleCall("GET", `/health?name=eq.${SCHEMA}`, "admin"))[0]?.schema_exists ===
        true,
      "fixture schema provisioning",
    )
  ) {
    throw new Error(`Fixture schema ${SCHEMA} did not provision`);
  }
}
