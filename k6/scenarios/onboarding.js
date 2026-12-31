import {
  consoleCall,
  postgrestCall,
  readRows,
  safeJson,
  isRecord,
  scenario,
  waitUntil,
  clientToken,
  LONG_WAIT_SECONDS,
  SHORT_WAIT_SECONDS,
  SLOW_WAIT_SECONDS,
} from "../lib/index.js";
import {
  accepted,
  acceptedRows,
  gateway,
  postgrestRpc,
  synchronize,
  currentConfiguration,
} from "../lib/journey.js";
const test = scenario("onboarding");
const project = "e2ejourney";
const schema = `${project}__orders`;
const source = "test.datasets.new_schema_table";
const table = "new_schema_table";
const rule = [{ conditions: [{ column: "unit_id", attribute: "unit" }] }];
/**
 * @returns {void}
 */
function remove() {
  accepted(
    postgrestCall("access", "DELETE", `/policies?scope=eq.${project}.orders`, "operator"),
    [200, 204],
  );
  accepted(consoleCall("DELETE", `/tables?schema=eq.${schema}`, "operator"), [200, 204]);
  accepted(consoleCall("DELETE", `/schemas?name=eq.${schema}`, "operator"), [200, 204]);
  accepted(consoleCall("DELETE", `/projects?name=eq.${project}`, "operator"), [200, 204]);
}

/** The configuration that the import step applies. */
const document = {
  projects: {
    [project]: {
      schemas: {
        orders: {
          connection: "test",
          claim: "preferred_username",
          tables: [{ name: source, strategy: "full", cache_ttl: 17, rls: rule }],
        },
      },
    },
  },
};

/**
 * Creates the project, the schema, the table, the row rule and the policy through the console.
 */
function configure() {
  accepted(consoleCall("POST", "/projects", "operator", { name: project }), 201);
  test.expect(
    "the operator sees its new project",
    waitUntil(
      SHORT_WAIT_SECONDS,
      () => readRows(consoleCall("GET", `/projects?name=eq.${project}`, "operator")).length === 1,
    ),
  );
  accepted(
    consoleCall("POST", "/schemas", "operator", {
      project,
      short_name: "orders",
      claim: "preferred_username",
      connection: "test",
    }),
    201,
  );
  test.expect(
    "project names are not directly editable",
    consoleCall("PATCH", `/projects?name=eq.${project}`, "operator", { name: project }).status ===
      403,
  );
  accepted(
    consoleCall("PATCH", `/schemas?name=eq.${schema}`, "operator", {
      claim: "preferred_username",
    }),
  );
  accepted(
    consoleCall("POST", "/tables", "operator", { name: source, schema, strategy: "full" }),
    201,
  );
  accepted(consoleCall("PATCH", `/tables?name=eq.${source}`, "operator", { cache_ttl: 300 }));
  accepted(consoleCall("POST", "/rpc/rules", "operator", { table: source, groups: rule }), 204);
  test.expect(
    "the saved rule belongs to the source table",
    waitUntil(SHORT_WAIT_SECONDS, () =>
      readRows(consoleCall("GET", "/rpc/rules", "operator")).some((row) => row.table === source),
    ),
  );
  accepted(
    postgrestCall("access", "POST", "/policies", "operator", {
      scope: `${project}.orders`,
      subject: "test_operator",
      attribute: "*",
      value: "*",
    }),
    201,
  );
}

/**
 * Verifies that the new schema provisions, syncs and serves rows through the gateway.
 */
function serveNewSchema() {
  test.requirePrecondition(
    "provision creates the schema",
    waitUntil(
      SLOW_WAIT_SECONDS,
      () =>
        readRows(consoleCall("GET", `/health?name=eq.${schema}`, "operator"))[0]?.schema_exists ===
        true,
    ),
    {},
  );
  synchronize([source], schema, "operator");
  test.requirePrecondition(
    "the gateway discovers the new schema",
    waitUntil(
      LONG_WAIT_SECONDS,
      () => gateway("GET", `/${table}?limit=1`, "operator", undefined, schema).status === 200,
    ),
    {},
  );
  const response = accepted(
    gateway("GET", `/${table}?select=id,unit_id&order=id&limit=5`, "operator", undefined, schema),
  );
  test.expect(
    "the new schema serves source rows through the gateway",
    readRows(response).length === 5,
  );
  test.expect(
    "a token bound to another project cannot read them",
    readRows(gateway("GET", `/${table}?limit=1`, "api", undefined, schema)).length === 0,
  );
}

/**
 * Verifies the preview, the import, the export and the audit history of the configuration.
 */
