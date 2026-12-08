/** @import { Kubernetes } from 'k6/x/kubernetes' */
import {
    clearProxyCache,
    clientToken,
    directPostgrest,
    decodeClaims,
    FULL_TABLE,
    MIN_INSTANCES,
    MULTI_RLS_TABLE,
    PARTITIONED_TABLE,
    podsForComponent,
    proxyGet,
    readyInstances,
    readRows,
    runCommandJob,
    scenario,
    SCHEMA,
    SNAPSHOT_TABLE,
    SNAPSHOT_SOURCE,
    mutateSnapshotFixture,
    startRun,
    waitForRun,
    waitForJob,
    snapshotHeader,
    snapshotValue,
    sourceHeader,
    TABLES,
    userToken,
} from "../lib/index.js";

const { expect } = scenario("ducklake");

/**
 * Verifies every table is served by the sources its configuration allows.
 * @param {string} token
 */
export function publication(token) {
    /** @type {Record<string, string>} */
    const expected = {
        [FULL_TABLE]: "ducklake",
        [SNAPSHOT_TABLE]: "ducklake",
        [MULTI_RLS_TABLE]: "ducklake",
        [PARTITIONED_TABLE]: "ducklake+bigquery",
    };

    TABLES.forEach((table) => {
        const response = proxyGet(`/${table}?limit=1`, token);
        expect(`${table} answers 200 after DuckLake publication`, response.status === 200);

        expect(
            `${table} is served by ${expected[table]} after DuckLake publication`,
            sourceHeader(response) === expected[table],
        );

        expect(`${table} reports the DuckLake snapshot it read`, /^[0-9]+$/.test(snapshotHeader(response)));
    });
}

/**
 * Verifies the sync workers run and the schema has its metadata schema in the catalog database.
 * @param {Kubernetes} k8s
 */
function catalogSync(k8s) {
    const syncPods = podsForComponent(k8s, "sync");
    expect("at least one sync pod is running", syncPods.length > 0);

    runCommandJob(
        k8s,
        "check-writer-catalog",
        `test "$(psql "$DUCKLAKE_CATALOG_URL" -tAc "SELECT count(*) FROM information_schema.schemata WHERE schema_name = '${SCHEMA}'")" = 1`,
    );
}

/**
 * Verifies every live PostgreSQL instance serves the published snapshot from its own catalog.
 * Direct SQL sessions use the same token claims as the public snapshot request.
 * @param {Kubernetes} k8s
 * @param {string} token
 */
function instanceCatalogs(k8s, token) {
    const snapshot = snapshotValue(token);
    const instances = readyInstances(k8s);
    expect("the cluster has a primary and a standby, and both are ready", instances.length >= MIN_INSTANCES);

    for (const instance of instances) {
        const host = instance.status?.podIP ?? "";
        const dsn = `$(echo "$PG_DATABASE_URL" | sed 's#@[^:/]*#@${host}#')`;

        runCommandJob(
            k8s,
            `instance-snapshot-${instance.metadata.name}`,
            `test "$(printf '%s' "$SQL_STATEMENT" | psql "${dsn}" -qAt -v ON_ERROR_STOP=1 -v claims="$REQUEST_CLAIMS")" = ${JSON.stringify(snapshot)}`,
            {
                env: [
                    { name: "REQUEST_CLAIMS", value: JSON.stringify(decodeClaims(token)).replace(/\$/g, () => "$$") },
                    {
                        name: "SQL_STATEMENT",
                        value: `BEGIN; SET LOCAL request.jwt.claims = :'claims'; DO 'BEGIN PERFORM data_proxy.pre_request(); END;'; SELECT ${SCHEMA}.snapshot(); COMMIT;`,
                    },
                ],
            },
        );
    }
}

/**
 * Verifies the change feed: only read_ducklake reads it, and it returns only the changes of the units of the token.
 * @param {Kubernetes} k8s
 */
function changeFeed(k8s) {
    const start = snapshotValue(userToken());
    waitForJob(k8s, mutateSnapshotFixture(k8s, SNAPSHOT_SOURCE, "C"));
    const run = startRun([SCHEMA], [SNAPSHOT_SOURCE]);
    if (run === null) throw new Error("The change-feed fixture sync did not start");
    if (waitForRun(run) !== "SUCCESS") throw new Error("The change-feed fixture sync failed");
    const token = clientToken("admin");
    const otherToken = clientToken("admin_other");
    const latest = Number(snapshotValue(token));
    const changeTypes = ["insert", "delete", "update_preimage", "update_postimage"];

    const feeds = [
        {table: SNAPSHOT_TABLE, columns: "unit_id", permitted: /** @param {Record<string, unknown>} row */ row => row.unit_id === "unit_1"},
        {
            table: FULL_TABLE,
            columns: "unit_id",
            permitted: /** @param {Record<string, unknown>} row */ (row) => row.unit_id === "unit_1",
        },
        {
            table: MULTI_RLS_TABLE,
            columns: "region_id,group_id",
            permitted: /** @param {Record<string, unknown>} row */ (row) =>
                row.region_id === "region_1" || row.group_id === "group_1",
        },
    ];

    for (const feed of feeds) {
        // The row columns are in the object `data`, so each one is read by a JSON path with its own name.
        const columns = feed.columns
            .split(",")
            .map((name) => `${name}:data->>${name}`)
            .join(",");
        const path = `/rpc/changes?table=${feed.table}&select=change_snapshot_id,change_type,${columns}&start=${start}`;
        const all = proxyGet(path, token);
        const rows = readRows(all);
        const bounded = proxyGet(`${path}&end=${latest}`, token);
        const refused = proxyGet(path, clientToken("api"));
        const other = proxyGet(path, otherToken);
        expect(`${feed.table} change feed answers 200`, all.status === 200);
        if (feed.table === SNAPSHOT_TABLE) expect("the changed snapshot fixture has change-feed rows", rows.length > 0);
        expect(`${feed.table} change feed returns only permitted units`, rows.every(feed.permitted));

        expect(
            `${feed.table} change feed names a known change type`,
            rows.every((row) => changeTypes.includes(String(row.change_type))),
        );

        expect(
            `${feed.table} change feed stays within the published snapshots`,
            rows.every((row) => Number(row.change_snapshot_id) <= latest),
        );

        expect(`${feed.table} change feed with an end snapshot answers 200`, bounded.status === 200);

        expect(
            `${feed.table} change feed ends at the latest snapshot by default`,
            readRows(bounded).length === rows.length,
        );

        expect(`${feed.table} change feed is refused without read_ducklake`, refused.status === 403);
        expect(`${feed.table} change feed is refused to a console client without read_ducklake`, other.status === 403);
    }
}

