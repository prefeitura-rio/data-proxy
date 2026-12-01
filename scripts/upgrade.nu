use std/log
use lib.nu [
    apply-gcp-secret
    checked
    fail
    git-root
    local-image-tag
    local-kubeconfig
    NAMESPACE
    PROFILE
    poll
    read-data
    wait-for
    wrap-helmfile
    wrap-kubectl
]
use ../helm/files/scripts/lib.nu [quote-identifier quote-literal]

const RELEASE = 'data-proxy'

const IMAGE_PATHS = [
    sync.image
    jobs.image
    proxy.image
    cnpg.image
    cnpg.init.image
    console.image
    cleanup.image
    trigger.image
]

# Run Helm against the disposable local cluster and preserve failures.
def --wrapped wrap-helm [kubecfg: path, ...rest: string]: nothing -> string {
    with-env {KUBECONFIG: $kubecfg} { checked 'helm' helm --kube-context $PROFILE ...$rest }
}

# Discover the current CNPG primary for every query, including after a switchover.
def query-primary [kubecfg: path, query: string, --database: string = 'data-proxy']: nothing -> string {
    let primary = wrap-kubectl $kubecfg -n $NAMESPACE get cluster $RELEASE --output 'jsonpath={.status.currentPrimary}' | str trim
    if ($primary | is-empty) { fail 'CNPG has no current primary' }
    wrap-kubectl $kubecfg -n $NAMESPACE exec $primary -c postgres -- psql -U postgres -d $database --no-psqlrc --quiet --tuples-only --no-align --set=ON_ERROR_STOP=1 -c $query
    | str trim
}

# Compare effective migration states rather than historical maximum version numbers.
def check-migrations [kubecfg: path, expected: record]: nothing -> nothing {
    let query = 'SELECT coalesce(max(version_id), 0) FROM (SELECT DISTINCT ON (version_id) version_id, is_applied FROM public.goose_db_version ORDER BY version_id, id DESC) AS latest WHERE is_applied'
    for target in [
        {key: application, database: data-proxy}
        {key: catalog, database: ducklake}
    ] {
        let actual = query-primary $kubecfg $query --database $target.database | into int
        if $actual != ($expected | get $target.key) {
            fail $'Incorrect ($target.key) migration state: ($actual)'
        }
    }
}

# Verify that the published baseline uses its own images and migration files.
def check-baseline [kubecfg: path, chart: string, version: string]: nothing -> nothing {
    let released = wrap-helm $kubecfg show values $chart --version $version | from yaml
    let installed = wrap-helm $kubecfg get values $RELEASE -n $NAMESPACE --all --output json | from json
    if ($released.sync.image? | default '' | is-empty) { fail 'The released chart has no sync image' }
    for name in $IMAGE_PATHS {
        let path = $name | split row . | into cell-path
        let wanted = $released | get --optional $path
        if $wanted != null and ($installed | get --optional $path) != $wanted {
            fail $'The baseline overrides the released image at ($name)'
        }
    }
    let expected = wrap-kubectl $kubecfg -n $NAMESPACE exec $'deployment/($RELEASE)-sync' -- python -c 'import json; from pathlib import Path; print(json.dumps({key: max(int(p.name.split("_")[0]) for p in Path("/app/migrations", directory).glob("*.sql")) for key, directory in [("application", "console"), ("catalog", "ducklake")]}))' | from json
    check-migrations $kubecfg $expected
}

# Drain baseline workflows, stop recovery and workers, and prevent KEDA from restarting them.
def stop-old-workers [kubecfg: path]: nothing -> nothing {
    let pending = "SELECT count(*) FROM dbos.workflow_status WHERE status IN ('PENDING', 'ENQUEUED', 'DELAYED', 'RUNNING')"
    let idle = poll {||
        (query-primary $kubecfg $pending | into int) == 0
    } {interval: 5sec, max_attempts: 120}
    if not $idle { fail 'The baseline still has unfinished workflows' }

    wrap-kubectl $kubecfg -n $NAMESPACE annotate scaledobject $'($RELEASE)-sync' autoscaling.keda.sh/paused-replicas=0 --overwrite | ignore
    let recovery = wrap-kubectl $kubecfg -n $NAMESPACE get deployment $'($RELEASE)-recovery' --ignore-not-found --output name | str trim
    if ($recovery | is-not-empty) {
        wrap-kubectl $kubecfg -n $NAMESPACE scale $recovery --replicas=0 | ignore
    }
    let selector = $"app.kubernetes.io/instance=($RELEASE),app.kubernetes.io/component in \(sync,recovery\)"
    let pods = wrap-kubectl $kubecfg -n $NAMESPACE get pods --selector $selector --output json | from json | get items
    wrap-kubectl $kubecfg -n $NAMESPACE scale deployment $'($RELEASE)-sync' --replicas=0 | ignore
    if ($pods | is-not-empty) {
        let names = $pods | each {|pod| $'pod/($pod.metadata.name)' }
        wrap-kubectl $kubecfg -n $NAMESPACE wait --for=delete --timeout=10m ...$names | ignore
    }
    let remaining = wrap-kubectl $kubecfg -n $NAMESPACE get pods --selector $selector --output json | from json | get items
    if ($remaining | is-not-empty) { fail 'Old sync or recovery pods still exist. The upgrade cannot start' }
    let unfinished = query-primary $kubecfg $pending | into int
    if $unfinished != 0 { fail 'Workflows remain unfinished after shutdown. The upgrade cannot start' }
}

