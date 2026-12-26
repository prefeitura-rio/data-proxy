-- +goose Up
-- Document database objects for catalog inspection and API descriptions.
COMMENT ON SCHEMA access IS
'Access policy and its audit log
Holds the grants that say which units a subject may read, and the log of each change.';

COMMENT ON SCHEMA console IS
'Console API
Views and functions that the console and PostgREST expose. Each one checks the token with rbac.can() and rbac.mine().';

COMMENT ON SCHEMA data_proxy IS
'Serving state and private helpers
Holds the sync state, the serving metadata, the PostgREST pre-request hook and the SECURITY DEFINER helpers that the console and config schemas call.';

COMMENT ON SCHEMA rbac IS
'Permission checks of the request roles
Loads the rules of rbac.toml from the token claims and answers rbac.can() and rbac.mine().';

COMMENT ON TABLE config.audit IS
'Audit trail of configuration changes
Rows cannot be updated, deleted or truncated.';

COMMENT ON TABLE config.projects IS
'Projects of the sync configuration';

COMMENT ON TABLE config.rls IS
'Row rules of the sync configuration
Each row is one condition of a rule. Rows of one rule share a group number that only the database reads.';

COMMENT ON TABLE config.schemas IS
'Schemas of the sync configuration
Each row names a source schema, its project and its claim.';

COMMENT ON TABLE config.tables IS
'Tables of the sync configuration
Each row names a source table of a schema and its cache and sync settings.';

COMMENT ON TABLE data_proxy.errors IS
'Errors that the sync recorded
The console reads them through console.errors.';

COMMENT ON TABLE data_proxy.meta IS
'Serving facts of each served table
The generic functions read this row when they run. No role other than the owner reads it.';

COMMENT ON TABLE data_proxy.scope IS
'Schemas and tables that each workflow covers
data_proxy.sees() reads it to decide whether a token sees a workflow.';

COMMENT ON TABLE data_proxy.state IS
'Sync state of each table
Holds the signature and the partitions of the last publication.';

COMMENT ON TABLE rbac.revision IS
'Revision counter of the rules and grants
A change of the rules or of the access policy increments it, so caches know when to reload.';

COMMENT ON VIEW config.catalog IS
'Scoped catalog of projects, schemas and tables
Row policies of the base tables control which entries a caller sees.';

COMMENT ON VIEW console.errors IS
'Sync errors in the reach of the caller';

COMMENT ON VIEW console.health IS
'Serving health within the caller scope
Serving health of each schema in the reach of the caller Counts the foreign tables that exist in each schema.';

COMMENT ON VIEW console.logs IS
'Log lines of the workflows that the caller may see';

COMMENT ON VIEW console.overview IS
'Latest run and recent runs of each schema';

COMMENT ON VIEW console.queues IS
'Workflow queues with their waiting, running and delayed counts
Needs the permission read_sync.';

COMMENT ON VIEW console.runs IS
'Sync runs in the reach of the caller';

COMMENT ON VIEW console.schedules IS
'Sync schedules in the reach of the caller';

COMMENT ON VIEW console.steps IS
'Steps of the workflows that the caller may see';

COMMENT ON VIEW console.synced IS
'Published sync state within the caller scope
Sync state of each table in the reach of the caller';

COMMENT ON VIEW console.tasks IS
'Dump tasks of the runs that the caller may see';

COMMENT ON FUNCTION access.bump_revision() IS
'Trigger: advance the revision after a grant change
Runs once for each statement on access.policy.';

COMMENT ON FUNCTION access.keep_log() IS
'Trigger: refuse to change the access log
Raises insufficient_privilege unless access.prune_log() is running.';

COMMENT ON FUNCTION access.log_change() IS
'Trigger: write each grant change to access.log';

COMMENT ON FUNCTION access.normalize_range() IS
'Trigger: check and normalize a range grant
Calls data_proxy.checked_range() and raises for an invalid range.';

COMMENT ON PROCEDURE access.prune_log (interval) IS
'Delete access log rows older than the retention
Only this procedure may remove rows from access.log.';

