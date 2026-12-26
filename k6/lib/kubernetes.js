/** @import { Kubernetes, KubernetesContainer, KubernetesPodSpec } from "k6/x/kubernetes" */
import { sleep } from "k6";
import { MAINTENANCE_CRONJOB, NAMESPACE, PG_IMAGE, SYNC_DEPLOYMENT } from "./env.js";
import { heartbeat, info, warn } from "./log.js";

/**
 * Returns the sync pod spec, used as a template for one-off Jobs.
 * @param {Kubernetes} k8s
 * @param {string} deploymentName
 * @returns {KubernetesPodSpec}
 */
function deploymentPodSpec(k8s, deploymentName) {
  const deployment = k8s.get("Deployment.apps", deploymentName, NAMESPACE);

  return deployment.spec.template.spec;
}

/**
 * @param {Kubernetes} k8s
 * @returns {KubernetesPodSpec}
 */
function workerPodSpec(k8s) {
  return deploymentPodSpec(k8s, SYNC_DEPLOYMENT);
}

/**
 * Returns the pod spec of a CronJob, used as a template for one-off Jobs.
 * @param {Kubernetes} k8s
 * @param {string} cronJobName
 * @returns {KubernetesPodSpec}
 */
export function cronJobPodSpec(k8s, cronJobName) {
  const cronJob = k8s.get("CronJob.batch", cronJobName, NAMESPACE);

  return cronJob.spec.jobTemplate.spec.template.spec;
}

/**
 * Creates one Job with the given spec and returns its name. Every Job of the suite is created here.
 * @param {Kubernetes} k8s
 * @param {string} name
 * @param {object} spec
 * @returns {string}
 */
function createJob(k8s, name, spec) {
  k8s.create({
    apiVersion: "batch/v1",
    kind: "Job",
    metadata: { name, namespace: NAMESPACE },
    spec: { backoffLimit: 0, ...spec },
  });

  return name;
}

/**
 * Returns the first container of a pod spec, which is the one that the Jobs of the suites reuse.
 * @param {KubernetesPodSpec} podSpec
 * @returns {KubernetesContainer}
 */
export function firstContainer(podSpec) {
  const container = podSpec.containers[0];
  if (container === undefined) throw new Error("The pod spec has no container");

  return container;
}

/**
 * Builds the Job spec that runs one container in the pod of a template.
 * @param {PodJob} job
 * @returns {object}
 */
function podJobSpec(job) {
  const first = firstContainer(job.podSpec);
  const base =
    job.image === undefined
      ? first
      : { volumeMounts: first.volumeMounts, securityContext: first.securityContext };

  return {
    ...(job.ttlSecondsAfterFinished === undefined
      ? {}
      : { ttlSecondsAfterFinished: job.ttlSecondsAfterFinished }),
    template: {
      spec: {
        ...job.podSpec,
        ...(job.serviceAccountName === undefined
          ? {}
          : { serviceAccountName: job.serviceAccountName }),
        restartPolicy: "Never",
        containers: [
          {
            ...base,
            name: job.container,
            ...(job.image === undefined ? {} : { image: job.image }),
            command: job.command,
            ...(job.args === undefined ? {} : { args: job.args }),
            env: [...(first.env || []), ...(job.env || [])],
          },
        ],
      },
    },
  };
}

/**
 * Waits for a Kubernetes Job to finish and returns how it ended.
 * @param {Kubernetes} k8s
 * @param {string} name
 * @returns {"succeeded" | "failed"}
 */
function jobResult(k8s, name) {
  const deadline = Date.now() + 900_000;
  const beat = heartbeat("job_waiting", { job: name });

  while (Date.now() < deadline) {
    beat();
    const job = k8s.get("Job.batch", name, NAMESPACE);
    if (job.status?.succeeded && job.status.succeeded > 0) return "succeeded";
    if (job.status?.failed && job.status.failed > 0) return "failed";
    sleep(1);
  }

  throw new Error(`Job ${name} timed out`);
}

/**
 * Waits for a Kubernetes Job to succeed and fails when it fails.
 * @param {Kubernetes} k8s
 * @param {string} name
 */
export function waitForJob(k8s, name) {
  const started = Date.now();
  info("job_started", { job: name });
  const result = jobResult(k8s, name);
  const seconds = Math.round((Date.now() - started) / 1000);

  if (result === "failed") {
    warn("job_failed", { job: name, seconds });
    throw new Error(`Job ${name} failed`);
  }

  info("job_done", { job: name, seconds });
}

/**
 * Starts one Job from a CronJob template, as `kubectl create job --from` does.
 * @param {Kubernetes} k8s
 * @param {string} cronJobName
 * @returns {string}
 */
export function runCronJob(k8s, cronJobName) {
  const cronJob = k8s.get("CronJob.batch", cronJobName, NAMESPACE);

  return createJob(k8s, `${cronJobName}-e2e-${Date.now()}`, cronJob.spec.jobTemplate.spec);
}

/**
 * Shell prefix that points rclone at an object store. The credentials come from `AWS_*` in the pod, and the
 * endpoint is a shell word: the backup pod has a full URL in `S3_ENDPOINT`, and the provision pod has a host.
 * @param {string} [endpoint='"$S3_ENDPOINT"']
 * @returns {string}
 */
