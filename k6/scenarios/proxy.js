/** @import { Kubernetes } from 'k6/x/kubernetes' */
import http from "k6/http";
import { sleep } from "k6";
import {
  authHeaders,
  cacheHeader,
  consoleCall,
  DATA_URL,
  FULL_SOURCE,
  FULL_TABLE,
  kubectl,
  logHas,
  NAMESPACE,
  PG_IMAGE,
  proxyGet,
  readHeader,
  readRows,
  runCommandJob,
  scenario,
  userToken,
  waitUntil,
} from "../lib/index.js";

const { expect, requirePrecondition } = scenario("proxy");

const PROXY = "data-proxy-proxy";
const POSTGREST_SCALER = "data-proxy-postgrest";
const POSTGREST_SELECTOR = "app.kubernetes.io/component=postgrest";
const PROXY_SELECTOR = "app.kubernetes.io/component=proxy";
const PARALLEL = 20;
const ROLLOUT_TIMEOUT = "240s";
const READY_TIMEOUT_SECONDS = 240;
const RETRY_DELAY_MILLISECONDS = 1500;
const BODY_BYTES = 100_000;
const LONG_TTL = 300;
const DEFAULT_TTL_SECONDS = 5;

let uniqueReads = 0;

/**
 * A read that no cache holds: the limit is new in every run and every call.
 * @returns {string}
 */
function newPath() {
  uniqueReads += 1;

  return `/${FULL_TABLE}?select=id&limit=${100_000 + (Date.now() % 800_000) + uniqueReads}`;
}

/**
 * Counts the pods of the proxy that are ready.
 * @param {Kubernetes} k8s
 * @returns {number}
 */
function proxyPods(k8s) {
  return k8s
    .list("Pod", NAMESPACE)
    .filter(
      (pod) =>
        pod.metadata.labels?.["app.kubernetes.io/component"] === "proxy" &&
        pod.status?.conditions?.some((c) => c.type === "Ready" && c.status === "True"),
    ).length;
}

/**
 * Counts the pods of PostgREST.
 * @param {Kubernetes} k8s
 * @returns {number}
 */
function postgrestPods(k8s) {
  return k8s
    .list("Pod", NAMESPACE)
    .filter((pod) => pod.metadata.labels?.["app.kubernetes.io/component"] === "postgrest").length;
}

/**
 * Parallel reads of one path through the gateway.
 * @param {string} path
 * @param {number} count
 * @param {Record<string, string>} [extra]
 * @returns {import('k6/http').Response[]}
 */
function parallelReads(path, count, extra = {}) {
  const headers = { ...authHeaders(userToken()), ...extra };
  const url = `${DATA_URL}${path}`;

  return http.batch(Array.from({ length: count }, () => ["GET", url, null, { headers }]));
}

/**
 * Verifies that parallel requests for one new key send few calls to PostgREST: one for each proxy pod, not one
 * for each request.
 * @param {Kubernetes} k8s
 */
function singleFlight(k8s) {
  const pods = proxyPods(k8s);
  const responses = parallelReads(newPath(), PARALLEL);
  const misses = responses.filter((response) => cacheHeader(response) === "MISS").length;

  expect(
    "every parallel read of a new key succeeds",
    responses.every((response) => response.status === 200),
  );

  expect("at least one parallel read goes to PostgREST", misses >= 1);

  expect(
    `the parallel reads of one key share the call of each proxy pod (${misses} of ${PARALLEL} reached PostgREST, ${pods} pods)`,
    misses <= pods,
  );
}

/**
 * Verifies that the proxy compresses a JSON answer when the client accepts it, and only then.
 */
function gzip() {
  const path = `/${FULL_TABLE}?select=id,unit_id&limit=200`;
  const token = userToken();
  proxyGet(path, token);

  const plain = proxyGet(path, token, { "Accept-Encoding": "identity" });
  const compressed = proxyGet(path, token, { "Accept-Encoding": "gzip" });

  expect(
    "the proxy compresses an answer for a client that accepts gzip",
    readHeader(compressed, "Content-Encoding") === "gzip",
  );

  expect(
    "the proxy leaves an answer plain for a client that sends identity",
    plain.status === 200 && readHeader(plain, "Content-Encoding") === "",
  );

  expect("the compressed answer has the same rows", compressed.body === plain.body);
}

