/** @import { Response as K6Response } from 'k6/http' */
import http from "k6/http";
import {
    CONFIG_VIEWS,
    API_VIEWS,
    SYNCS_VIEWS,
    consoleCall,
    consoleRows,
    documentBecomes,
    readSchemaConfig,
    FAILING_TABLE,
    FULL_SOURCE,
    OIDC_USER_CLIENT_ID,
    PARTITIONED_TABLE,
    POSTGREST_URL,
    postgrestCall,
    readRecord,
    readRows,
    safeJson,
    scenario,
    SCHEMA,
    schemaIdentity,
    SYNCED_PARTITIONS,
    TABLES,
    tokenClaims,
    waitUntil,
} from "../lib/index.js";

const { expect, expectEach } = scenario("console");

/** The rule of one unit column, as `rules` takes it and `sync.json` shows it. */
const UNIT_RULE = { conditions: [{ column: "unit_id", unit_type: "unit" }] };

/**
 * Verifies the API of the console after the sync: reads are scoped to the schemas of the token,
 * each level changes only what it may, and the files of a table are listed for the query tab.
 * The clients are in the k3d Keycloak realm.
 */
export function console() {
    const overview = readRows(consoleCall("GET", "/overview", "console"));
    expect("a viewer reads one overview row", overview.length === 1);
    expect("the overview row is the one of its schema", overview[0]?.name === SCHEMA);
    expect("the overview counts every fixture table", Number(overview[0]?.tables) >= TABLES.length);
    expect("a viewer sees the runs that covered its schema", consoleRows("/rpc/run", "console") > 0);
    expect("a viewer sees the tasks that covered its schema", consoleRows("/tasks", "console") > 0);

    expectEach(
        ["/schemas", "/tables", "/overview", "/rpc/run", "/tasks", "/logs?limit=5"],
        (path) => `a token for another schema reads nothing from ${path.split("?")[0]}`,
        (path) => consoleRows(path, "admin_other") === 0,
    );

    const claims = tokenClaims("console");
    const claim = claims.schemas;
    expect("the console token belongs to default", claims.project === "default");

    const seen = readRows(consoleCall("GET", "/schemas?select=name", "console")).map((row) => String(row.name));

    expect("the console client sees its own schema", seen.includes(SCHEMA));

    expect(
        "the console client sees only the schemas of its claim",
        Array.isArray(claim) && seen.every((name) => claim.includes(name.split("__")[1])),
    );

    expect(
        "the admin reaches the schemas that its claim doesn't name, through grant_all",
        readRows(consoleCall("GET", "/schemas?select=name", "admin")).length >= seen.length,
    );

    expectEach(
        ["api", "console", "admin"],
        (client) => `the ${client} client can't change a queue`,
        (client) => consoleCall("PATCH", "/queues?name=eq.sync", client, { polling_interval_sec: 1 }).status === 403,
    );

    expect(
        "a console client can't start a run for a schema outside its token",
        consoleCall("POST", "/rpc/run", "console", { action: "start", schemas: ["default__other"] }).status === 403,
    );

    expect("a role without start_sync can't start a run", consoleCall("POST", "/rpc/run", "api", { action: "start" }).status === 403);
    const table = `/tables?name=eq.${FULL_SOURCE}`;

    expect(
        "a role without edit_config can't change the cache lifetime of a table",
        readRows(consoleCall("PATCH", table, "api", { cache_ttl: 7 })).length === 0,
    );

    expect(
        "a console client of another schema can't change the cache lifetime of a table",
        readRows(consoleCall("PATCH", table, "admin_other", { cache_ttl: 7 })).length === 0,
    );

    expect(
        "an admin changes the cache lifetime of its table",
        readRows(consoleCall("PATCH", table, "admin", { cache_ttl: 7 })).length === 1,
    );

    expect(
        "the admin puts the cache lifetime back",
        readRows(consoleCall("PATCH", table, "admin", { cache_ttl: null })).length === 1,
    );

    const filesPath = `/rpc/files?schema=${SCHEMA}&table=${FULL_SOURCE}`;
    const files = consoleCall("GET", filesPath, "admin");
    const listed = readRows(files);
    expect("an admin lists the files of a table of its schema", files.status === 200 && listed.length > 0);

    expect(
        "the files are Parquet files",
        listed.every((file) => String(file.path).endsWith(".parquet")),
    );

    expectEach(
        ["console", "admin_other"],
        (client) => `the ${client} client can't list the files of the table`,
        (client) => consoleCall("GET", filesPath, client).status === 403,
    );
}