# Select the current configuration namespace without changing the database.
def config-schema [kubecfg: path]: nothing -> string {
    query-primary $kubecfg "SELECT CASE WHEN to_regclass('config.schemas') IS NULL THEN 'console' ELSE 'config' END"
}

# Add disposable grant and database sentinels before the migration.
def seed-preservation [kubecfg: path]: nothing -> record {
    let config = config-schema $kubecfg
    let schema = query-primary $kubecfg $"SELECT row_to_json\(s\) FROM \(SELECT name, project, short_name FROM ($config).schemas ORDER BY name LIMIT 1\) AS s" | from json
    let subject = $'upgrade-probe-(random uuid)'
    let physical = quote-identifier $schema.name
    let scope = quote-literal $'($schema.project).($schema.short_name)'
    let shared = query-primary $kubecfg "SELECT to_regclass('access.policy') IS NOT NULL"
    let policy = if $shared == t { 'access.policy' } else { $'($physical).access_policy' }
    let columns = if $shared == t { 'subject, scope, unit_type, unit_id' } else { 'subject, unit_type, unit_id' }
    let values = if $shared == t {
        $"(quote-literal $subject), ($scope), 'upgrade_probe', 'preserve'"
    } else {
        $"(quote-literal $subject), 'upgrade_probe', 'preserve'"
    }
    query-primary $kubecfg $"INSERT INTO ($policy) \(($columns)\) VALUES \(($values)\)" | ignore
    for database in [data-proxy ducklake] {
        query-primary $kubecfg $"CREATE TABLE public.data_proxy_upgrade_probe \(id integer PRIMARY KEY, value text NOT NULL\); INSERT INTO public.data_proxy_upgrade_probe VALUES \(1, (quote-literal $subject)\), \(2, 'preserve'\)" --database $database | ignore
    }
    let audit = if $config == config { 'audit' } else { 'config_history' }
    let audit_id = query-primary $kubecfg $"SELECT coalesce\(max\(id\), 0\) FROM ($config).($audit)" | into int
    $schema | merge {subject: $subject, audit_id: $audit_id, shared_history: ($shared == t)}
}

# Read logical configuration, grants, historical records and both database sentinels.
def preservation-state [kubecfg: path, probe: record]: nothing -> record {
    let config = config-schema $kubecfg
    let logical = $'($probe.project).($probe.short_name)'
    let name = query-primary $kubecfg $'SELECT name FROM ($config).schemas WHERE project = (quote-literal $probe.project) AND short_name = (quote-literal $probe.short_name)'
    if ($name | is-empty) { fail 'The preservation schema disappeared' }
    let physical = quote-identifier $name
    let exported = if $config == config { 'config.config()' } else { 'console.export_config()' }
    let configuration = query-primary $kubecfg $"SET app.claim_role = 'dp_admin'; SET app.claim_schemas = '*'; DO $$BEGIN PERFORM rbac.load\(\); END$$; SELECT ($exported)" | from json
    let shared = query-primary $kubecfg "SELECT to_regclass('access.policy') IS NOT NULL"
    let policy = if $shared == t { 'access.policy' } else { $'($physical).access_policy' }
    let filter = if $shared == t { $'AND scope::text = (quote-literal $logical)' } else { '' }
    let grants = query-primary $kubecfg $"SELECT coalesce\(jsonb_agg\(entry ORDER BY entry\), '[]'::jsonb\) FROM \(SELECT DISTINCT jsonb_build_array\(subject, unit_type, unit_id\) AS entry FROM ($policy) WHERE subject IS NOT NULL AND unit_type IS NOT NULL AND unit_id IS NOT NULL ($filter)\) AS grants" | from json
    let audit = if $config == config { 'audit' } else { 'config_history' }
    let history = query-primary $kubecfg $"SELECT coalesce\(jsonb_agg\(\(to_jsonb\(a\) - 'schema_name' - 'key'\) || jsonb_build_object\('key', CASE WHEN object = 'schemas' THEN (quote-literal $logical) ELSE key END\) ORDER BY id\), '[]'::jsonb\) FROM ($config).($audit) AS a WHERE schema_name = (quote-literal $name) AND id <= ($probe.audit_id)" | from json
    let access_log = if $probe.shared_history { 'access.log' } else { $'($physical).access_log' }
    let access_history = query-primary $kubecfg $"SELECT coalesce\(jsonb_agg\(to_jsonb\(a\) ORDER BY changed_at\), '[]'::jsonb\) FROM ($access_log) AS a WHERE subject = (quote-literal $probe.subject)" | from json
    let data = query-primary $kubecfg 'SELECT jsonb_agg(p ORDER BY id) FROM public.data_proxy_upgrade_probe AS p' | from json
    let catalog = query-primary $kubecfg 'SELECT jsonb_agg(p ORDER BY id) FROM public.data_proxy_upgrade_probe AS p' --database ducklake | from json
    {
        configuration: $configuration
        grants: $grants
        history: $history
        access_history: $access_history
        data: $data
        catalog: $catalog
    }
}