/**
 * Verifies that nginx buffers a large request body in a file and the proxy still forwards the request.
 * @param {Kubernetes} k8s
 */
function bodyBuffering(k8s) {
  const body = JSON.stringify({ filler: "x".repeat(BODY_BYTES) });

  const response = http.post(`${DATA_URL}/rpc/snapshot`, body, {
    headers: { ...authHeaders(userToken()), "Content-Type": "application/json" },
  });

  expect("a large request body is not rejected by the proxy", response.status !== 413);
  expect("a large request body reaches PostgREST", response.status >= 200 && response.status < 500);

  expect(
    "nginx logs the temporary file of the large body",
    logHas(
      k8s,
      "check-body-buffer",
      PROXY_SELECTOR,
      "a client request body is buffered to a temporary file",
    ),
  );
}

/**
 * Reads the value of the limit of the proxy from its Deployment.
 * @param {Kubernetes} k8s
 * @returns {string}
 */
function inflightLimit(k8s) {
  const deployment = k8s.get("Deployment.apps", PROXY, NAMESPACE);
  const env = deployment.spec.template.spec.containers[0]?.env ?? [];

  return env.find((item) => item.name === "PROXY_MAX_INFLIGHT")?.value ?? "32";
}

/**
 * Sets the limit of the proxy and waits for the new pods.
 * @param {Kubernetes} k8s
 * @param {string} label
 * @param {string} value
 */
function setInflightLimit(k8s, label, value) {
  kubectl(k8s, `${label}-set`, `set env deployment/${PROXY} PROXY_MAX_INFLIGHT=${value}`);
  kubectl(k8s, `${label}-wait`, `rollout status deployment/${PROXY} --timeout=${ROLLOUT_TIMEOUT}`);
}

/**
 * Stops PostgREST, runs the body and starts PostgREST again.
 * @param {Kubernetes} k8s
 * @param {() => void} body
 */
function withoutPostgrest(k8s, body) {
  kubectl(
    k8s,
    "postgrest-pause",
    `annotate scaledobject ${POSTGREST_SCALER} autoscaling.keda.sh/paused-replicas=0 --overwrite`,
  );

  try {
    requirePrecondition(
      "PostgREST stops",
      waitUntil(READY_TIMEOUT_SECONDS, () => postgrestPods(k8s) === 0, "PostgREST to stop"),
      {},
    );
    body();
  } finally {
    kubectl(
      k8s,
      "postgrest-resume",
      `annotate scaledobject ${POSTGREST_SCALER} autoscaling.keda.sh/paused-replicas-`,
    );
    kubectl(
      k8s,
      "postgrest-wait",
      `wait pod -l ${POSTGREST_SELECTOR} --for=condition=Ready --timeout=${ROLLOUT_TIMEOUT}`,
    );
  }
}

/**
 * Verifies that the proxy answers 503 with Retry-After when too many requests wait for PostgREST, and serves again
 * after the limit returns. While PostgREST is down, a read waits for its retries, so it holds its slot.
 * @param {Kubernetes} k8s
 */
function overload(k8s) {
  const limit = inflightLimit(k8s);
  /** @type {import('k6/http').Response[]} */
  let answers = [];

  try {
    setInflightLimit(k8s, "limit-low", "1");
    withoutPostgrest(k8s, () => {
      answers = parallelReads(newPath(), 6);
    });
  } finally {
    setInflightLimit(k8s, "limit-restore", limit);
  }

  const rejected = answers.filter((response) => String(response.body).includes("Proxy overloaded"));

  requirePrecondition("the limit of one request rejects a parallel read", rejected.length > 0, {
    statuses: answers.map((response) => response.status),
  });

  expect(
    "the overload answer is a 503",
    rejected.every((response) => response.status === 503),
  );

  expect(
    "the overload answer carries Retry-After of one second",
    rejected.every((response) => readHeader(response, "Retry-After") === "1"),
  );

  expect(
    "the proxy serves a new read after the limit returns",
    waitUntil(
      60,
      () => proxyGet(newPath(), userToken()).status === 200,
      "the proxy to serve again",
    ),
  );
}