COMMENT ON FUNCTION access.require_remote_apply() IS
'Trigger: wait for every standby to apply a grant change
Sets synchronous_commit to remote_apply for the transaction.';

COMMENT ON FUNCTION config.config(jsonb) IS
'Export the configuration in the reach of the caller
The query document selects the scope. The anonymous proxy role receives a restricted projection.';

COMMENT ON FUNCTION config.config(jsonb, boolean) IS
'Import a configuration document, or preview the import
A preview leaves no persistent change.';

COMMENT ON FUNCTION config.enqueue_once() IS
'Trigger: queue one workflow for a burst of changes
Takes the workflow name and the queue as trigger arguments. Queues only when none of that name waits in the queue.';

COMMENT ON FUNCTION config.keep_claim() IS
'Trigger: preserve claims required by row rules
Trigger: refuse to remove the claim of a schema that has rules Raises check_violation when the schema has row rules.';

COMMENT ON FUNCTION config.keep_history() IS
'Trigger: refuse to change the audit trail
Raises insufficient_privilege.';

COMMENT ON FUNCTION config.keep_name() IS
'Trigger: refuse a rename of a schema
Raises check_violation when the name, project or short name changes. Delete the schema and add it again.';

COMMENT ON FUNCTION config.name_schema() IS
'Trigger: derive the physical schema name
Trigger: derive the physical schema name from the project and short name';

COMMENT ON FUNCTION config.order_rls() IS
'Trigger: set the sort order of a rule row
Uses the row id when the order is not set.';

COMMENT ON FUNCTION config.record_change() IS
'Trigger: record configuration changes in the audit log
Trigger: write each configuration change to config.audit';

COMMENT ON FUNCTION config.refuse_truncate() IS
'Trigger: refuse TRUNCATE of an audited table
Raises insufficient_privilege.';

COMMENT ON FUNCTION config.require_claim() IS
'Trigger: require a claim on the schema of a rule
Raises check_violation when the schema of the table has no claim.';

COMMENT ON FUNCTION config.rules() IS
'List the row rules in the reach of the caller';

COMMENT ON FUNCTION config.rules(text, jsonb) IS
'Replace the row rules of one table
Calls data_proxy.replace_rls(), which checks the token.';

COMMENT ON FUNCTION config.stamp() IS
'Trigger: set updated_at and updated_by';

COMMENT ON FUNCTION console.files(text, text) IS
'List the files of one table
Calls data_proxy.table_files(), which checks the token.';

COMMENT ON FUNCTION console.permissions() IS
'List the permissions of the current token';

COMMENT ON FUNCTION console.refuse_write() IS
'Trigger: refuse a write to a read-only view
Raises 42501.';

COMMENT ON FUNCTION console.schedule(text) IS
'List schedules, or one schedule by name';

COMMENT ON FUNCTION console.schedule(text, text, text) IS
'Set, pause or resume a schedule
The action is set, pause or resume. Only set takes a cron expression.';

COMMENT ON FUNCTION console.sync(text) IS
'List runs, or one run by id';

COMMENT ON FUNCTION console.sync(text, text, text[], text[]) IS
'Start or control a sync run
The action is start, cancel, resume or retry. Start takes schemas and tables and no id. The other actions take an id only.';

COMMENT ON FUNCTION data_proxy.capture_change() IS
'Trigger: collect the audit row ids of the current import';

COMMENT ON FUNCTION data_proxy.catalog_path(text) IS
'Parse a path as ltree, or return NULL
Never raises for an unsupported path.';

COMMENT ON FUNCTION data_proxy.checked_range(jsonb) IS
'Validate and normalize a typed range grant
Accepts the types number, date, timestamp and timestamptz. Raises for any other value.';

COMMENT ON PROCEDURE data_proxy.cleanup_stale_objects (jsonb, text) IS
'Remove stale plugin-owned foreign tables and metadata
Drop the views, foreign tables and helpers of removed tables Skips access_policy and access_log. Deletes the data_proxy.meta row of each dropped table.';

COMMENT ON FUNCTION data_proxy.control_run(text, text) IS
'Queue a cancel or resume of a run
The action is cancel_run or resume_run. Checks the token with data_proxy.guard_run() first.';

