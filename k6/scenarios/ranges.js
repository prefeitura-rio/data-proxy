/** @import { Kubernetes } from 'k6/x/kubernetes' */
import {
    cacheHeader, checkSql, clearProxyCache, clientToken, consoleCall,
    OIDC_NO_POLICY_CLIENT_ID, OIDC_USER_CLIENT_ID, PARTITIONED_SOURCE, PARTITIONED_TABLE,
    postgrestCall, proxyGet, readRows, scenario, SCHEMA, startRun, tokenClaims, waitForRun,
} from '../lib/index.js';

const { expect, requirePrecondition } = scenario('ranges');

/** @param {Kubernetes} k8s */
function rangeGrants(k8s) {
    const admin = clientToken('admin');
    const token = clientToken(OIDC_USER_CLIENT_ID);
    const other = clientToken(OIDC_NO_POLICY_CLIENT_ID);
    const subject = String(tokenClaims(OIDC_USER_CLIENT_ID).preferred_username);
    const otherSubject = String(tokenClaims(OIDC_NO_POLICY_CLIENT_ID).preferred_username);
    const unit = `e2e_range_${Date.now()}`;
    const scope = `${SCHEMA.replace('__', '.')}.${PARTITIONED_TABLE}`;
    const path = `/${PARTITIONED_TABLE}?select=date&order=date&limit=100`;
    const dates = [...new Set(readRows(proxyGet(`/${PARTITIONED_TABLE}?select=date,count()&order=date.desc&limit=2`, admin)).flatMap(row => typeof row.date === 'string' ? [row.date] : []))];
    const first = dates[0] ?? '';
    const second = dates[1] ?? '';
    requirePrecondition('two source dates exist for range isolation', first !== '' && second !== '', {});
    const saved = readRows(consoleCall('GET', '/rpc/rules', 'admin')).find(row => row.table === PARTITIONED_SOURCE)?.groups;
    requirePrecondition('the original table rules exist', Array.isArray(saved), {});
    const original = Array.isArray(saved) ? saved : [];
    const exact = readRows(postgrestCall('access', 'GET', `/policy?subject=eq.${encodeURIComponent(subject)}&range=is.null`, 'admin'));
    const copies = exact.map(row => ({subject: otherSubject, scope: row.scope, unit_type: row.unit_type, unit_id: row.unit_id}));
    const sync = () => {
        const id = startRun([SCHEMA], [PARTITIONED_SOURCE]);
        requirePrecondition('the range rule sync starts', id !== null, {});
        if (id !== null) requirePrecondition('the range rule sync completes', waitForRun(id) === 'SUCCESS', {});
    };
    /** @param {string} name @param {string} point */
    const grant = (name, point) => ({subject: name, scope, unit_type: unit, range: {type: 'date', lower: point, upper: point, bounds: '[]'}});
    try {
        requirePrecondition('exact grants can be copied for the cache-isolation control', copies.length > 0, {});
        requirePrecondition('the comparison subject has the same exact grants', postgrestCall('access', 'POST', '/policy', 'admin', copies).status === 201, {});
        requirePrecondition('the first date range is stored', postgrestCall('access', 'POST', '/policy', 'admin', grant(subject, first)).status === 201, {});
        requirePrecondition('the second date range is stored', postgrestCall('access', 'POST', '/policy', 'admin', grant(otherSubject, second)).status === 201, {});
        requirePrecondition('the column maps to the date range unit', consoleCall('POST', '/rpc/rules', 'admin', {table: PARTITIONED_SOURCE, groups: [{conditions: [{column: 'date', unit_type: unit}]}]}).status === 204, {});
        sync();
        clearProxyCache(k8s);
        const one = proxyGet(path, token);
        const two = proxyGet(path, other);
        expect('the first subject reads only its date interval', one.status === 200 && readRows(one).length > 0 && readRows(one).every(row => row.date === first));
        expect('a different interval never receives the first cached rows', two.status === 200 && readRows(two).length > 0 && readRows(two).every(row => row.date === second));
        expect('an interval response can be cached', cacheHeader(proxyGet(path, token)) === 'HIT');
        const grouped = proxyGet(`/${PARTITIONED_TABLE}?select=date,count()`, token);
        expect('aggregation applies the date range', grouped.status === 200 && readRows(grouped).length === 1 && readRows(grouped)[0]?.date === first);
    } finally {
        postgrestCall('access', 'DELETE', `/policy?subject=eq.${encodeURIComponent(subject)}&unit_type=eq.${unit}`, 'admin');
        postgrestCall('access', 'DELETE', `/policy?subject=eq.${encodeURIComponent(otherSubject)}`, 'admin');
        consoleCall('POST', '/rpc/rules', 'admin', {table: PARTITIONED_SOURCE, groups: original});
        sync();
    }
    checkSql(k8s, 'snapshot-count-cap', `SELECT count(*) <= 5 FROM "${SCHEMA}".ducklake_snapshot`, 't', 'DUCKLAKE_CATALOG_URL');
    expect('an expired change-feed cursor returns 404', proxyGet(`/rpc/changes?table=${PARTITIONED_TABLE}&start=0`, admin).status === 404);
}

/** @type {Step[]} */
export const steps = [{scenario: 'ranges', name: 'rangeGrants', stage: 248, run: ({k8s}) => rangeGrants(k8s)}];