# Stop on any preservation mismatch without printing configuration or identity data.
def verify-preservation [before: record, after: record]: nothing -> nothing {
    for name in ($before | columns) {
        if ($before | get $name) != ($after | get --optional $name) {
            fail $'Upgrade preservation mismatch: ($name)'
        }
    }
}

# Run a subset of the E2E scenarios against the upgraded local release.
def e2e-subset [scenarios: string]: nothing -> nothing {
    nu (git-root | path join scripts cluster.nu) k6 e2e --scenarios $scenarios
}

# Install released images, verify preservation while workers remain stopped, then resume.
@example "Verify a disposable chart upgrade" { nu --no-config-file scripts/cluster.nu upgrade --from 2.20.0 }
export def "main upgrade" [
    --from: string # Published chart version for the baseline.
    --chart: string = 'oci://ghcr.io/prefeitura-rio/charts/data-proxy' # Published chart address.
]: nothing -> nothing {
    if $from == null or ($from | is-empty) { fail 'Give the published chart version with --from' }
    let kubecfg = local-kubeconfig
    cd (git-root)
    apply-gcp-secret $kubecfg --required

    log warning 'Resetting the disposable local release and its PostgreSQL PVCs'
    (wrap-helm
        $kubecfg
        uninstall
        $RELEASE
        --namespace
        $NAMESPACE
        --wait
        --ignore-not-found
    ) | ignore
    wrap-kubectl $kubecfg -n $NAMESPACE delete pvc -l $'cnpg.io/cluster=($RELEASE)' --ignore-not-found | ignore
    wrap-kubectl $kubecfg patch pv data-proxy-duckdb --type merge --patch '{"spec":{"claimRef":null}}' | ignore

    let baseline = mktemp --tmpdir --suffix .yaml
    try {
        read-data k3d/values/data-proxy.yaml
        | reject --optional ...($IMAGE_PATHS | each {|name| $name | split row . | into cell-path })
        | to yaml
        | save --force $baseline
        (wrap-helm
            $kubecfg
            install
            $RELEASE
            $chart
            --version
            $from
            --namespace
            $NAMESPACE
            --values
            $baseline
            --wait
            --wait-for-jobs
            --timeout
            30m
        ) | ignore
    } finally {
        rm --force $baseline
    }
    check-baseline $kubecfg $chart $from
    stop-old-workers $kubecfg
    let probe = seed-preservation $kubecfg
    let before = preservation-state $kubecfg $probe
    let tag = local-image-tag
    wrap-helmfile $kubecfg --image-tag $tag --kube-context $PROFILE --selector name=data-proxy sync --set sync.replicas=0 | ignore
    let expected = [console ducklake] | each {|folder|
        ls (git-root | path join migrations $folder) | get name | each {|path| $path | path basename | split row _ | first | into int } | math max
    }
    check-migrations $kubecfg {
        application: ($expected | first)
        catalog: ($expected | last)
    }
    verify-preservation $before (preservation-state $kubecfg $probe)

    wrap-helmfile $kubecfg --image-tag $tag --kube-context $PROFILE --selector name=data-proxy sync | ignore
    [
        data-proxy/data-proxy-pgdog
        data-proxy/data-proxy-postgrest
        data-proxy/data-proxy-sync
    ] | wait-for deployment $kubecfg
    e2e-subset 'roles,access,console,cache'
}