COMMENT ON FUNCTION data_proxy.control_schedule(text, text) IS
'Queue a pause or resume of a schedule
Checks the token with data_proxy.guard_schedule() first.';

COMMENT ON FUNCTION data_proxy.covers(ltree, text) IS
'Tell whether a scope contains a path';

COMMENT ON FUNCTION data_proxy.export_config() IS
'Build the configuration export document';

COMMENT ON FUNCTION data_proxy.groups() IS
'List the row-rule groups of each table';

COMMENT ON FUNCTION data_proxy.guard_run(text, text[]) IS
'Check permission and state before controlling a run
Check that the token may act on a run in an allowed state Needs the permission control_sync. Raises PT404 when the run is not visible.';

COMMENT ON FUNCTION data_proxy.guard_schedule(text) IS
'Check that the token may act on a schedule
Needs the permission control_sync and a schedule of a schema in reach.';

COMMENT ON FUNCTION data_proxy.import_config(jsonb) IS
'Import a configuration document through the one validated path';

COMMENT ON FUNCTION data_proxy.import_schemas(jsonb) IS
'Split a configuration document into schema rows
Returns the project, short name, full name and body of each schema. Keys without a double underscore belong to the default project.';

COMMENT ON FUNCTION data_proxy.in_reach(ltree) IS
'Tell whether the token may reach a policy scope
A one-level scope is a project. A deeper scope is a schema of a project.';

COMMENT ON FUNCTION data_proxy.mine_table(text) IS
'Tell whether the token reaches the schema of a table';

COMMENT ON FUNCTION data_proxy.pre_request() IS
'PostgREST pre-request hook
Copies the JWT claims into app.claim_* settings, calls rbac.load() and sets the statement timeout of the console profile.';

COMMENT ON FUNCTION data_proxy.proxy_config() IS
'Build the restricted configuration that the proxy reads
Carries the revision and the grant digest of each subject.';

COMMENT ON PROCEDURE data_proxy.prune_workflows (interval) IS
'Delete finished workflows, old errors and orphan scope rows';

COMMENT ON FUNCTION data_proxy.reload_postgrest() IS
'Reload PostgREST after every standby replays
Waits with data_proxy.wait_for_standbys(), then sends NOTIFY pgrst.';

COMMENT ON FUNCTION data_proxy.rename_schemas(boolean) IS
'Rename the physical schemas and the recorded references
True gives the project__short_name form. False restores the old form. Existing S3 prefixes stay as they are.';

COMMENT ON FUNCTION data_proxy.replace_rls(text, jsonb) IS
'Replace the row rules of one table
Checks the token for the schema of the table.';

COMMENT ON FUNCTION data_proxy.retry_run(text) IS
'Queue another run with the previous scope
Queue a new run with the scope of a finished run Checks the token with data_proxy.guard_run() first. Returns the new run id.';

COMMENT ON FUNCTION data_proxy.rules() IS
'List the row rules in the reach of the caller';

COMMENT ON FUNCTION data_proxy.schedule_schema(text) IS
'Return the schema of a schedule, or NULL';

COMMENT ON FUNCTION data_proxy.scopes() IS
'List the policy scopes of the caller with their digests
The digests identify the cache of each subject.';

COMMENT ON FUNCTION data_proxy.sees(text, text) IS
'Tell whether the token may see a workflow
True when the partition key is in reach, or when a scope row of the workflow is.';

COMMENT ON FUNCTION data_proxy.set_schedule(text, text) IS
'Set the cron expression of a schedule
DBOS parses the expression in the queued workflow.';

COMMENT ON FUNCTION data_proxy.start_scope(text[], text[]) IS
'Resolve the schemas that a run would cover
Needs the permission start_sync.';

COMMENT ON FUNCTION data_proxy.start_sync(text[], text[]) IS
'Queue a sync run and return its id
Needs the permission start_sync.';

COMMENT ON FUNCTION data_proxy.sync_config() IS
'Build the sync configuration that the worker reads';

COMMENT ON FUNCTION data_proxy.table_files(text, text) IS
'List the files of one table
Needs the permission read_files and a schema in reach. Raises PT409 for an encrypted schema. Callers use console.files().';