export function rcloneStore(endpoint = '"$S3_ENDPOINT"') {
  return [
    "export RCLONE_CONFIG=/dev/null RCLONE_CONFIG_STORE_TYPE=s3 RCLONE_CONFIG_STORE_PROVIDER=Other",
    `RCLONE_CONFIG_STORE_ENDPOINT=${endpoint} RCLONE_CONFIG_STORE_ACCESS_KEY_ID="$AWS_ACCESS_KEY_ID"`,
    'RCLONE_CONFIG_STORE_SECRET_ACCESS_KEY="$AWS_SECRET_ACCESS_KEY" RCLONE_CONFIG_STORE_FORCE_PATH_STYLE=true',
    "RCLONE_CONFIG_STORE_REGION=auto RCLONE_CONFIG_STORE_NO_CHECK_BUCKET=true",
  ].join(" ");
}

/**
 * Runs one shell command from a short-lived Job and fails when it fails.
 * @param {Kubernetes} k8s
 * @param {string} label
 * @param {string} command
 * @param {CommandJobOptions} [options={}]
 */
export function runCommandJob(k8s, label, command, options = {}) {
  const name = label.replace(/_/g, "-").slice(0, 40);

  const spec = podJobSpec({
    container: name,
    command: ["/bin/sh"],
    args: ["-c", command],
    image: options.image ?? PG_IMAGE,
    env: options.env,
    serviceAccountName: options.serviceAccountName,
    podSpec: options.podSpec ?? workerPodSpec(k8s),
  });

  waitForJob(k8s, createJob(k8s, `e2e-${name}-${Date.now()}`, spec));
}

/**
 * Shell test that succeeds when one SQL query prints the expected value. The DSN is a shell word.
 * @param {string} query
 * @param {string} expected
 * @param {string} dsn
 * @returns {string}
 */
export function sqlEquals(query, expected, dsn) {
  return `test "$(psql ${dsn} -tAc ${JSON.stringify(query)})" = ${JSON.stringify(expected)}`;
}

/**
 * Fails the run unless one SQL query prints the expected value.
 * @param {Kubernetes} k8s
 * @param {string} label
 * @param {string} query
 * @param {string} expected
 * @param {Database} [databaseVariable="PG_DATABASE_URL"]
 */
export function checkSql(k8s, label, query, expected, databaseVariable = "PG_DATABASE_URL") {
  runCommandJob(k8s, label, sqlEquals(query, expected, `"$${databaseVariable}"`));
}

/**
 * Runs one SQL statement in a database from a short-lived Job.
 * @param {Kubernetes} k8s
 * @param {string} label
 * @param {string} statement
 * @param {Database} [databaseVariable="PG_DATABASE_URL"]
 */
export function runSqlJob(k8s, label, statement, databaseVariable = "PG_DATABASE_URL") {
  runCommandJob(k8s, label, `psql "$${databaseVariable}" -v ON_ERROR_STOP=1 -c "$SQL_STATEMENT"`, {
    // Kubernetes expands dollars in env values before the shell receives them.
    env: [{ name: "SQL_STATEMENT", value: statement.replace(/\$/g, () => "$$") }],
  });
}

/**
 * The pod spec options of a Job that runs `kubectl` in the namespace with the service account of the e2e runner.
 * @param {Kubernetes} k8s
 * @returns {CommandJobOptions}
 */
function kubectlOptions(k8s) {
  return {
    image: firstContainer(cronJobPodSpec(k8s, MAINTENANCE_CRONJOB)).image,
    serviceAccountName: "manifests-k6-e2e",
  };
}

/**
 * Runs one `kubectl` command in the namespace from a short-lived Job and fails when it fails.
 * @param {Kubernetes} k8s
 * @param {string} label
 * @param {string} command The arguments of `kubectl`, as one shell string.
 */
export function kubectl(k8s, label, command) {
  runCommandJob(k8s, label, `kubectl ${command} -n ${NAMESPACE}`, kubectlOptions(k8s));
}

/**
 * Force-deletes one pod with a Job, so that its controller has to start a new one.
 * @param {Kubernetes} k8s
 * @param {string} name
 */
export function killPod(k8s, name) {
  runCommandJob(
    k8s,
    `kill-${name}`,
    `kubectl delete pod "${name}" -n ${NAMESPACE} --grace-period=0 --force`,
    kubectlOptions(k8s),
  );
}

/**
 * Reports whether the recent log of the pods with a label contains a text, read by a Job.
 * @param {Kubernetes} k8s
 * @param {string} label
 * @param {string} selector
 * @param {string} text
 * @returns {boolean}
 */
export function logHas(k8s, label, selector, text) {
  try {
    runCommandJob(
      k8s,
      label,
      `test "$(kubectl logs -n ${NAMESPACE} -l ${selector} --all-containers --since=10m --tail=500 | grep -c ${JSON.stringify(text)})" -gt 0`,
      kubectlOptions(k8s),
    );

    return true;
  } catch {
    return false;
  }
}