/** Verify removed RPCs and native aggregate selects through both request paths. */
function genericFunctions() {
    for (const client of ["admin", "api", "policy"]) {
        const token = clientToken(client);
        for (const route of [
            `/rpc/agg?table=${FULL_TABLE}`,
            `/rpc/hll?table=${FULL_TABLE}&column=unit_id`,
            `/rpc/${FULL_TABLE}_fn`,
        ]) {
            expect(`${client}: ${route} is absent in PostgREST`, directPostgrest(route, token).status === 404);
            expect(`${client}: ${route} is absent through the proxy`, proxyGet(route, token).status === 404);
        }
    }

    const token = clientToken("admin");
    const query = `/${FULL_TABLE}?select=unit_id,n:count()&order=unit_id`;
    const direct = directPostgrest(query, token);
    const counted = proxyGet(query, token);
    expect("native aggregates answer 200 directly", direct.status === 200);
    expect("native aggregates answer 200 through the proxy", counted.status === 200);
    expect("native aggregates return groups", readRows(direct).length > 0);
    expect(
        "proxy aggregates equal direct PostgREST aggregates",
        JSON.stringify(readRows(counted)) === JSON.stringify(readRows(direct)),
    );
}

/**
 * Verifies that the change feed refuses a table that is not served, and the old function of a table is gone.
 */
function changeFeedRefusals() {
    const token = clientToken("admin");

    expect(
        "the change feed refuses a table that is not served",
        proxyGet(`/rpc/changes?table=nothing_here&start=0`, token).status === 403,
    );
    expect(
        "the change feed of a table name that holds SQL is refused",
        proxyGet(`/rpc/changes?table=${encodeURIComponent("x'; DROP TABLE y;--")}&start=0`, token).status === 403,
    );
    expect(
        "the functions with the old dl_ names are gone",
        ["dl_chg?table=nothing_here&start=0", "dl_table_files?table=nothing_here", "dl_latest_snapshot"].every(
            (path) => proxyGet(`/rpc/${path}`, token).status === 404,
        ),
    );
    expect(
        "the function of one table, which the generic function replaced, is gone",
        proxyGet(`/rpc/${FULL_TABLE}_dl_chg?start=0`, token).status === 404,
    );
    expect(
        "the aggregate function of one table, which the generic function replaced, is gone",
        proxyGet(`/rpc/${FULL_TABLE}_agg`, token).status === 404,
    );
}

/**
 * Verifies PostgREST serves data from the catalog of the instance that it reaches.
 * @param {string} token
 */
function readerMount(token) {
    const response = directPostgrest(`/${FULL_TABLE}?limit=1`, token);
    expect("PostgREST answers 200 from the instance-local DuckLake catalog", response.status === 200);
    expect("PostgREST serves rows from the instance-local DuckLake catalog", readRows(response).length > 0);
}

/**
 * Verifies a table without fallbacks reports DuckLake as its only source.
 * @param {string} token
 * @param {Kubernetes} k8s
 */
export function source(token, k8s) {
    clearProxyCache(k8s);
    const response = proxyGet(`/${FULL_TABLE}?select=id&limit=1`, token);
    expect("a table without fallbacks answers 200", response.status === 200);
    expect("a table without fallbacks is served from DuckLake only", sourceHeader(response) === "ducklake");
}

/** @type {Step[]} */
export const steps = [
    { scenario: "ducklake", name: "publication", stage: 110, run: () => publication(userToken()) },
    { scenario: "ducklake", name: "changeFeed", stage: 120, run: ({ k8s }) => changeFeed(k8s) },
    { scenario: "ducklake", name: "genericFunctions", stage: 125, run: () => genericFunctions() },
    { scenario: "ducklake", name: "changeFeedRefusals", stage: 126, run: () => changeFeedRefusals() },
    { scenario: "ducklake", name: "catalogSync", stage: 130, run: ({ k8s }) => catalogSync(k8s) },
    {
        scenario: "ducklake",
        name: "instanceCatalogs",
        stage: 140,
        run: ({ k8s }) => instanceCatalogs(k8s, userToken()),
    },
    { scenario: "ducklake", name: "readerMount", stage: 180, run: () => readerMount(userToken()) },
    { scenario: "ducklake", name: "source", stage: 190, run: ({ k8s }) => source(userToken(), k8s) },
];
