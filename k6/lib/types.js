/** @typedef {"PG_DATABASE_URL" | "DBOS_SYSTEM_DATABASE_URL" | "DUCKLAKE_CATALOG_URL"} Database */

/** @typedef {"GET" | "POST" | "PATCH" | "DELETE"} Method */

/** @typedef {Record<string, string | number | boolean | undefined>} Fields */

/** @typedef {{
    token: string;
    expiresAt: number;
}} TokenData */

/** @typedef {{
    metric: string;
    label: string;
    url: string;
    params: RequestParams;
    extract: (response: Response) => unknown;
}} MetricRequest */

/** @typedef {{
    podSpec?: KubernetesPodSpec;
    image?: string;
    serviceAccountName?: string;
    env?: KubernetesPodSpec["containers"][number]["env"];
}} CommandJobOptions */

/** @typedef {{
    container: string;
    command: string[];
    args?: string[];
    image?: string;
    env?: CommandJobOptions["env"];
    serviceAccountName?: string;
    ttlSecondsAfterFinished?: number;
    podSpec: KubernetesPodSpec;
}} PodJob */

/** @typedef {{
    permissions: Record<string, Record<string, string>>;
    roles: { name: string; inherits?: string[]; permissions?: string[] }[];
}} RbacRules */

/** @typedef {{
    k8s: Kubernetes;
    postgrestBaseline: string;
}} Context */

/** @typedef {{
    scenario: string;
    name: string;
    stage: number;
    needsData?: boolean;
    run: (context: Context) => void;
}} Step */

/** @typedef {{
    tokens: TokenData[];
    idsByClient: Record<string, string[]>;
    otherTokens: Record<string, TokenData>;
    replicaBaseline: Record<string, number>;
}} SetupData */

/** @typedef {{
    profile: string;
    path: string;
    name: string;
    heavy?: boolean;
    weight: number;
    clients: string[];
    checkBody: (body: unknown) => boolean;
}} Route */

/** @typedef {{
    target: number;
    duration: string;
}} Stage */

/** @typedef {{
    executor: "ramping-vus" | "ramping-arrival-rate";
    stages?: Stage[];
    duration?: string;
    startRate?: number;
    timeUnit?: string;
    preAllocatedVUs?: number;
    maxVUs?: number;
}} Profile */

/** @typedef {{
    name: string;
    path: string;
    clients: string[];
    nonEmpty: boolean;
    checkRows?: (rows: Record<string, unknown>[]) => boolean;
}} ConsoleRoute */

/** @typedef {{
    checks: (conditions: Record<string, () => boolean>) => void;
    expect(description: string, ok: boolean): void;
    expectEach<T>(items: readonly T[], description: (item: T) => string, ok: (item: T) => boolean): void;
    requirePrecondition(description: string, ok: boolean, detail: unknown): void;
}} Scenario */