COMMENT ON FUNCTION data_proxy.username() IS
'Return the user name of the token
Reads preferred_username, then sub, then the database user.';

COMMENT ON FUNCTION data_proxy.wait_for_standbys(interval) IS
'Wait for streaming standbys to replay current WAL
Wait until every streaming standby replays the current WAL position Gives up after the patience interval.';

COMMENT ON FUNCTION data_proxy.write_rls(text, jsonb) IS
'Write the row rules of one table
Private helper of data_proxy.replace_rls().';

COMMENT ON FUNCTION rbac.can(text) IS
'Tell whether the current role holds a permission
Raises PT500 for an unknown permission until load_rbac.sql replaces it.';

COMMENT ON FUNCTION rbac.load() IS
'Load the permissions of the token into settings
Reads the claims schemas, projects and project. Sets rbac.permissions, rbac.schemas and rbac.project.';

COMMENT ON FUNCTION rbac.mine(text) IS
'Tell whether the token reaches a schema';

COMMENT ON FUNCTION rbac.mine(text, text) IS
'Tell whether the token reaches a schema of a project
A role with grant_all reaches every schema. The project * reaches every project.';

COMMENT ON FUNCTION rbac.unknown(text) IS
'Raise for an unknown permission
Raises PT500.';

COMMENT ON FUNCTION rbac.whole(text) IS
'Tell whether the token reaches a whole schema';

-- +goose Down
COMMENT ON SCHEMA access IS NULL;

COMMENT ON SCHEMA console IS NULL;

COMMENT ON SCHEMA data_proxy IS NULL;

COMMENT ON SCHEMA rbac IS NULL;

COMMENT ON TABLE config.audit IS NULL;

COMMENT ON TABLE config.projects IS NULL;

COMMENT ON TABLE config.rls IS NULL;

COMMENT ON TABLE config.schemas IS NULL;

COMMENT ON TABLE config.tables IS NULL;

COMMENT ON TABLE data_proxy.errors IS NULL;

COMMENT ON TABLE data_proxy.meta IS NULL;

COMMENT ON TABLE data_proxy.scope IS NULL;

COMMENT ON TABLE data_proxy.state IS NULL;

COMMENT ON TABLE rbac.revision IS NULL;

COMMENT ON VIEW config.catalog IS NULL;

COMMENT ON VIEW console.errors IS NULL;

COMMENT ON VIEW console.health IS NULL;

COMMENT ON VIEW console.logs IS NULL;

COMMENT ON VIEW console.overview IS NULL;

COMMENT ON VIEW console.queues IS NULL;

COMMENT ON VIEW console.runs IS NULL;

COMMENT ON VIEW console.schedules IS NULL;

COMMENT ON VIEW console.steps IS NULL;

COMMENT ON VIEW console.synced IS NULL;

COMMENT ON VIEW console.tasks IS NULL;

COMMENT ON FUNCTION access.bump_revision() IS NULL;

COMMENT ON FUNCTION access.keep_log() IS NULL;

COMMENT ON FUNCTION access.log_change() IS NULL;

COMMENT ON FUNCTION access.normalize_range() IS NULL;

COMMENT ON PROCEDURE access.prune_log (interval) IS NULL;

COMMENT ON FUNCTION access.require_remote_apply() IS NULL;

COMMENT ON FUNCTION config.config(jsonb) IS NULL;

COMMENT ON FUNCTION config.config(jsonb, boolean) IS NULL;

COMMENT ON FUNCTION config.enqueue_once() IS NULL;

COMMENT ON FUNCTION config.keep_claim() IS NULL;

COMMENT ON FUNCTION config.keep_history() IS NULL;

COMMENT ON FUNCTION config.keep_name() IS NULL;

COMMENT ON FUNCTION config.name_schema() IS NULL;

COMMENT ON FUNCTION config.order_rls() IS NULL;

COMMENT ON FUNCTION config.record_change() IS NULL;

COMMENT ON FUNCTION config.refuse_truncate() IS NULL;

COMMENT ON FUNCTION config.require_claim() IS NULL;

