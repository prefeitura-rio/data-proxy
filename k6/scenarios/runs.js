import { FULL_SOURCE, readRun, scenario, SCHEMA, startRun, waitForRun, waitUntil } from "../lib/index.js";

const { expect, requirePrecondition } = scenario("runs");

/**
 * The time that a run of one table needs: extraction, publication and the final checks.
 */
const RUN_TIMEOUT_SECONDS = 600;

/**
 * Verifies that an operator starts a run through the console and that the run completes.
 */
function startSync() {
    const runId = startRun([SCHEMA], [FULL_SOURCE]);
    requirePrecondition("an operator starts a run for a schema of its token", runId !== null, {});
    if (runId === null) return;

    expect(
        "the accepted sync becomes visible on the read replica",
        waitUntil(30, () => readRun(runId) !== undefined, "the new sync to reach the read replica"),
    );
    expect("the run is hidden from a token of another schema", readRun(runId, "admin_other") === undefined);

    expect("the run records the name of the token that started it", readRun(runId)?.started_by === "test_admin");
    expect("the run ends with success", waitForRun(runId, RUN_TIMEOUT_SECONDS) === "SUCCESS");
    expect("the run records its tasks", Number(readRun(runId)?.task_count) > 0);
    expect("no task of the run failed", Number(readRun(runId)?.failed_task_count) === 0);
}

/** @type {Step[]} */
export const steps = [{ scenario: "runs", name: "startSync", stage: 340, run: () => startSync() }];
