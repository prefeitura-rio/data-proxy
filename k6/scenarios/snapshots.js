/** @import { Kubernetes } from 'k6/x/kubernetes' */
import {
    cacheHeader,
    SCHEMA,
    startRun,
    waitForRun,
    mutateSnapshotFixture,
    postgrestDeploymentRevision,
    proxyGet,
    readRows,
    scenario,
    SNAPSHOT_SOURCE,
    SNAPSHOT_TABLE,
    snapshotValue,
    triggerSync,
    userToken,
    waitForJob,
} from "../lib/index.js";

const { expect, requirePrecondition } = scenario("snapshots");

/**
 * @param {Kubernetes} k8s
 */
function publication(k8s) {
    const token = userToken();
    const path = `/${SNAPSHOT_TABLE}?id=eq.snapshot-row&select=version`;
    const snapshotN = snapshotValue(token);
    const before = proxyGet(path, token);
    requirePrecondition("the snapshot fixture can be read", before.status === 200, {
        status: before.status,
    });

    requirePrecondition("snapshot fixture starts at version A", readRows(before)[0]?.version === "A", {
        status: before.status,
    });

    waitForJob(k8s, mutateSnapshotFixture(k8s, SNAPSHOT_SOURCE, "B"));
    const run = startRun([SCHEMA], [SNAPSHOT_SOURCE]);
    requirePrecondition("a targeted publication sync starts", run !== null, {});
    if (run !== null) requirePrecondition("the publication sync completes", waitForRun(run) === "SUCCESS", {});
    const snapshotN1 = snapshotValue(token);
    const latest = proxyGet(path, token);
    expect("the snapshot fixture publication creates a new snapshot", snapshotN1 !== snapshotN);

    expect("the latest snapshot returns version B", readRows(latest)[0]?.version === "B");

    expect("publication clears the current-data cache", cacheHeader(latest) === "MISS");
}

/**
 * @param {Kubernetes} k8s
 */
function noChangeRun(k8s) {
    const snapshotBefore = snapshotValue(userToken());
    const revisionBefore = postgrestDeploymentRevision(k8s);
    const job = triggerSync(k8s);
    waitForJob(k8s, job);
    const snapshotAfter = snapshotValue(userToken());
    const revisionAfter = postgrestDeploymentRevision(k8s);
    expect("an unchanged sync preserves the snapshot", snapshotAfter === snapshotBefore);
    expect("an unchanged sync does not restart PostgREST", revisionAfter === revisionBefore);
}

/** @type {Step[]} */
export const steps = [
    { scenario: "snapshots", name: "publication", stage: 20, run: ({ k8s }) => publication(k8s) },
    { scenario: "snapshots", name: "noChangeRun", stage: 30, run: ({ k8s }) => noChangeRun(k8s) },
];
