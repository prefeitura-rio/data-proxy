/* global __ENV */
/** @import { Kubernetes } from 'k6/x/kubernetes' */
import {
  checkSql,
  cronJobPodSpec,
  firstContainer,
  MAINTENANCE_CRONJOB,
  rcloneStore,
  runCommandJob,
  runCronJob,
  runSqlJob,
  SCHEMA,
  waitForJob,
} from "../lib/index.js";

const BACKUP_CRONJOB = __ENV.BACKUP_CRONJOB || "data-proxy-backup";
const BACKUP_OBJECTS =
  "access.audit.dump access.policies.dump config.audit.dump config.projects.dump config.rls.dump config.schemas.dump config.tables.dump signer.keys.dump ";
const STALE_TABLE = `${SCHEMA}.e2e_stale_table`;
const USER_VIEW = `${SCHEMA}.e2e_user_view`;

/**
 * Verifies the deployed backup CronJob uploads its dumps and prunes the access log.
 * @param {Kubernetes} k8s
 */
export function backup(k8s) {
  const podSpec = cronJobPodSpec(k8s, BACKUP_CRONJOB);
  const image = firstContainer(podSpec).image;
  const base = 'base="store:$S3_BUCKET/$BACKUP_PREFIX"';

  runSqlJob(
    k8s,
    "create-stale-log",
    `INSERT INTO access.audit (subject, scope, unit_type, unit_id, action, changed_at) VALUES ('e2e_stale', 'default.test', 'unit', 'unit_9', 'delete', now() - interval '365 days')`,
  );

  runCommandJob(
    k8s,
    "reset-backup-folder",
    `${rcloneStore()}; ${base}; rclone purge "$base" || true`,
    {
      podSpec,
      image,
    },
  );

  waitForJob(k8s, runCronJob(k8s, BACKUP_CRONJOB));

  runCommandJob(
    k8s,
    "check-backup-objects",
    [
      "set -e",
      rcloneStore(),
      base,
      'latest="$(rclone lsf "$base" --dirs-only | sort | tail -n 1)"',
      `test "$(rclone lsf "$base/$latest" | sort | tr '\\n' ' ')" = "${BACKUP_OBJECTS}"`,
      'mkdir -p /tmp/check && rclone copy "$base/$latest" /tmp/check',
      'for dump in /tmp/check/*.dump; do test -s "$dump" && pg_restore --list "$dump" > /dev/null; done',
    ].join("\n"),
    { podSpec, image },
  );

  checkSql(
    k8s,
    "check-pruned-log",
    "SELECT count(*) FROM access.audit WHERE subject = 'e2e_stale'",
    "0",
  );
}

const RESTORE_SCHEMA = "restore_check";

/**
 * The shell that restores one access dump of the latest backup into a scratch table.
 * @param {string} source
 * @param {string} table
 * @returns {string}
 */
const RESTORE_DUMPS = (source, table) =>
  `pg_restore --data-only -f - /tmp/restore/${source}.dump | sed 's/^COPY access\\.[a-z_]* /COPY ${RESTORE_SCHEMA}.${table} /' | psql "$PG_DATABASE_URL" -v ON_ERROR_STOP=1 -q`;

/**
 * The text of a query result in the source and in the scratch schema, so that a Job can compare them.
 * @param {string} relation
 * @returns {string}
 */
const ROWS_DIGEST = (relation) =>
  `psql "$PG_DATABASE_URL" -tAc "SELECT count(*) || ':' || coalesce(md5(string_agg(t::text, '|' ORDER BY t::text)), '') FROM ${relation} t"`;

/**
 * Verifies that the latest backup restores: the dumps go into a scratch schema, the policy rows equal the live rows,
 * and the log rows that the backup pruned from the live table are back in the restored copy.
 * @param {Kubernetes} k8s
 */
export function restore(k8s) {
  const podSpec = cronJobPodSpec(k8s, BACKUP_CRONJOB);
  const image = firstContainer(podSpec).image;
  const base = 'base="store:$S3_BUCKET/$BACKUP_PREFIX"';
  const drop = `DROP SCHEMA IF EXISTS ${RESTORE_SCHEMA} CASCADE`;

  try {
    runSqlJob(
      k8s,
      "prepare-restore",
      `${drop}; CREATE SCHEMA ${RESTORE_SCHEMA}; CREATE TABLE ${RESTORE_SCHEMA}.policy (LIKE access.policies INCLUDING DEFAULTS); CREATE TABLE ${RESTORE_SCHEMA}.log (LIKE access.audit INCLUDING DEFAULTS)`,
    );

    runCommandJob(
      k8s,
      "restore-latest-backup",
      [
        "set -e",
        rcloneStore(),
        base,
        'latest="$(rclone lsf "$base" --dirs-only | sort | tail -n 1)"',
        'mkdir -p /tmp/restore && rclone copy "$base/$latest" /tmp/restore',
        RESTORE_DUMPS("access.policies", "policy"),
        RESTORE_DUMPS("access.audit", "log"),
      ].join("\n"),
      { podSpec, image },
    );

    runCommandJob(
      k8s,
      "check-restored-policy",
      `test "$(${ROWS_DIGEST("access.policies")})" = "$(${ROWS_DIGEST(`${RESTORE_SCHEMA}.policy`)})"`,
    );

    checkSql(
      k8s,
      "check-restored-log",
      `SELECT count(*) FROM ${RESTORE_SCHEMA}.log WHERE subject = 'e2e_stale'`,
      "1",
    );
  } finally {
    runSqlJob(k8s, "drop-restore-schema", drop);
  }
}

/**
 * Verifies the deployed maintenance CronJob drops a view that left the sync config.
 * @param {Kubernetes} k8s
 */
export function maintenance(k8s) {
  runSqlJob(
    k8s,
    "create-stale-managed-table",
    `
        DROP FOREIGN TABLE IF EXISTS ${STALE_TABLE};
        CREATE OR REPLACE VIEW ${USER_VIEW} AS SELECT 1 AS id;
        DO $cleanup$ DECLARE options text; BEGIN
          SELECT string_agg(format('%I %L',split_part(o,'=',1),substr(o,strpos(o,'=')+1)),', ')
          INTO options FROM pg_foreign_table f, unnest(f.ftoptions) o
          WHERE f.ftrelid='${SCHEMA}.full_table'::regclass;
          EXECUTE format('CREATE FOREIGN TABLE ${STALE_TABLE} (id text) SERVER data_proxy OPTIONS (%s)',options);
        END $cleanup$;
    `,
  );
  try {
    waitForJob(k8s, runCronJob(k8s, MAINTENANCE_CRONJOB));
    runCommandJob(
      k8s,
      "check-stale-managed-table",
      `test "$(psql "$PG_DATABASE_URL" -tAc "SELECT to_regclass('${STALE_TABLE}') IS NULL AND to_regclass('${USER_VIEW}') IS NOT NULL")" = t`,
    );
  } finally {
    runSqlJob(
      k8s,
      "drop-maintenance-fixtures",
      `DROP FOREIGN TABLE IF EXISTS ${STALE_TABLE}; DROP VIEW IF EXISTS ${USER_VIEW}`,
    );
  }
}

/** @type {Step[]} */
export const steps = [
  { scenario: "jobs", name: "restore", stage: 175, run: ({ k8s }) => restore(k8s) },
  { scenario: "jobs", name: "maintenance", stage: 160, run: ({ k8s }) => maintenance(k8s) },
  { scenario: "jobs", name: "backup", stage: 170, run: ({ k8s }) => backup(k8s) },
];