COMMENT ON FUNCTION config.rules() IS NULL;

COMMENT ON FUNCTION config.rules(text, jsonb) IS NULL;

COMMENT ON FUNCTION config.stamp() IS NULL;

COMMENT ON FUNCTION console.files(text, text) IS NULL;

COMMENT ON FUNCTION console.permissions() IS NULL;

COMMENT ON FUNCTION console.refuse_write() IS NULL;

COMMENT ON FUNCTION console.schedule(text) IS NULL;

COMMENT ON FUNCTION console.schedule(text, text, text) IS NULL;

COMMENT ON FUNCTION console.sync(text) IS NULL;

COMMENT ON FUNCTION console.sync(text, text, text[], text[]) IS NULL;

COMMENT ON FUNCTION data_proxy.capture_change() IS NULL;

COMMENT ON FUNCTION data_proxy.catalog_path(text) IS NULL;

COMMENT ON FUNCTION data_proxy.checked_range(jsonb) IS NULL;

COMMENT ON PROCEDURE data_proxy.cleanup_stale_objects (jsonb, text) IS NULL;

COMMENT ON FUNCTION data_proxy.control_run(text, text) IS NULL;

COMMENT ON FUNCTION data_proxy.control_schedule(text, text) IS NULL;

COMMENT ON FUNCTION data_proxy.covers(ltree, text) IS NULL;

COMMENT ON FUNCTION data_proxy.export_config() IS NULL;

COMMENT ON FUNCTION data_proxy.groups() IS NULL;

COMMENT ON FUNCTION data_proxy.guard_run(text, text[]) IS NULL;

COMMENT ON FUNCTION data_proxy.guard_schedule(text) IS NULL;

COMMENT ON FUNCTION data_proxy.import_config(jsonb) IS NULL;

COMMENT ON FUNCTION data_proxy.import_schemas(jsonb) IS NULL;

COMMENT ON FUNCTION data_proxy.in_reach(ltree) IS NULL;

COMMENT ON FUNCTION data_proxy.mine_table(text) IS NULL;

COMMENT ON FUNCTION data_proxy.pre_request() IS NULL;

COMMENT ON FUNCTION data_proxy.proxy_config() IS NULL;

COMMENT ON PROCEDURE data_proxy.prune_workflows (interval) IS NULL;

COMMENT ON FUNCTION data_proxy.reload_postgrest() IS NULL;

COMMENT ON FUNCTION data_proxy.rename_schemas(boolean) IS NULL;

COMMENT ON FUNCTION data_proxy.replace_rls(text, jsonb) IS NULL;

COMMENT ON FUNCTION data_proxy.retry_run(text) IS NULL;

COMMENT ON FUNCTION data_proxy.rules() IS NULL;

COMMENT ON FUNCTION data_proxy.schedule_schema(text) IS NULL;

COMMENT ON FUNCTION data_proxy.scopes() IS NULL;

COMMENT ON FUNCTION data_proxy.sees(text, text) IS NULL;

COMMENT ON FUNCTION data_proxy.set_schedule(text, text) IS NULL;

COMMENT ON FUNCTION data_proxy.start_scope(text[], text[]) IS NULL;

COMMENT ON FUNCTION data_proxy.start_sync(text[], text[]) IS NULL;

COMMENT ON FUNCTION data_proxy.sync_config() IS NULL;

COMMENT ON FUNCTION data_proxy.table_files(text, text) IS NULL;

COMMENT ON FUNCTION data_proxy.username() IS NULL;

COMMENT ON FUNCTION data_proxy.wait_for_standbys(interval) IS NULL;

COMMENT ON FUNCTION data_proxy.write_rls(text, jsonb) IS NULL;

COMMENT ON FUNCTION rbac.can(text) IS NULL;

COMMENT ON FUNCTION rbac.load() IS NULL;

COMMENT ON FUNCTION rbac.mine(text) IS NULL;

COMMENT ON FUNCTION rbac.mine(text, text) IS NULL;

COMMENT ON FUNCTION rbac.unknown(text) IS NULL;

COMMENT ON FUNCTION rbac.whole(text) IS NULL;
