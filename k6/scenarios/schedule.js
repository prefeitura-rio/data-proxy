/** @import { Kubernetes } from 'k6/x/kubernetes' */
import {
    consoleCall,
    consoleRows,
    readRows,
    readRun,
    runSqlJob,
    scenario,
    STATE_DATABASE,
    waitForRun,
    waitUntil,
} from "../lib/index.js";

const { expect, requirePrecondition } = scenario("schedule");

/**
 * The DBOS scheduler reads the schedules every 30 seconds, so a firing can take a minute and a half.
 */
const FIRING_TIMEOUT_SECONDS = 180;
const RUN_TIMEOUT_SECONDS = 600;
const EVERY_MINUTE = "* * * * *";

/**
 * The runs that one schedule started, newest first.
 * @param {string} name
 * @returns {Record<string, unknown>[]}
 */
function scheduledRuns(name) {
    return readRows(consoleCall("GET", `/rpc/sync?schedule_name=eq.${name}&order=created_at.desc&limit=5`, "admin"));
}

/**
 * Verifies that the scheduler starts a sync run by itself. The scenario takes the schedule of one schema, sets its
 * cron to every minute, waits for the firing, and puts the cron back at once, so that no second run starts.
 * @param {Kubernetes} k8s
 */
function scheduledRun(k8s) {
    const schedule = readRows(consoleCall("GET", "/rpc/schedule?order=name&limit=1", "admin"))[0];
    requirePrecondition("a schema has a schedule", schedule !== undefined, {});
    requirePrecondition("the schedule is active", schedule.status === "ACTIVE", { status: schedule.status });

    const name = String(schedule.name);
    const cron = String(schedule.schedule);

    expect("the schedule is named after its schema", name === `sync-${String(schedule.schema)}`);

    const setCron = /** @param {string} value @param {string} label */ (value, label) =>
        runSqlJob(
            k8s,
            label,
            `UPDATE dbos.workflow_schedules SET schedule = '${value}' WHERE schedule_name = '${name}'`,
            STATE_DATABASE,
        );

    const known = new Set(scheduledRuns(name).map((run) => String(run.id)));
    const isNew = /** @param {Record<string, unknown>} run */ (run) => !known.has(String(run.id));

    /** @type {Record<string, unknown> | undefined} */
    let fired;
    setCron(EVERY_MINUTE, "speed-up-schedule");

    try {
        waitUntil(
            FIRING_TIMEOUT_SECONDS,
            () => {
                fired = scheduledRuns(name).find(isNew);

                return fired !== undefined;
            },
            "the scheduler to start a run",
        );
    } finally {
        setCron(cron, "restore-schedule");
    }

    expect("the scheduler starts a run after the cron changes", fired !== undefined);

    expect(
        "the cron of the schedule is back",
        waitUntil(30, () => readRows(consoleCall("GET", `/rpc/schedule?name=${name}`, "admin"))[0]?.schedule === cron),
    );

    if (fired === undefined) return;
    expect("the scheduled run carries the name of the schedule", readRun(String(fired.id))?.schedule_name === name);
    expect("the scheduled run ends with success", waitForRun(String(fired.id), RUN_TIMEOUT_SECONDS) === "SUCCESS");
    expect("the schedule is still listed for a console reader", consoleRows("/rpc/schedule", "console") > 0);
}

/** @type {Step[]} */
export const steps = [{ scenario: "schedule", name: "scheduledRun", stage: 360, run: ({ k8s }) => scheduledRun(k8s) }];