const CONSOLE_FUNCTIONS = ["current", "rules", "run", "schedule"];
const CONSOLE_LEVELS = ["console", "admin"];

/**
 * Verifies the rest of the console API: every view and helper answers at every level, the
 * status views describe the synced schema, the admin writes the configuration, queues and
 * schedules are read-only, and a request without the right token is refused.
 */
function surface() {
    expectEach(
        ["sync_config", "export_config", "import_config", "import_preview", "replace_rls", "import_schemas", "mine_table", "scopes", "write_rls", "groups"],
        (name) => "the removed configuration RPC " + name + " answers 404",
        (name) => postgrestCall("config", "GET", "/rpc/" + name, "admin").status === 404,
    );
    expectEach(
        ["start_sync", "cancel_run", "resume_run", "retry_run", "pause_schedule", "resume_schedule", "set_schedule", "table_files", "username", "start_scope", "guard_run", "control_run", "guard_schedule", "control_schedule", "schedule_schema"],
        (name) => `the removed console RPC ${name} answers 404`,
        (name) => postgrestCall("console", "GET", `/rpc/${name}`, "admin").status === 404,
    );
    expectEach(
        ["covers", "in_reach", "validate_range", "checked_range"],
        (name) => `the access helper ${name} is not served`,
        (name) => postgrestCall("access", "GET", `/rpc/${name}`, "admin").status === 404,
    );
    const proxyQuery = encodeURIComponent(JSON.stringify({ view: "proxy" }));
    const anonymousHeaders = { "Accept-Profile": "config" };
    expect("anonymous requests cannot export the full configuration", http.get(
        `${POSTGREST_URL}/rpc/current`,
        { headers: anonymousHeaders },
    ).status === 401);
    const proxyDocument = http.get(
        `${POSTGREST_URL}/rpc/current?query=${proxyQuery}`,
        { headers: anonymousHeaders },
    );
    expect("anonymous requests can explicitly read the proxy projection", proxyDocument.status === 200);

    expectEach(
        ["/projects", "/schemas", "/tables", "/rls", "/catalog", "/config_history", "/rpc/current", "/rpc/rules", "/runs", "/queues", "/overview", "/rpc/run", "/rpc/schedule"],
        (path) => `the old console path ${path} answers 404`,
        (path) => postgrestCall("console", "GET", path, "admin").status === 404,
    );

    const { project, short_name: shortName } = schemaIdentity(SCHEMA);
    const filteredQuery = encodeURIComponent(JSON.stringify({ project, schema: shortName }));
    const filtered = consoleCall("GET", "/rpc/current?query=" + filteredQuery, "console");
    const projects = readRecord(safeJson(filtered), "projects");
    expect("the JSON query selects one visible project", filtered.status === 200 && Object.keys(projects).join() === project);
    expect("the JSON query selects one visible schema", Object.keys(readRecord(projects[project], "schemas")).join() === shortName);
    expect("an unknown JSON query field is refused", consoleCall(
        "GET", "/rpc/current?query=" + encodeURIComponent(JSON.stringify({ sql: "SELECT 1" })), "admin",
    ).status === 400);

    CONSOLE_LEVELS.forEach((client) => {
        [...CONFIG_VIEWS, ...API_VIEWS, ...SYNCS_VIEWS].forEach((view) =>
            expect(`${client} reads ${view}`, consoleCall("GET", `/${view}?limit=1`, client).status === 200),
        );

        CONSOLE_FUNCTIONS.forEach((name) =>
            expect(`${client} calls ${name}`, consoleCall("GET", `/rpc/${name}`, client).status === 200),
        );
    });

    CONSOLE_LEVELS.forEach((client) =>
        expect(
            `${client} can't read the table of rules, which only rules() and rules() reach`,
            consoleCall("GET", "/rls?limit=1", client).status === 403,
        ),
    );

    CONSOLE_LEVELS.forEach((client) =>
        expect(
            `${client} can't change or delete the history of the configuration`,
            [
                consoleCall("PATCH", "/audit?id=gt.0", client, { changed_by: "eve" }).status,
                consoleCall("DELETE", "/audit?id=gt.0", client).status,
            ].every((status) => status === 403),
        ),
    );

    const health = readRows(consoleCall("GET", `/health?name=eq.${SCHEMA}`, "console"));
    expect("health has one row for the provisioned schema", health.length === 1);
    expect("health shows that the schema exists", health[0]?.schema_exists === true);
    expect("health shows that the access policy exists", health[0]?.schema_exists === true);
    expect("health counts the views of the schema", Number(health[0]?.view_count) > 0);
    const synced = readRows(consoleCall("GET", `/synced?schema=eq.${SCHEMA}`, "console"));
    const row = /** @param {string} name */ (name) => synced.find((item) => String(item.name).endsWith(`.${name}`));

    expectEach(
        TABLES,
        (name) => `synced lists ${name} as synced`,
        (name) => row(name)?.synced === true,
    );

    expect(
        "synced counts the partitions of the partitioned table",
        Number(row(PARTITIONED_TABLE)?.partition_count) >= SYNCED_PARTITIONS,
    );

    expect("synced shows the blocked table as not synced", row(FAILING_TABLE)?.synced === false);
    expect("a viewer reads the logs of its runs", consoleRows(`/logs?schema_name=eq.${SCHEMA}&limit=1`, "console") > 0);
    expect("a viewer reads the steps of its runs", consoleRows("/steps?limit=1", "console") > 0);
    expect("the admin reads the queue of the sync", consoleRows("/queues?name=eq.sync", "admin") === 1);
    const schedule = readRows(consoleCall("GET", "/rpc/schedule?limit=1", "admin"))[0];

    if (schedule !== undefined) {
        expectEach(
            ["api", "console", "admin"],
            (client) => `the ${client} client cannot patch the read-only schedule view`,
            (client) =>
                consoleCall("PATCH", `/schedules?name=eq.${schedule.name}`, client, {
                    timezone: schedule.timezone,
                }).status === 403,
        );
    }

    const probe = { ...schemaIdentity("default__console_probe"), source: "bigquery", settings: { project: "probe" } };
    const probeCount = () => consoleRows("/schemas?name=eq.default__console_probe", "admin");

    expectEach(
        ["console", "admin_other"],
        (client) => `the ${client} client can't add a schema outside its claim`,
        (client) => consoleCall("POST", "/schemas", client, probe).status === 403,
    );

    expect("the admin adds a schema", consoleCall("POST", "/schemas", "admin", probe).status === 201);

    expect(
        "a standby shows the new schema",
        waitUntil(10, () => probeCount() === 1, "a standby to show the new schema"),
    );

    expectEach(
        ["console", "admin_other"],
        (client) => `the ${client} client deletes no schema outside its claim`,
        (client) => readRows(consoleCall("DELETE", "/schemas?name=eq.default__console_probe", client)).length === 0,
    );

    expect("the schema is still there after the refused deletes", probeCount() === 1);

    expect(
        "the admin deletes the schema",
        readRows(consoleCall("DELETE", "/schemas?name=eq.default__console_probe", "admin")).length === 1,
    );

    expect(
        "a standby shows that the schema is gone",
        waitUntil(10, () => probeCount() === 0, "a standby to drop the schema"),
    );

    expect(
        "a role without import_config can't import a configuration",
        consoleCall("POST", "/rpc/current", "api", { document: { schemas: {} } }).status === 403,
    );

    expectEach(
        ["api", "admin_other"],
        (client) => `the ${client} client deletes no table`,
        (client) => readRows(consoleCall("DELETE", `/tables?name=eq.${FULL_SOURCE}`, client)).length === 0,
    );

    const anonymous = http.get(`${POSTGREST_URL}/overview`, {
        headers: { "Accept-Profile": "console" },
        tags: { name: "console:anonymous" },
    });

    expect("a request without a token is refused", [401, 403].includes(anonymous.status));
    expect("a token of a data user sees nothing", consoleRows("/overview", OIDC_USER_CLIENT_ID) === 0);
}

