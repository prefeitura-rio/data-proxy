import * as onboarding from "./onboarding.js";
import * as serving from "./serving.js";
import * as access from "./access.js";
import * as sourceChange from "./source_change.js";
import * as failure from "./failure.js";
import * as operations from "./operations.js";
import * as lifecycle from "./lifecycle.js";
import * as cachestore from "./cachestore.js";
import * as proxy from "./proxy.js";
import * as cleanup from "./cleanup.js";
import * as failover from "./failover.js";
import * as jobs from "./jobs.js";
import * as metrics from "./metrics.js";
import * as standby from "./standby.js";
import * as topology from "./topology.js";

export const STEPS = [
  ...onboarding.steps,
  ...serving.steps,
  ...access.steps,
  ...sourceChange.steps,
  ...failure.steps,
  ...operations.steps,
  ...lifecycle.steps,
  ...cachestore.steps,
  ...proxy.steps,
  ...cleanup.steps,
  ...failover.steps,
  ...jobs.steps,
  ...metrics.steps,
  ...standby.steps,
  ...topology.steps,
].toSorted((a, b) => a.stage - b.stage);
