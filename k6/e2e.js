/* global __ENV */
/**
 * The end-to-end suite of the data proxy. It syncs the fixture, then runs the journeys of `scenarios/` against the
 * deployed release, one virtual user and one iteration.
 *
 * Scenarios: setup, onboarding, serving, access, source_change, failure, operations, lifecycle, cachestore, cleanup,
 * failover, jobs, metrics, standby and topology. Each step has a stage number, and the steps run in that order because
 * they change shared state: the snapshot, the sync pods, the partition manifests and the access policy.
 *
 * Settings, as environment variables:
 * - `E2E_SCENARIOS`: a comma-separated list of scenarios to run. An empty list runs every scenario.
 * - `MAX_DURATION`: the limit of the whole run. The default is 10 minutes.
 *
 * Log events: `run_started`, `check_failed`, `journey_failed`, `run_failed_checks` and `run_done`, plus the step events
 * of `lib/log.js`.
 *
 * Gate: every check passes (`checks: rate==1`). A step that throws fails a check named after the step, and the run goes on.
 */

import { Kubernetes } from "k6/x/kubernetes";
import {
  failedChecks,
  importFixture,
  info,
  inStep,
  scenario,
  SCHEMA,
  seedAccessPolicy,
  SYNC_TIMEOUT_SECONDS,
  userToken,
  warn,
  waitForAccessPolicyReplication,
  waitForSync,
} from "./lib/index.js";
import { resetSnapshot, query } from "./lib/emulator.js";
import { synchronize } from "./lib/journey.js";
import { contract } from "./scenarios/fixture.js";
import { STEPS } from "./scenarios/index.js";
import { postgrestState } from "./scenarios/topology.js";

const MAX_DURATION = __ENV.MAX_DURATION || "10m";

/**
 * Parses `E2E_SCENARIOS`, a comma-separated list. An empty list selects every scenario. A scenario that only throws,
 * like jobs, never calls scenario(), so the steps name it too.
 * @param {string} list
 * @returns {ReadonlySet<string>}
 */
function selectedScenarios(list) {
  const known = [...new Set(STEPS.map((step) => step.scenario))];

  const names = list
    .split(",")
    .map((name) => name.trim())
    .filter((name) => name !== "");

  const unknown = names.filter((name) => !known.includes(name));

  if (unknown.length > 0) {
    throw new Error(`unknown E2E_SCENARIOS: ${unknown.join(", ")}. Known: ${known.join(", ")}`);
  }

  return new Set(names.length === 0 ? known : names);
}

const SELECTED = selectedScenarios(__ENV.E2E_SCENARIOS ?? "");

export const options = {
  scenarios: {
    e2e: {
      executor: "shared-iterations",
      vus: 1,
      iterations: 1,
      maxDuration: MAX_DURATION,
    },
  },
  thresholds: {
    checks: ["rate==1"],
  },
  setupTimeout: "15m",
};

/**
 * Triggers a sync and waits for the sync Job to complete.
 */
export function setup() {
  importFixture();
  const k8s = new Kubernetes();
  const baseline = postgrestState(k8s);
  query("SELECT 1 AS ready");
  synchronize([], SCHEMA);
  return baseline;
}

/**
 * Runs the steps of the selected scenarios against the synced fixture, in the order of their stage.
 *
 * The order is fixed: the scenarios change shared state (the snapshot, the
 * sync pods, the partition manifests, the access policy), and a later step
 * relies on what an earlier step left.
 * @param {Kubernetes} k8s
 * @param {string} postgrestBaseline
 */
function verifyEndToEnd(k8s, postgrestBaseline) {
  contract();
  seedAccessPolicy();
  const completed = waitForSync(SYNC_TIMEOUT_SECONDS);

  scenario("setup").checks({
    "the sync service completed before the deadline": () => completed,
  });

  if (completed) waitForAccessPolicyReplication(userToken());

  for (const step of STEPS) {
    if (!SELECTED.has(step.scenario) || !(completed || step.needsData === false)) continue;

    try {
      inStep(step.scenario, step.name, () => step.run({ k8s, postgrestBaseline }));
    } catch (error) {
      warn("journey_failed", {
        journey: step.scenario,
        step: step.name,
        error: String(error),
      });
      scenario("setup").checks({
        [`the step ${step.scenario}/${step.name} ends without an exception`]: () => false,
      });
    }
  }
}

/**
 * Restores the snapshot fixture to version A and cleans the local state after the scenario.
 */
export function teardown() {
  resetSnapshot();
}

/** @param {string} postgrestBaseline */
export default function (postgrestBaseline) {
  const k8s = new Kubernetes();
  info("run_started", { scenarios: SELECTED.size, steps: STEPS.length });

  try {
    verifyEndToEnd(k8s, postgrestBaseline);
  } catch (error) {
    scenario("setup").checks({ "the suite ends without an exception": () => false });
    throw error;
  } finally {
    const failed = failedChecks();

    if (failed.length > 0)
      warn("run_failed_checks", { count: failed.length, checks: failed.join(" | ") });
    else info("run_done", { failed: 0 });
  }
}