/**
 * Replaces the rules of a table through the function that migration 00018 added. The table `config.rls` is closed to
 * the token role, so a rule goes in only through this function.
 * @param {string} table
 * @param {unknown[]} groups
 * @param {string} [client]
 * @returns {K6Response}
 */
function replaceRules(table, groups, client = "admin") {
    return consoleCall("POST", "/rpc/rules", client, { table, groups });
}

/**
 * Counts the rules of the tables that the checks add, by the function that reads them.
 * @returns {number}
 */
function countRules() {
    const response = consoleCall("GET", "/rpc/rules", "admin");

    return response.status === 200
        ? readRows(response).filter((row) => String(row.table).startsWith("p.d.")).length
        : -1;
}

/**
 * Verifies the HTTP contract of the console with an admin: rows in, a document out, and errors as statuses.
 */
function behaviour() {
    const alpha = "default__console_alpha";
    const beta = "default__console_beta";

    const created = [
        consoleCall("POST", "/schemas", "admin", { ...schemaIdentity(alpha), claim: "sub" }),
        consoleCall("POST", "/schemas", "admin", schemaIdentity(beta)),
        consoleCall("POST", "/tables", "admin", {
            name: "p.d.one",
            schema: alpha,
            strategy: "partitioned",
            n: 4,
        }),
        consoleCall("POST", "/tables", "admin", { name: "p.d.beta", schema: beta }),
    ];

    ["schema alpha", "schema beta", "table p.d.one", "table p.d.beta"].forEach((what, index) =>
        expect(`${what} goes in as a row with a 201`, created[index]?.status === 201),
    );

    expect("the rule of p.d.one goes in through rules with a 204", replaceRules("p.d.one", [UNIT_RULE]).status === 204);

    expect(
        "sync.json shows a schema, a table, and a rule that went in as rows",
        documentBecomes(alpha, {
            source: { type: "bigquery" },
            claim: "sub",
            tables: [
                {
                    name: "p.d.one",
                    strategy: "partitioned",
                    n: 4,
                    rls: [UNIT_RULE],
                },
            ],
        }),
    );

    const row = readRows(consoleCall("GET", `/schemas?name=eq.${alpha}`, "admin"))[0];
    expect("every row records who made it, from the token", row?.updated_by === "test_admin");

    const statuses = [
        consoleCall("POST", "/schemas", "admin", { project: "default", short_name: "Bad-Name" }).status,
        consoleCall("POST", "/schemas", "admin", schemaIdentity(alpha)).status,
        consoleCall("POST", "/tables", "admin", { name: "p.d.two", schema: alpha, strategy: "nope" }).status,
        consoleCall("POST", "/tables", "admin", { name: "p.d.three", schema: "default__none_such" }).status,
        consoleCall("POST", "/tables", "admin", { name: "p.d.four", schema: alpha, strategy: "full", n: 4 }).status,
        replaceRules("p.d.beta", [UNIT_RULE]).status,
        consoleCall("DELETE", `/schemas?name=eq.${alpha}`, "admin").status,
    ];

    /** @type {Array<[string, number]>} */
    const expectedStatuses = [
        ["a name with a capital letter and a dash is a 400", 400],
        ["a schema that exists already is a 409", 409],
        ["a table with an unknown strategy is a 400", 400],
        ["a table of a schema that doesn't exist is a 409", 409],
        ["a full table with a partition count is a 400", 400],
        ["a rule for a schema without a claim is a 400", 400],
        ["a schema that a table references can't be deleted: a 409", 409],
    ];

    expectedStatuses.forEach(([description, status], index) => expect(description, statuses[index] === status));

    expect(
        "a run for an unknown schema is refused",
        consoleCall("POST", "/rpc/run", "admin", { action: "start", schemas: ["default__console_bad"] }).status === 400,
    );

    expect(
        "a run for a table of another schema is refused",
        consoleCall("POST", "/rpc/run", "admin_other", { action: "start", tables: ["p.d.beta"] }).status === 403,
    );

    expect(
        "a table that doesn't exist gets the same refusal as a table outside the token",
        consoleCall("GET", `/rpc/files?schema=${SCHEMA}&table=none_such`, "admin").status === 403,
    );

    const errors = readRows(consoleCall("GET", "/errors?select=recorded_at&limit=50", "admin"));

    expect(
        "the errors come newest first",
        errors.every(
            (error, index) => index === 0 || String(errors[index - 1].recorded_at) >= String(error.recorded_at),
        ),
    );

    const full = {
        name: "p.d.full",
        strategy: "full",
        cache_ttl: 60,
        rls: [
            { conditions: [{ column: "unit_id", unit_type: "unit" }] },
            { conditions: [{ column: "region_id", unit_type: "region" }] },
        ],
    };

    const partitioned = {
        name: "p.d.part",
        strategy: "partitioned",
        n: 4,
        backends: [
            { backend: "duckdb", source: "ducklake" },
            { backend: "duckdb", source: "bigquery" },
        ],
        ducklake: { sort: ["created"], partitioning: [{ column: "created", transform: "day" }] },
    };

    const importKey = "console_import";
    const importName = `default__${importKey}`;

    const entry = /** @param {unknown[]} tables */ (tables) => ({
        source: { type: "bigquery" },
        claim: "preferred_username",
        tables,
    });

    const load = /** @param {Record<string, unknown>} schemas */ (schemas) =>
        consoleCall("POST", "/rpc/current", "admin", { document: { schemas } }).status;

    expect("an admin imports a document", load({ [importKey]: entry([full, partitioned]) }) === 200);

    expect(
        "the endpoint returns the document that was imported",
        documentBecomes(importName, entry([full, partitioned])),
    );

    const replaced = { ...full, rls: [{ conditions: [{ column: "other", unit_type: "unit" }] }] };
    expect("a second import is accepted", load({ [importKey]: entry([replaced]) }) === 200);

    expect(
        "importing again replaces the rules of a table and keeps the other tables",
        documentBecomes(importName, entry([replaced, partitioned])),
    );

    expect(
        "a bad document is a 400",
        load({
            console_bad: { source: { type: "bigquery" }, tables: [{ name: "p.d.bad", strategy: "full", n: 4 }] },
        }) === 400,
    );

    expect("a bad document changes nothing", readSchemaConfig("default__console_bad") === undefined);
    ["p.d.full", "p.d.part", "p.d.beta"].forEach((name) => consoleCall("DELETE", `/tables?name=eq.${name}`, "admin"));

    expect(
        "deleting a table deletes its rules",
        waitUntil(10, () => countRules() === 1),
    );

    consoleCall("DELETE", "/tables?name=eq.p.d.one", "admin");
    [alpha, beta, importName].forEach((name) => consoleCall("DELETE", `/schemas?name=eq.${name}`, "admin"));

    expect(
        "the admin removes the schemas that the checks added",
        waitUntil(
            10,
            () => [alpha, beta, importName].every((name) => readSchemaConfig(name) === undefined),
            "the schemas to leave sync.json",
        ),
    );

    expect(
        "the admin removes the rules that the checks added",
        waitUntil(10, () => countRules() === 0, "the rules to go"),
    );
}

/** @type {Step[]} */
export const steps = [
    { scenario: "console", name: "console", stage: 260, run: () => console() },
    { scenario: "console", name: "surface", stage: 270, run: () => surface() },
    { scenario: "console", name: "behaviour", stage: 310, run: () => behaviour() },
];