/**
 * Calls the reload endpoint of the admin port from a Job, and returns the HTTP status line of the answer.
 * @param {Kubernetes} k8s
 * @param {string} expected The text that the status line must contain.
 */
function reloadAnswers(k8s, expected) {
  runCommandJob(
    k8s,
    "proxy-reload",
    `wget -S -O /dev/null --post-data='' http://${PROXY}-admin:8081/reload 2>&1 | grep -q ${JSON.stringify(expected)}`,
    { image: PG_IMAGE },
  );
}

/**
 * Verifies the behavior of the proxy while PostgREST is down: a cached answer stays, a new read fails after the
 * retries, a write fails without a retry, and a failed reload keeps the last good settings.
 * @param {Kubernetes} k8s
 */
function postgrestOutage(k8s) {
  const cachedPath = `/${FULL_TABLE}?select=id&limit=3`;
  const token = userToken();
  const previous = readRows(consoleCall("GET", `/tables?name=eq.${FULL_SOURCE}`, "operator"))[0]
    ?.cache_ttl;

  consoleCall("PATCH", `/tables?name=eq.${FULL_SOURCE}`, "operator", { cache_ttl: LONG_TTL });

  try {
    requirePrecondition(
      "the proxy holds a cached answer for longer than the default lifetime",
      waitUntil(
        60,
        () => {
          proxyGet(cachedPath, token);
          sleep(DEFAULT_TTL_SECONDS + 1);

          return cacheHeader(proxyGet(cachedPath, token)) === "HIT";
        },
        "the proxy to take the new cache lifetime",
      ),
      {},
    );

    withoutPostgrestChecks(k8s, cachedPath, token);
  } finally {
    consoleCall("PATCH", `/tables?name=eq.${FULL_SOURCE}`, "operator", {
      cache_ttl: previous ?? null,
    });
  }
}

/**
 * The checks of the outage, with the cache already filled.
 * @param {Kubernetes} k8s
 * @param {string} cachedPath
 * @param {string} token
 */
function withoutPostgrestChecks(k8s, cachedPath, token) {
  withoutPostgrest(k8s, () => {
    const cached = proxyGet(cachedPath, token);

    expect(
      "the proxy serves a cached answer while PostgREST is down",
      cached.status === 200 && cacheHeader(cached) === "HIT",
    );

    const read = proxyGet(newPath(), token);

    expect("a new read fails while PostgREST is down", read.status >= 502 && read.status <= 504);

    expect(
      "the proxy sends a read again after the failure",
      read.timings.duration >= RETRY_DELAY_MILLISECONDS,
    );

    const write = http.post(`${DATA_URL}/rpc/snapshot`, "{}", {
      headers: { ...authHeaders(token), "Content-Type": "application/json" },
    });

    expect("a write fails while PostgREST is down", write.status >= 502 && write.status <= 504);

    expect("the proxy sends a write once", write.timings.duration < RETRY_DELAY_MILLISECONDS);

    reloadAnswers(k8s, "502");

    const after = proxyGet(cachedPath, token);

    expect(
      "the proxy keeps its settings after a failed reload",
      after.status === 200 && cacheHeader(after) === "HIT",
    );
  });

  expect(
    "the proxy reads from PostgREST again after the outage",
    waitUntil(60, () => proxyGet(newPath(), token).status === 200, "PostgREST to answer again"),
  );
}

/** @type {Step[]} */
export const steps = [
  { scenario: "proxy", name: "singleFlight", stage: 181, run: ({ k8s }) => singleFlight(k8s) },
  { scenario: "proxy", name: "gzip", stage: 182, run: () => gzip() },
  { scenario: "proxy", name: "bodyBuffering", stage: 183, run: ({ k8s }) => bodyBuffering(k8s) },
  { scenario: "proxy", name: "overload", stage: 184, run: ({ k8s }) => overload(k8s) },
  {
    scenario: "proxy",
    name: "postgrestOutage",
    stage: 185,
    run: ({ k8s }) => postgrestOutage(k8s),
  },
];
