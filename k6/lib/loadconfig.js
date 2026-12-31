/* global __ENV */
// The settings of a load run: the traffic shares, the profile that shapes the arrival rate, and the k6 thresholds. All
// of them come from `K6_*` environment variables. A value that is out of range stops the run before it sends traffic.

import { OIDC_NO_POLICY_CLIENT_ID, OIDC_USER_CLIENT_ID } from "./env.js";

export const K6_PROFILE = __ENV.K6_PROFILE || "smoke";
const THRESHOLD_MODE = __ENV.K6_THRESHOLD_MODE || "strict";
const DEFAULT_BOTTLENECK_SHARE = THRESHOLD_MODE === "capacity" ? 0.05 : 0.01;
const DEFAULT_PEAK_RATE = 25;
const DEFAULT_MAX_VUS_MULTIPLIER = THRESHOLD_MODE === "capacity" ? 6 : 3;
export const BOTTLENECK_SHARE = Number(
  __ENV.K6_BOTTLENECK_SHARE || String(DEFAULT_BOTTLENECK_SHARE),
);

export const CONSOLE_SHARE = Number(__ENV.K6_CONSOLE_SHARE || "0.05");
export const POLICY_SHARE = Number(__ENV.K6_POLICY_SHARE || "0.01");
const PEAK_RATE = Number(__ENV.K6_PEAK_RATE || String(DEFAULT_PEAK_RATE));
const MAX_VUS_MULTIPLIER = Number(
  __ENV.K6_MAX_VUS_MULTIPLIER || String(DEFAULT_MAX_VUS_MULTIPLIER),
);

if (
  !Number.isFinite(PEAK_RATE) ||
  PEAK_RATE <= 0 ||
  !Number.isFinite(BOTTLENECK_SHARE) ||
  BOTTLENECK_SHARE < 0 ||
  !Number.isFinite(CONSOLE_SHARE) ||
  CONSOLE_SHARE < 0 ||
  !Number.isFinite(POLICY_SHARE) ||
  POLICY_SHARE < 0 ||
  BOTTLENECK_SHARE + CONSOLE_SHARE + POLICY_SHARE >= 1 ||
  !Number.isInteger(MAX_VUS_MULTIPLIER) ||
  MAX_VUS_MULTIPLIER < 1
) {
  throw new Error("Invalid k6 load parameters");
}

if (THRESHOLD_MODE !== "strict" && THRESHOLD_MODE !== "capacity") {
  throw new Error("Invalid k6 threshold mode");
}

export const CLIENT_IDS = [OIDC_USER_CLIENT_ID, OIDC_NO_POLICY_CLIENT_ID, OIDC_USER_CLIENT_ID];
const PEAK_ITERATIONS = Math.round(PEAK_RATE);

/**
 * @param {number} fraction
 * @returns {number}
 */
function iterationsForPeak(fraction) {
  return Math.max(1, Math.round(PEAK_ITERATIONS * fraction));
}

/** @type {Profile} */
const LOAD_PROFILE = {
  executor: "ramping-arrival-rate",
  startRate: 0,
  timeUnit: "1s",
  preAllocatedVUs: PEAK_ITERATIONS,
  maxVUs: PEAK_ITERATIONS * MAX_VUS_MULTIPLIER,
  duration: "33m",
  stages: [
    { target: iterationsForPeak(0.25), duration: "120s" },
    { target: iterationsForPeak(0.5), duration: "300s" },
    { target: iterationsForPeak(0.75), duration: "300s" },
    { target: iterationsForPeak(1), duration: "300s" },
    { target: iterationsForPeak(1), duration: "900s" },
    { target: 0, duration: "60s" },
  ],
};

/** @type {Record<string, Profile>} */
const PROFILES = {
  smoke: {
    executor: "ramping-vus",
    stages: [
      { target: 1, duration: "10s" },
      { target: 1, duration: "20s" },
      { target: 0, duration: "10s" },
    ],
  },
  load: LOAD_PROFILE,
  load10: {
    ...LOAD_PROFILE,
    duration: "10m",
    stages: [
      { target: PEAK_ITERATIONS, duration: "1m" },
      { target: PEAK_ITERATIONS, duration: "8m" },
      { target: 0, duration: "1m" },
    ],
  },
};

const selected = PROFILES[K6_PROFILE];
if (selected === undefined) throw new Error(`Unknown K6_PROFILE: ${K6_PROFILE}`);

export const PROFILE = selected;

/** @type {Record<string, string[]>} */
const stackThresholds = {
  checks: ["rate==1"],
  load_request_failed: ["rate<0.01"],
  http_req_failed: ["rate<0.01"],
  cache_duration_ms: ["p(95)<50", "p(99)<100"],
  ducklake_duration_ms: ["p(95)<300", "p(99)<600"],
  console_duration_ms: ["p(95)<1000", "p(99)<2000"],
  policy_duration_ms: ["p(95)<500", "p(99)<1000"],
};

/** @type {Record<string, string[]>} */
const clientRiskThresholds = {
  ducklake_heavy_duration_ms: ["p(95)<2000", "p(99)<5000"],
  ducklake_selective_duration_ms: ["p(95)<2000", "p(99)<5000"],
};

const gateClientRisk = (__ENV.K6_GATE_CLIENT_RISK || "false") === "true";

/** @type {Record<string, string[]>} */
export const THRESHOLDS = gateClientRisk
  ? { ...stackThresholds, ...clientRiskThresholds }
  : { ...stackThresholds };
if (THRESHOLD_MODE === "capacity") {
  THRESHOLDS.checks = ["rate>0.95"];
  THRESHOLDS.load_request_failed = ["rate<0.05"];
  THRESHOLDS.http_req_failed = ["rate<0.05"];
}

/** The arrival-rate profiles drop no iteration, and a second scenario watches the autoscaling of the deployments. */
export const IS_ARRIVAL_RATE = PROFILE.executor !== "ramping-vus";

if (IS_ARRIVAL_RATE) {
  THRESHOLDS.dropped_iterations = ["count==0"];
}

if (IS_ARRIVAL_RATE && THRESHOLD_MODE === "capacity") {
  THRESHOLDS.autoscaling_events = ["count>0"];
}

/**
 * @returns {Record<string, unknown>}
 */
export function buildScenarios() {
  /** @type {Record<string, unknown>} */
  const built = {
    default: {
      executor: PROFILE.executor,
      stages: PROFILE.stages ?? [],
      ...(PROFILE.executor === "ramping-arrival-rate"
        ? {
            startRate: PROFILE.startRate,
            timeUnit: PROFILE.timeUnit,
            preAllocatedVUs: PROFILE.preAllocatedVUs,
            maxVUs: PROFILE.maxVUs,
          }
        : {}),
    },
  };

  if (IS_ARRIVAL_RATE) {
    built.scaling_observer = {
      executor: "constant-vus",
      vus: 1,
      duration: PROFILE.duration ?? "10m",
      exec: "observeScaling",
    };
  }

  return built;
}