function importConfiguration() {
  const preview = safeJson(
    accepted(consoleCall("POST", "/rpc/current", "operator", { document, preview: true })),
  );
  test.expect(
    "an import preview describes changes",
    isRecord(preview) &&
      preview.preview === true &&
      Array.isArray(preview.changes) &&
      preview.changes.length > 0,
  );
  test.expect(
    "preview does not change the stored cache lifetime",
    readRows(consoleCall("GET", `/tables?name=eq.${source}`, "operator"))[0]?.cache_ttl === 300,
  );
  accepted(consoleCall("POST", "/rpc/current", "operator", { document }));
  test.expect(
    "applying the import changes the stored configuration",
    waitUntil(
      SHORT_WAIT_SECONDS,
      () =>
        readRows(consoleCall("GET", `/tables?name=eq.${source}`, "operator"))[0]?.cache_ttl === 17,
    ),
  );
  const exported = currentConfiguration();
  test.expect(
    "export includes the imported project",
    isRecord(exported.projects) && exported.projects[project] !== undefined,
  );
  accepted(consoleCall("GET", "/catalog", "operator"));
  test.expect(
    "configuration changes appear in audit history",
    readRows(consoleCall("GET", "/audit?limit=100&order=id.desc", "operator")).some((row) =>
      JSON.stringify(row).includes(source),
    ),
  );
}

/**
 * Verifies the permission functions and the listing of the published files.
 */
function listFiles() {
  for (const method of /** @type {const} */ (["GET", "POST"])) {
    const permissions = safeJson(postgrestRpc("config", method, "permissions", {}, "operator"));
    test.expect(
      `${method} permissions describe the operator`,
      Array.isArray(permissions) && permissions.includes("read_files"),
    );
  }
  const args = { schema, table: source };
  test.expect(
    "the operator can list published files",
    acceptedRows(
      postgrestCall("api", "GET", `/rpc/files?schema=${schema}&table=${source}`, "operator"),
    ).length > 0,
  );
  accepted(postgrestCall("api", "POST", "/rpc/files", "operator", args));
  test.expect(
    "a reader without read_files cannot list them",
    postgrestCall("api", "POST", "/rpc/files", "api", args).status === 403,
  );
  accepted(consoleCall("PATCH", `/schemas?name=eq.${schema}`, "operator", { encrypted: true }));
  try {
    test.expect(
      "encrypted files refuse a browser listing",
      waitUntil(
        SHORT_WAIT_SECONDS,
        () => postgrestCall("api", "POST", "/rpc/files", "operator", args).status === 409,
      ),
    );
  } finally {
    accepted(consoleCall("PATCH", `/schemas?name=eq.${schema}`, "operator", { encrypted: false }));
  }
}

/**
 * Verifies the requests that the console refuses.
 */
function refuseRequests() {
  test.expect(
    "an invalid schema name is refused",
    consoleCall("POST", "/schemas", "operator", {
      project,
      short_name: "Bad-Name",
      connection: "test",
    }).status === 400,
  );
  test.expect(
    "a data user cannot import a configuration",
    consoleCall("POST", "/rpc/current", "api", { document }).status === 403,
  );
  test.expect(
    "a data user cannot replace row rules",
    consoleCall("POST", "/rpc/rules", "api", { table: source, groups: [] }).status === 403,
  );
  test.expect(
    "the operator token is issued by Keycloak",
    clientToken("operator").split(".").length === 3,
  );
}

/**
 * @returns {void}
 */
function onboard() {
  remove();
  try {
    configure();
    serveNewSchema();
    importConfiguration();
    listFiles();
    refuseRequests();
  } finally {
    remove();
  }
}

/**
 * @returns {void}
 */
function projectScope() {
  const name = "e2eprojecta";
  const removeProject = () => {
    accepted(consoleCall("DELETE", `/schemas?project=eq.${name}`, "project_user"), [200, 204]);
    accepted(consoleCall("DELETE", `/projects?name=eq.${name}`, "project_user"), [200, 204]);
  };
  removeProject();
  try {
    accepted(consoleCall("POST", "/projects", "project_user", { name }), 201);
    accepted(
      consoleCall("POST", "/schemas", "project_user", {
        project: name,
        short_name: "first",
        connection: "test",
      }),
      201,
    );
    accepted(
      consoleCall("POST", "/schemas", "project_user", {
        project: name,
        short_name: "second",
        connection: "test",
      }),
      201,
    );
    test.expect(
      "a project wildcard includes schemas created after the token",
      waitUntil(
        SHORT_WAIT_SECONDS,
        () =>
          readRows(consoleCall("GET", `/schemas?project=eq.${name}`, "project_user")).length === 2,
      ),
    );
    test.expect(
      "another project cannot list those schemas",
      readRows(consoleCall("GET", `/schemas?project=eq.${name}`, "project_other")).length === 0,
    );
    test.expect(
      "another project cannot create a schema there",
      consoleCall("POST", "/schemas", "project_other", {
        project: name,
        short_name: "intruder",
        connection: "test",
      }).status === 403,
    );
    test.expect(
      "a nonempty project cannot be deleted",
      consoleCall("DELETE", `/projects?name=eq.${name}`, "project_user").status === 400,
    );
  } finally {
    removeProject();
  }
}

/** @type {Step[]} */
export const steps = [
  {
    scenario: "onboarding",
    name: "configure, publish and import",
    stage: 20,
    run: onboard,
  },
  {
    scenario: "onboarding",
    name: "isolate a project wildcard",
    stage: 21,
    run: projectScope,
  },
];
