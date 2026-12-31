import {
  FULL_TABLE,
  FULL_SOURCE,
  SCHEMA,
  readRows,
  readHeader,
  safeJson,
  isRecord,
  scenario,
  stable,
} from "../lib/index.js";
import { accepted, acceptedRows, gateway, gatewayRpc, snapshot } from "../lib/journey.js";
import { query } from "../lib/emulator.js";
const test = scenario("serving");
/**
 * @returns {void}
 */
function serve() {
  const source = query(`SELECT id, name, unit_id, metadata FROM \`${FULL_SOURCE}\` ORDER BY id`);
  test.requirePrecondition("the source contains the configured fixture", source.length > 0, {});
  /** @type {{ name: string; filter: string; matches: (row: Record<string, unknown>) => boolean }[]} */
  const cases = [
    { name: "eq", filter: "unit_id=eq.unit_1", matches: (r) => r.unit_id === "unit_1" },
    { name: "neq", filter: "unit_id=neq.unit_1", matches: (r) => r.unit_id !== "unit_1" },
    { name: "gt", filter: "id=gt.2000", matches: (r) => String(r.id) > "2000" },
    { name: "gte", filter: "id=gte.2000", matches: (r) => String(r.id) >= "2000" },
    { name: "lt", filter: "id=lt.2", matches: (r) => String(r.id) < "2" },
    { name: "lte", filter: "id=lte.2", matches: (r) => String(r.id) <= "2" },
    {
      name: "in",
      filter: "unit_id=in.(unit_2,unit_3)",
      matches: (r) => ["unit_2", "unit_3"].includes(String(r.unit_id)),
    },
    { name: "like", filter: "name=like.Row*", matches: (r) => String(r.name).startsWith("Row") },
    {
      name: "ilike",
      filter: "name=ilike.row*",
      matches: (r) => String(r.name).toLowerCase().startsWith("row"),
    },
    {
      name: "is",
      filter: "metadata->>tags=is.null",
      matches: (r) => isRecord(r.metadata) && r.metadata.tags === null,
    },
    {
      name: "or",
      filter: "or=(unit_id.eq.unit_1,unit_id.eq.unit_2)",
      matches: (r) => ["unit_1", "unit_2"].includes(String(r.unit_id)),
    },
    {
      name: "and",
      filter: "and=(id.gt.20,id.lt.50)",
      matches: (r) => String(r.id) > "20" && String(r.id) < "50",
    },
  ];
  for (const sample of cases) {
    const result = acceptedRows(
      gateway(
        "GET",
        `/${FULL_TABLE}?select=id&${sample.filter}&order=id&offset=1&limit=3`,
        "admin",
      ),
    );
    const expected = source
      .filter(sample.matches)
      .slice(1, 4)
      .map((r) => ({ id: r.id }));
    test.expect(
      `${sample.name} returns the source rows in order`,
      stable(result) === stable(expected),
    );
  }
  const head = accepted(
    gateway("HEAD", `/${FULL_TABLE}?limit=3`, "admin", undefined, SCHEMA, {
      Prefer: "count=exact",
    }),
    [200, 206],
  );
  test.expect("HEAD returns no data body", String(head.body ?? "") === "");
  test.expect(
    "HEAD counts the source rows",
    readHeader(head, "Content-Range").endsWith(`/${source.length}`),
  );
  for (const count of ["exact", "planned", "estimated"]) {
    const response = accepted(
      gateway("GET", `/${FULL_TABLE}?select=id&order=id&limit=3`, "admin", undefined, SCHEMA, {
        Prefer: `count=${count}`,
      }),
      [200, 206],
    );
    test.expect(`${count} preserves the requested page`, readRows(response).length === 3);
    test.expect(`${count} returns a total`, /\/\d+$/.test(readHeader(response, "Content-Range")));
  }
  const groups = acceptedRows(
    gateway("GET", `/${FULL_TABLE}?select=unit_id,n:count()&order=unit_id`, "admin"),
  );
  const expectedGroups = [...new Set(source.map((r) => String(r.unit_id)))]
    .toSorted()
    .map((unit_id) => ({ unit_id, n: source.filter((r) => r.unit_id === unit_id).length }));
  test.expect("grouped counts match the source", stable(groups) === stable(expectedGroups));
  const csv = accepted(
    gateway(
      "GET",
      `/${FULL_TABLE}?select=id,unit_id&order=id&limit=3`,
      "admin",
      undefined,
      SCHEMA,
      {
        Accept: "text/csv",
      },
    ),
  );
  test.expect(
    "CSV has the selected columns and rows",
    String(csv.body).trim().split(/\r?\n/).length === 4 &&
      String(csv.body).startsWith("id,unit_id"),
  );
  const object = safeJson(
    accepted(
      gateway("GET", `/${FULL_TABLE}?id=eq.1&select=id`, "admin", undefined, SCHEMA, {
        Accept: "application/vnd.pgrst.object+json",
      }),
    ),
  );
  test.expect("a singular response contains one object", isRecord(object) && object.id === "1");
  const api = safeJson(accepted(gateway("GET", "/", "admin")));
  test.expect(
    "OpenAPI lists the published table",
    isRecord(api) && isRecord(api.paths) && api.paths[`/${FULL_TABLE}`] !== undefined,
  );
  for (const method of ["POST", "PATCH", "DELETE"]) {
    const response = gateway(
      method,
      `/${FULL_TABLE}?id=eq.not-a-fixture`,
      "admin",
      method === "DELETE" ? undefined : { id: "not-a-fixture" },
    );
    test.expect(
      `${method} cannot write the served source`,
      [403, 404, 405].includes(response.status),
    );
  }
  test.expect(
    "unknown columns fail",
    gateway("GET", `/${FULL_TABLE}?select=does_not_exist`, "admin").status === 400,
  );
  const start = snapshot();
  accepted(gateway("POST", "/rpc/snapshot", "admin", {}));
  for (const method of ["GET", "POST"]) {
    gatewayRpc(method, "changes", { table: FULL_TABLE, start });
    const approximate = safeJson(
      gatewayRpc(method, "approx_count_distinct", {
        schema: SCHEMA,
        table: FULL_TABLE,
        column: "unit_id",
      }),
    );
    test.expect(
      `${method} approximate count sees every unit`,
      Array.isArray(approximate) &&
        approximate.length > 0 &&
        Number(approximate[0].approx_count_distinct) >= 4,
    );
  }
}

/** @type {Step[]} */
export const steps = [
  {
    scenario: "serving",
    name: "read, filter and aggregate published data",
    stage: 30,
    run: serve,
  },
];
