import type {
  Finding,
  Index,
  Relation,
  ScenarioId,
  Session,
  Setting,
  SnapshotDelta,
  Statement,
  World,
} from './types';

function mulberry32(seed: number) {
  let a = seed >>> 0;
  return () => {
    a += 0x6d2b79f5;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function pick<T>(rng: () => number, xs: T[]): T {
  return xs[Math.floor(rng() * xs.length)]!;
}

function between(rng: () => number, a: number, b: number): number {
  return a + Math.floor(rng() * (b - a + 1));
}

function iso(offsetMin: number): string {
  const d = new Date(Date.UTC(2026, 11, 13, 16, 40, 0));
  d.setUTCMinutes(d.getUTCMinutes() - offsetMin);
  return d.toISOString().replace(/\.\d+Z$/, '+00');
}

function interval(s: number): string {
  const h = Math.floor(s / 3600);
  const m = Math.floor((s % 3600) / 60);
  const sec = s % 60;
  if (h) return `${h}:${String(m).padStart(2, '0')}:${String(sec).padStart(2, '0')}`;
  return `${m}:${String(sec).padStart(2, '0')}`;
}

const TABLES = [
  'orders', 'order_items', 'payments', 'customers', 'products', 'product_variants',
  'inventory', 'inventory_movements', 'carts', 'cart_items', 'sessions', 'addresses',
  'shipments', 'shipment_items', 'reviews', 'coupons', 'coupon_redemptions', 'warehouses',
  'stock_reservations', 'audit_log', 'events', 'webhooks', 'invoices', 'invoice_lines',
  'refunds', 'gift_cards', 'wishlists', 'categories', 'category_products', 'attributes',
  'attribute_values', 'media', 'media_links', 'search_docs', 'pricing_rules', 'tax_rates',
  'promotions', 'user_accounts', 'roles', 'permissions', 'api_keys', 'jobs', 'job_runs',
  'notifications', 'outbox', 'idempotency_keys',
];

const APPS = [
  'checkout-service', 'payment-service', 'order-service', 'inventory-worker',
  'analytics-etl', 'admin-ui', 'search-api', 'shipping-service', 'notification-worker',
  'pg_dump',
];

const USERS = ['shop', 'shop_ro', 'migrator', 'admin'];

const QUERY_TEMPLATES: Array<{ id: number; sql: string; kind: string }> = [
  { id: 918273645102938, sql: 'SELECT * FROM orders WHERE customer_id = $1 AND status = $2 ORDER BY created_at DESC', kind: 'seq' },
  { id: 284756192837465, sql: 'UPDATE inventory SET qty = qty - $1, updated_at = now() WHERE sku = $2 AND warehouse_id = $3', kind: 'hot' },
  { id: 564738291056473, sql: 'SELECT p.*, v.sku FROM products p JOIN product_variants v ON v.product_id = p.id WHERE p.to_tsvector @@ plainto_tsquery($1) LIMIT $2', kind: 'search' },
  { id: 192837465019283, sql: 'INSERT INTO order_items (order_id, sku, qty, price_cents) VALUES ($1, $2, $3, $4) RETURNING id', kind: 'write' },
  { id: 837465019283746, sql: 'SELECT id, status, total_cents FROM orders WHERE id = $1 FOR UPDATE', kind: 'lock' },
  { id: 746501928374650, sql: 'UPDATE orders SET status = $1, updated_at = now() WHERE id = $2', kind: 'lock' },
  { id: 650192837465019, sql: 'INSERT INTO payments (order_id, provider, amount_cents, status) VALUES ($1, $2, $3, $4)', kind: 'write' },
  { id: 501928374650192, sql: 'SELECT c.*, a.line1 FROM customers c LEFT JOIN addresses a ON a.customer_id = c.id WHERE c.email = $1', kind: 'ok' },
  { id: 928374650192837, sql: 'SELECT sku, sum(qty) FROM inventory GROUP BY sku HAVING sum(qty) < $1', kind: 'scan' },
  { id: 374650192837465, sql: 'INSERT INTO events (topic, payload, created_at) VALUES ($1, $2, now())', kind: 'write' },
  { id: 465019283746501, sql: 'SELECT * FROM audit_log WHERE created_at > $1 ORDER BY created_at', kind: 'seq' },
  { id: 112233445566778, sql: 'SELECT oi.*, p.name FROM order_items oi JOIN products p ON p.id = oi.product_id WHERE oi.order_id = $1', kind: 'ok' },
  { id: 223344556677889, sql: 'DELETE FROM sessions WHERE expires_at < now()', kind: 'maint' },
  { id: 334455667788990, sql: 'SELECT count(*) FROM orders WHERE created_at >= $1 AND created_at < $2', kind: 'ok' },
  { id: 445566778899001, sql: 'UPDATE stock_reservations SET released_at = now() WHERE order_id = $1 AND released_at IS NULL', kind: 'hot' },
  { id: 556677889900112, sql: 'SELECT * FROM shipments WHERE tracking_number = $1', kind: 'ok' },
  { id: 667788990011223, sql: 'INSERT INTO outbox (aggregate_id, payload) VALUES ($1, $2)', kind: 'write' },
  { id: 778899001122334, sql: 'SELECT * FROM job_runs WHERE job_id = $1 ORDER BY started_at DESC LIMIT 50', kind: 'ok' },
  { id: 889900112233445, sql: 'SELECT relname, n_live_tup, n_dead_tup FROM pg_stat_user_tables', kind: 'diag' },
  { id: 990011223344556, sql: 'WITH recent AS (SELECT * FROM orders WHERE created_at > now() - interval $1) SELECT status, count(*) FROM recent GROUP BY 1', kind: 'scan' },
];

const SETTINGS_BASE: Setting[] = [
  { name: 'max_connections', setting: '200', unit: null, category: 'Connections', short_desc: 'Sets the maximum number of concurrent connections.', source: 'configuration file' },
  { name: 'shared_buffers', setting: '16384', unit: '8kB', category: 'Resource Usage / Memory', short_desc: 'Sets the number of shared memory buffers used by the server.', source: 'configuration file' },
  { name: 'work_mem', setting: '4096', unit: 'kB', category: 'Resource Usage / Memory', short_desc: 'Sets the maximum memory to be used for query workspaces.', source: 'configuration file' },
  { name: 'maintenance_work_mem', setting: '65536', unit: 'kB', category: 'Resource Usage / Memory', short_desc: 'Sets the maximum memory to be used for maintenance operations.', source: 'configuration file' },
  { name: 'effective_cache_size', setting: '524288', unit: '8kB', category: 'Query Tuning / Planner Cost', short_desc: 'Sets the planner\'s assumption about the total size of the data caches.', source: 'configuration file' },
  { name: 'random_page_cost', setting: '4', unit: null, category: 'Query Tuning / Planner Cost', short_desc: 'Sets the planner\'s estimate of the cost of a nonsequentially fetched disk page.', source: 'default' },
  { name: 'autovacuum', setting: 'on', unit: null, category: 'Autovacuum', short_desc: 'Starts the autovacuum subprocess.', source: 'default' },
  { name: 'autovacuum_max_workers', setting: '3', unit: null, category: 'Autovacuum', short_desc: 'Sets the maximum number of simultaneously running autovacuum worker processes.', source: 'default' },
  { name: 'autovacuum_vacuum_scale_factor', setting: '0.2', unit: null, category: 'Autovacuum', short_desc: 'Number of tuple updates or deletes prior to vacuum as a fraction of reltuples.', source: 'default' },
  { name: 'checkpoint_timeout', setting: '300', unit: 's', category: 'Write-Ahead Log / Checkpoints', short_desc: 'Sets the maximum time between automatic WAL checkpoints.', source: 'default' },
  { name: 'wal_buffers', setting: '512', unit: '8kB', category: 'Write-Ahead Log / Settings', short_desc: 'Sets the number of disk-page buffers in shared memory for WAL.', source: 'configuration file' },
  { name: 'idle_in_transaction_session_timeout', setting: '0', unit: 'ms', category: 'Client Connection Defaults / Statement Behavior', short_desc: 'Sets the maximum allowed idle time between queries, when in a transaction.', source: 'default' },
  { name: 'statement_timeout', setting: '0', unit: 'ms', category: 'Client Connection Defaults / Statement Behavior', short_desc: 'Sets the maximum allowed duration of any statement.', source: 'default' },
  { name: 'shared_preload_libraries', setting: 'pg_stat_statements', unit: null, category: 'Customized Options', short_desc: 'Lists shared libraries to preload into server.', source: 'configuration file' },
  { name: 'track_io_timing', setting: 'off', unit: null, category: 'Statistics / Monitoring', short_desc: 'Collects timing statistics for database I/O activity.', source: 'default' },
];

const SCENARIO_META: Record<ScenarioId, { label: string; seed: number }> = {
  production: { label: 'Production Database Under Pressure', seed: 42 },
  contention: { label: 'Lock contention', seed: 7 },
  expensive: { label: 'Expensive queries', seed: 11 },
  regression: { label: 'Historical regression', seed: 13 },
  connections: { label: 'Connection exhaustion', seed: 17 },
  maintenance: { label: 'Table maintenance', seed: 19 },
  configuration: { label: 'Configuration investigation', seed: 23 },
  healthy: { label: 'Healthy database', seed: 29 },
};

export const SCENARIOS = SCENARIO_META;

function hashId(n: number): number {
  return 100000000000000 + ((n * 1103515245 + 12345) >>> 0) * 97;
}

export function generateWorld(scenario: ScenarioId): World {
  const meta = SCENARIO_META[scenario];
  const rng = mulberry32(meta.seed);
  const flags = flagsFor(scenario);

  const relations: Relation[] = TABLES.map((relname, i) => {
    const live = between(rng, 8_000, 4_200_000);
    let dead = Math.floor(live * (flags.bloat && relname === 'orders' ? 0.38 : flags.bloat ? 0.08 + rng() * 0.12 : 0.01 + rng() * 0.03));
    if (relname === 'events' && flags.bloat) dead = Math.floor(live * 0.22);
    const seq = flags.seqscans && (relname === 'orders' || relname === 'audit_log' || relname === 'events')
      ? between(rng, 80_000, 420_000)
      : between(rng, 20, 4_000);
    const idx = relname === 'orders' && flags.seqscans ? between(rng, 200, 900) : between(rng, 1_000, 90_000);
    return {
      nspname: 'public',
      relname,
      oid: 16400 + i,
      n_live_tup: live,
      n_dead_tup: dead,
      seq_scan: seq,
      idx_scan: idx,
      n_tup_ins: between(rng, 1_000, 800_000),
      n_tup_upd: between(rng, 100, 400_000),
      n_tup_del: between(rng, 10, 80_000),
      heap_blks_read: between(rng, 100, 90_000),
      heap_blks_hit: between(rng, 10_000, 4_000_000),
      size_bytes: live * between(rng, 180, 420) + dead * 80,
      last_vacuum: relname === 'orders' && flags.bloat ? iso(1800) : iso(between(rng, 40, 400)),
      last_analyze: iso(between(rng, 20, 200)),
      last_autovacuum: relname === 'orders' && flags.bloat ? iso(1600) : iso(between(rng, 30, 300)),
      autovacuum_enabled: !(flags.bloat && relname === 'audit_log'),
    };
  });

  const indexes: Index[] = [];
  relations.forEach((r, i) => {
    indexes.push({
      nspname: 'public',
      indexrelname: `${r.relname}_pkey`,
      relname: r.relname,
      oid: 18000 + i * 3,
      idx_scan: between(rng, 2_000, 200_000),
      idx_tup_read: between(rng, 5_000, 800_000),
      idx_tup_fetch: between(rng, 4_000, 700_000),
      size_bytes: between(rng, 1 << 20, 80 << 20),
      indisunique: true,
      indisprimary: true,
    });
    indexes.push({
      nspname: 'public',
      indexrelname: `idx_${r.relname}_updated_at`,
      relname: r.relname,
      oid: 18000 + i * 3 + 1,
      idx_scan: flags.unusedIdx && rng() > 0.7 ? between(rng, 0, 12) : between(rng, 80, 40_000),
      idx_tup_read: between(rng, 0, 90_000),
      idx_tup_fetch: between(rng, 0, 80_000),
      size_bytes: between(rng, 400_000, 20 << 20),
      indisunique: false,
      indisprimary: false,
    });
  });
  indexes.push({
    nspname: 'public',
    indexrelname: 'idx_orders_customer_status',
    relname: 'orders',
    oid: 19901,
    idx_scan: flags.seqscans ? 14 : 88_000,
    idx_tup_read: flags.seqscans ? 40 : 210_000,
    idx_tup_fetch: flags.seqscans ? 12 : 180_000,
    size_bytes: 48 << 20,
    indisunique: false,
    indisprimary: false,
  });

  const statements: Statement[] = [];
  QUERY_TEMPLATES.forEach((t, i) => {
    const hot = flags.expensive && (t.kind === 'seq' || t.kind === 'search' || t.kind === 'scan');
    const calls = hot ? between(rng, 40_000, 220_000) : between(rng, 80, 18_000);
    const mean = hot ? between(rng, 80, 420) + rng() * 40 : 0.4 + rng() * 12;
    const total = calls * mean;
    statements.push({
      queryid: t.id,
      userid: 16384,
      datname: 'shop',
      query: t.sql,
      calls,
      total_exec_time_ms: total,
      mean_exec_time_ms: mean,
      min_exec_time_ms: mean * 0.05,
      max_exec_time_ms: mean * (hot ? 18 : 6),
      stddev_exec_time_ms: mean * (hot ? 1.4 : 0.4),
      rows: calls * between(rng, 1, 40),
      shared_blks_hit: calls * between(rng, 10, 400),
      shared_blks_read: hot ? calls * between(rng, 20, 80) : calls * between(rng, 0, 4),
      temp_blks_read: flags.temp && t.kind === 'scan' ? calls * 12 : 0,
      temp_blks_written: flags.temp && t.kind === 'scan' ? calls * 14 : 0,
      wal_bytes: t.kind === 'write' || t.kind === 'hot' ? calls * between(rng, 200, 4000) : 0,
    });
    for (let k = 0; k < 7; k++) {
      const qid = hashId(i * 10 + k);
      const c = between(rng, 20, 4000);
      const m = 0.3 + rng() * 8;
      statements.push({
        queryid: qid,
        userid: 16384,
        datname: 'shop',
        query: `SELECT id FROM ${pick(rng, TABLES)} WHERE id = $1 /* fingerprint ${qid} */`,
        calls: c,
        total_exec_time_ms: c * m,
        mean_exec_time_ms: m,
        min_exec_time_ms: 0.05,
        max_exec_time_ms: m * 9,
        stddev_exec_time_ms: m * 0.5,
        rows: c,
        shared_blks_hit: c * 8,
        shared_blks_read: Math.floor(c * 0.2),
        temp_blks_read: 0,
        temp_blks_written: 0,
        wal_bytes: 0,
      });
    }
  });

  const sessions: Session[] = [];
  const rootPid = 4821;
  const waiters = [
    { pid: 4822, app: 'checkout-service', qid: 837465019283746, depth: 1, parent: 4821 },
    { pid: 4823, app: 'payment-service', qid: 650192837465019, depth: 1, parent: 4821 },
    { pid: 4824, app: 'order-service', qid: 746501928374650, depth: 1, parent: 4821 },
    { pid: 4831, app: 'checkout-service', qid: 192837465019283, depth: 2, parent: 4824 },
    { pid: 4832, app: 'inventory-worker', qid: 284756192837465, depth: 2, parent: 4824 },
  ];

  if (flags.locks) {
    sessions.push({
      pid: rootPid,
      datname: 'shop',
      usename: 'shop',
      application_name: 'admin-ui',
      client_addr: '10.2.4.18',
      backend_start: iso(90),
      xact_start: iso(46),
      query_start: iso(45),
      state: 'idle in transaction',
      wait_event_type: 'Client',
      wait_event: 'ClientRead',
      backend_type: 'client backend',
      query: 'UPDATE orders SET status = $1, updated_at = now() WHERE id = $2',
      queryid: 746501928374650,
      blocked_by: [],
      xact_age_s: 46 * 60,
      query_age_s: 12,
    });
    waiters.forEach((w) => {
      sessions.push({
        pid: w.pid,
        datname: 'shop',
        usename: 'shop',
        application_name: w.app,
        client_addr: `10.2.8.${w.pid % 200}`,
        backend_start: iso(30),
        xact_start: iso(12),
        query_start: iso(11),
        state: 'active',
        wait_event_type: 'Lock',
        wait_event: 'transactionid',
        backend_type: 'client backend',
        query: QUERY_TEMPLATES.find((t) => t.id === w.qid)?.sql ?? 'SELECT 1',
        queryid: w.qid,
        blocked_by: [w.parent],
        xact_age_s: 12 * 60,
        query_age_s: 11 * 60,
      });
    });
  }

  const targetSessions = flags.connections ? 196 : flags.healthy ? 24 : 178;
  let pid = 5000;
  while (sessions.length < targetSessions) {
    const app = pick(rng, APPS);
    const idleXact = flags.connections && rng() < 0.18;
    const active = rng() < 0.22;
    const st = QUERY_TEMPLATES[between(rng, 0, QUERY_TEMPLATES.length - 1)]!;
    const state = idleXact ? 'idle in transaction' : active ? 'active' : rng() < 0.7 ? 'idle' : 'idle in transaction';
    sessions.push({
      pid: pid++,
      datname: 'shop',
      usename: pick(rng, USERS),
      application_name: app,
      client_addr: `10.4.${between(rng, 1, 20)}.${between(rng, 2, 250)}`,
      backend_start: iso(between(rng, 5, 400)),
      xact_start: state === 'idle' ? null : iso(between(rng, 1, 40)),
      query_start: iso(between(rng, 0, 30)),
      state,
      wait_event_type: active && rng() < 0.3 ? 'IO' : state === 'idle' ? 'Client' : null,
      wait_event: active && rng() < 0.3 ? 'DataFileRead' : state === 'idle' ? 'ClientRead' : null,
      backend_type: app === 'pg_dump' ? 'client backend' : 'client backend',
      query: st.sql,
      queryid: st.id,
      blocked_by: [],
      xact_age_s: idleXact ? between(rng, 120, 1800) : between(rng, 0, 40),
      query_age_s: between(rng, 0, 20),
    });
  }

  const snapshots = Array.from({ length: 16 }, (_, i) => ({
    name: i < 8 ? `b${i}` : `c${i - 8}`,
    captured_at: iso((16 - i) * 45),
    scope: 'current_database',
  }));

  const deltas: SnapshotDelta[] = statements.slice(0, 24).map((s, i) => {
    const regress = flags.regression && (s.queryid === 564738291056473 || s.queryid === 918273645102938 || i < 6);
    const volume = flags.regression && s.queryid === 374650192837465;
    const baselineMean = regress ? s.mean_exec_time_ms / 2.4 : s.mean_exec_time_ms * (0.92 + rng() * 0.1);
    const baselineCalls = volume ? Math.floor(s.calls / 3.1) : Math.floor(s.calls * (0.85 + rng() * 0.2));
    return {
      queryid: s.queryid,
      query: s.query,
      baseline_calls: baselineCalls,
      current_calls: s.calls,
      baseline_mean_ms: baselineMean,
      current_mean_ms: s.mean_exec_time_ms,
      delta_status: 'VALID',
      classification: regress ? 'LATENCY_REGRESSION' : volume ? 'VOLUME_INCREASE' : 'STABLE',
    };
  });

  const findings = buildFindings(flags, relations, statements, sessions, deltas);
  const settings = SETTINGS_BASE.map((s) => ({ ...s }));
  if (flags.config) {
    const wm = settings.find((s) => s.name === 'work_mem');
    if (wm) wm.setting = '4096';
  }

  return {
    scenario,
    label: meta.label,
    postgres_version: 'PostgreSQL 17.11 on aarch64-apple-darwin, compiled by Apple clang',
    extension_version: '1.0.3',
    datname: 'shop',
    generated_at: iso(0),
    max_connections: 200,
    sessions,
    statements,
    relations,
    indexes,
    settings,
    findings,
    snapshots,
    deltas,
    notes: [
      'Simulated cluster. Not connected to a live PostgreSQL instance.',
      'pg_slow function results follow public 1.0.3 column shapes.',
      'The playground command `report` aggregates several sources; it is not a native SQL function.',
    ],
  };
}

type Flags = {
  locks: boolean;
  expensive: boolean;
  regression: boolean;
  connections: boolean;
  bloat: boolean;
  seqscans: boolean;
  temp: boolean;
  config: boolean;
  unusedIdx: boolean;
  healthy: boolean;
};

function flagsFor(s: ScenarioId): Flags {
  if (s === 'healthy') {
    return { locks: false, expensive: false, regression: false, connections: false, bloat: false, seqscans: false, temp: false, config: false, unusedIdx: false, healthy: true };
  }
  if (s === 'production') {
    return { locks: true, expensive: true, regression: true, connections: true, bloat: true, seqscans: true, temp: true, config: true, unusedIdx: true, healthy: false };
  }
  return {
    locks: s === 'contention',
    expensive: s === 'expensive',
    regression: s === 'regression',
    connections: s === 'connections',
    bloat: s === 'maintenance',
    seqscans: s === 'expensive' || s === 'maintenance',
    temp: s === 'expensive' || s === 'configuration',
    config: s === 'configuration',
    unusedIdx: s === 'maintenance',
    healthy: false,
  };
}

function buildFindings(
  flags: Flags,
  relations: Relation[],
  statements: Statement[],
  sessions: Session[],
  deltas: SnapshotDelta[],
): Finding[] {
  const out: Finding[] = [];

  const add = (f: Omit<Finding, 'source'> & { source?: Finding['source'] }) => {
    out.push({ source: 'pg_slow', ...f });
  };

  if (flags.locks) {
    add({
      finding_id: 'MULTI_LEVEL_BLOCKING_CHAIN:4821',
      finding_category: 'CONTENTION',
      investigation_priority: 'HIGH',
      title: 'Multi-level blocking chain',
      observation_status: 'DIRECTLY_OBSERVED',
      entity_type: 'backend',
      entity_id: '4821',
      supporting_evidence: 'root_pid=4821 idle in transaction xact_age=00:46:00 direct_blocked=3 transitive_blocked=5 longest_lock_wait=00:11:00 application=admin-ui queryid=746501928374650',
      possible_explanation: 'An idle-in-transaction holder on orders retains a row lock; checkout/payment/order backends wait, with a second hop under 4824.',
      investigation_steps: 'SELECT * FROM pg_slow_root_blockers(); SELECT * FROM pg_slow_blocking_tree(); inspect pg_stat_activity.pid=4821. Do not terminate from pg_slow.',
      diagnostic_functions: ['pg_slow_root_blockers', 'pg_slow_blocking_tree', 'pg_slow_blocking', 'pg_slow_transactions'],
      known_limitations: 'Lock graphs are point-in-time. pg_slow does not cancel or terminate sessions.',
      impact_metric_name: 'transitive_blocked',
      impact_metric_value: 5,
      impact_metric_unit: 'sessions',
    });
    add({
      finding_id: 'LONG_XACT:4821',
      finding_category: 'TRANSACTION',
      investigation_priority: 'HIGH',
      title: 'Idle transaction observed',
      observation_status: 'DIRECTLY_OBSERVED',
      entity_type: 'TRANSACTION',
      entity_id: 'pid=4821',
      supporting_evidence: 'pid=4821 state=idle in transaction xact_age=00:46:00 datname=shop signals=IDLE_IN_TRANSACTION,LONG_RUNNING_XACT',
      possible_explanation: 'Open transaction age is observed; application cause is not proven.',
      investigation_steps: 'SELECT * FROM pg_slow_transactions();',
      diagnostic_functions: ['pg_slow_transactions'],
      known_limitations: 'Point-in-time session view.',
      impact_metric_name: 'xact_age_seconds',
      impact_metric_value: 2760,
      impact_metric_unit: 's',
    });
    add({
      finding_id: 'ROOT_BLOCKER_OBSERVED:4821',
      finding_category: 'CONTENTION',
      investigation_priority: 'HIGH',
      title: 'Root blocker observed',
      observation_status: 'DIRECTLY_OBSERVED',
      entity_type: 'backend',
      entity_id: '4821',
      supporting_evidence: 'state=idle in transaction usename=shop application_name=admin-ui wait_event=ClientRead',
      possible_explanation: 'Client went idle while holding an open transaction that updated orders.',
      investigation_steps: 'Review the application transaction boundary. SELECT * FROM pg_slow_transactions();',
      diagnostic_functions: ['pg_slow_root_blockers', 'pg_slow_transactions'],
      known_limitations: 'Idle-in-transaction may be legitimate (admin tools). Do not auto-terminate.',
      impact_metric_name: 'xact_age_seconds',
      impact_metric_value: 2760,
      impact_metric_unit: 's',
    });
  }

  if (flags.expensive) {
    const top = [...statements].sort((a, b) => b.total_exec_time_ms - a.total_exec_time_ms)[0]!;
    add({
      finding_id: `HIGH_IMPACT_QUERY:${top.queryid}`,
      finding_category: 'STATEMENT',
      investigation_priority: 'HIGH',
      title: 'High impact query',
      observation_status: 'DIRECTLY_OBSERVED',
      entity_type: 'queryid',
      entity_id: String(top.queryid),
      supporting_evidence: `queryid=${top.queryid} calls=${top.calls} total_exec_time_ms=${top.total_exec_time_ms.toFixed(0)} mean_exec_time_ms=${top.mean_exec_time_ms.toFixed(1)} shared_blks_read=${top.shared_blks_read}`,
      possible_explanation: 'Cumulative total time is dominated by this fingerprint. Reads vs hits suggest buffer misses on the access path.',
      investigation_steps: 'SELECT * FROM pg_slow(20, 5); SELECT * FROM pg_slow_diagnose(queryid => ...);',
      diagnostic_functions: ['pg_slow', 'pg_slow_diagnose', 'pg_slow_summary'],
      known_limitations: 'pg_stat_statements totals are cumulative and may mix plan eras. Not causal proof.',
      impact_metric_name: 'total_exec_time_ms',
      impact_metric_value: top.total_exec_time_ms,
      impact_metric_unit: 'ms',
    });
    const search = statements.find((s) => s.queryid === 918273645102938);
    if (search) {
      add({
        finding_id: `HIGH_IMPACT_QUERY:${search.queryid}`,
        finding_category: 'STATEMENT',
        investigation_priority: 'MEDIUM',
        title: 'High impact query',
        observation_status: 'DIRECTLY_OBSERVED',
        entity_type: 'queryid',
        entity_id: String(search.queryid),
        supporting_evidence: `orders filter by customer_id+status; idx_orders_customer_status idx_scan=14 vs seq_scan high on public.orders`,
        possible_explanation: 'Supported hypothesis: planner is not using idx_orders_customer_status for this fingerprint. Correlation only.',
        investigation_steps: 'SELECT * FROM pg_slow_tables(); review seq_scan vs idx_scan on public.orders. EXPLAIN is outside pg_slow.',
        diagnostic_functions: ['pg_slow', 'pg_slow_tables', 'pg_slow_indexes'],
        known_limitations: 'Index scan counts are not proof the index is unused for this query. Do not DROP INDEX from pg_slow.',
        impact_metric_name: 'mean_exec_time_ms',
        impact_metric_value: search.mean_exec_time_ms,
        impact_metric_unit: 'ms',
      });
    }
  }

  if (flags.regression) {
    for (const d of deltas.filter((x) => x.classification === 'LATENCY_REGRESSION').slice(0, 3)) {
      add({
        finding_id: `HIGH_IMPACT_LATENCY_REGRESSION:${d.queryid}`,
        finding_category: 'WORKLOAD',
        investigation_priority: 'HIGH',
        title: 'High impact latency regression',
        observation_status: 'DIRECTLY_OBSERVED',
        entity_type: 'queryid',
        entity_id: String(d.queryid),
        supporting_evidence: `interval b0→b1 vs c0→c1 mean ${d.baseline_mean_ms.toFixed(1)}ms → ${d.current_mean_ms.toFixed(1)}ms (${(((d.current_mean_ms / d.baseline_mean_ms) - 1) * 100).toFixed(0)}%) calls ${d.baseline_calls} → ${d.current_calls} delta_status=VALID`,
        possible_explanation: 'Mean latency rose on a comparable window. Volume change is reported separately when present.',
        investigation_steps: 'SELECT * FROM pg_slow_regressions(); SELECT * FROM pg_slow_delta(\'b0\',\'b1\');',
        diagnostic_functions: ['pg_slow_regressions', 'pg_slow_delta', 'pg_slow_investigate'],
        known_limitations: 'Windows must be comparable. Reset/eviction would be UNCERTAIN/INCOMPARABLE.',
        impact_metric_name: 'mean_exec_time_ms',
        impact_metric_value: d.current_mean_ms,
        impact_metric_unit: 'ms',
      });
    }
    const vol = deltas.find((x) => x.classification === 'VOLUME_INCREASE');
    if (vol) {
      add({
        finding_id: `WORKLOAD_VOLUME_INCREASE:${vol.queryid}`,
        finding_category: 'WORKLOAD',
        investigation_priority: 'MEDIUM',
        title: 'Workload volume increase',
        observation_status: 'DIRECTLY_OBSERVED',
        entity_type: 'queryid',
        entity_id: String(vol.queryid),
        supporting_evidence: `calls ${vol.baseline_calls} → ${vol.current_calls}; mean ${vol.baseline_mean_ms.toFixed(1)} → ${vol.current_mean_ms.toFixed(1)} (not classified as latency regression)`,
        possible_explanation: 'More calls, similar mean. Capacity, not a per-call regression.',
        investigation_steps: 'SELECT * FROM pg_slow_investigate(mode => \'workload\', baseline_start => \'b0\', baseline_end => \'b1\', current_start => \'c0\', current_end => \'c1\');',
        diagnostic_functions: ['pg_slow_investigate', 'pg_slow_regressions'],
        known_limitations: 'Volume is not reported as latency regression.',
        impact_metric_name: 'delta_calls',
        impact_metric_value: vol.current_calls - vol.baseline_calls,
        impact_metric_unit: 'calls',
      });
    }
  }

  if (flags.connections) {
    const idle = sessions.filter((s) => s.state === 'idle in transaction').length;
    add({
      finding_id: 'CONNECTION_CAPACITY_PRESSURE',
      finding_category: 'CONNECTIONS',
      investigation_priority: idle > 25 ? 'HIGH' : 'MEDIUM',
      title: 'Connection utilization and idle-in-transaction sessions',
      observation_status: 'DIRECTLY_OBSERVED',
      entity_type: 'cluster',
      entity_id: 'shop',
      supporting_evidence: `sessions=${sessions.length} max_connections=200 idle_in_transaction=${idle} util=${((sessions.length / 200) * 100).toFixed(0)}% idle_in_transaction_session_timeout=0`,
      possible_explanation: 'Pool pressure plus open transactions. Timeout is 0 (disabled).',
      investigation_steps: 'SELECT * FROM pg_slow_connections(); SELECT * FROM pg_slow_transactions();',
      diagnostic_functions: ['pg_slow_connections', 'pg_slow_transactions', 'pg_slow_waits'],
      known_limitations: 'Host CPU/process table is not visible from PostgreSQL stats.',
      impact_metric_name: 'session_count',
      impact_metric_value: sessions.length,
      impact_metric_unit: 'sessions',
    });
  }

  if (flags.bloat) {
    const orders = relations.find((r) => r.relname === 'orders')!;
    const deadPct = (orders.n_dead_tup / (orders.n_live_tup + orders.n_dead_tup)) * 100;
    add({
      finding_id: 'VACUUM_TABLE:public.orders',
      finding_category: 'MAINTENANCE',
      investigation_priority: 'MEDIUM',
      title: 'Estimated vacuum threshold exceeded',
      observation_status: 'SUPPORTED_HYPOTHESIS',
      entity_type: 'relation',
      entity_id: 'public.orders',
      supporting_evidence: `n_live_tup=${orders.n_live_tup} n_dead_tup=${orders.n_dead_tup} dead_pct=${deadPct.toFixed(1)} last_autovacuum=${orders.last_autovacuum} signal=ESTIMATED_VACUUM_THRESHOLD_EXCEEDED`,
      possible_explanation: 'Dead tuple ratio is an investigative approximation, not physical bloat.',
      investigation_steps: 'SELECT * FROM pg_slow_vacuum(); SELECT * FROM pg_slow_structural(); Do not VACUUM from pg_slow.',
      diagnostic_functions: ['pg_slow_vacuum', 'pg_slow_tables', 'pg_slow_structural'],
      known_limitations: 'Dead-tuple ratio is NOT physical bloat percentage. Do not treat as VACUUM FULL mandate.',
      impact_metric_name: 'n_dead_tup',
      impact_metric_value: orders.n_dead_tup,
      impact_metric_unit: 'tuples',
    });
    const audit = relations.find((r) => r.relname === 'audit_log');
    if (audit && !audit.autovacuum_enabled) {
      add({
        finding_id: 'AUTOVACUUM_DISABLED:public.audit_log',
        finding_category: 'AUTOVACUUM',
        investigation_priority: 'HIGH',
        title: 'Table-level autovacuum override',
        observation_status: 'DIRECTLY_OBSERVED',
        entity_type: 'relation',
        entity_id: 'public.audit_log',
        supporting_evidence: 'reloption autovacuum_enabled=off on public.audit_log; cluster autovacuum=on',
        possible_explanation: 'Table override disables regular autovacuum (anti-wraparound still possible).',
        investigation_steps: 'SELECT * FROM pg_slow_config_report(); SELECT * FROM pg_slow_vacuum(); Do not ALTER SYSTEM from pg_slow.',
        diagnostic_functions: ['pg_slow_vacuum', 'pg_slow_config_report'],
        known_limitations: 'Disabled autovacuum does not stop anti-wraparound vacuum.',
        impact_metric_name: 'autovacuum_enabled',
        impact_metric_value: 0,
        impact_metric_unit: 'bool',
      });
    }
  }

  if (flags.temp) {
    const tmp = statements.find((s) => s.temp_blks_written > 0);
    if (tmp) {
      add({
        finding_id: `TEMP_BLOCK_ACTIVITY:${tmp.queryid}`,
        finding_category: 'RESOURCE',
        investigation_priority: 'MEDIUM',
        title: 'Temporary file activity observed',
        observation_status: 'DIRECTLY_OBSERVED',
        entity_type: 'queryid',
        entity_id: String(tmp.queryid),
        supporting_evidence: `queryid=${tmp.queryid} temp_blks_written=${tmp.temp_blks_written} temp_blks_read=${tmp.temp_blks_read} work_mem=4MB`,
        possible_explanation: 'Sort/hash spilled. work_mem is 4MB; this is correlation, not a tuning mandate.',
        investigation_steps: 'SELECT * FROM pg_slow(rank_by => \'temp\'); SELECT * FROM pg_slow_config();',
        diagnostic_functions: ['pg_slow', 'pg_slow_config'],
        known_limitations: 'Host disk saturation cannot always be inferred from PostgreSQL stats.',
        impact_metric_name: 'temp_blks_written',
        impact_metric_value: tmp.temp_blks_written,
        impact_metric_unit: 'blocks',
      });
    }
  }

  if (flags.config) {
    add({
      finding_id: 'IDLE_IN_TRANSACTION_TIMEOUT_DISABLED',
      finding_category: 'CONFIGURATION',
      investigation_priority: 'MEDIUM',
      title: 'idle_in_transaction_session_timeout is 0',
      observation_status: 'DIRECTLY_OBSERVED',
      entity_type: 'setting',
      entity_id: 'idle_in_transaction_session_timeout',
      supporting_evidence: 'idle_in_transaction_session_timeout=0; concurrent idle-in-transaction sessions observed',
      possible_explanation: 'No timeout to bound forgotten open transactions. Not a recommendation to set a specific value without workload review.',
      investigation_steps: 'SELECT * FROM pg_slow_config_report(); compare with pg_slow_transactions().',
      diagnostic_functions: ['pg_slow_config', 'pg_slow_config_report'],
      known_limitations: 'Allowlisted settings only. No ALTER SYSTEM helpers.',
      impact_metric_name: 'timeout_ms',
      impact_metric_value: 0,
      impact_metric_unit: 'ms',
    });
    add({
      finding_id: 'TRACK_IO_TIMING_OFF',
      finding_category: 'CONFIGURATION',
      investigation_priority: 'INFO',
      title: 'track_io_timing is off',
      observation_status: 'DIRECTLY_OBSERVED',
      entity_type: 'setting',
      entity_id: 'track_io_timing',
      supporting_evidence: 'track_io_timing=off; I/O wait hypotheses remain PARTIAL_EVIDENCE',
      possible_explanation: 'Statement I/O timing columns are unavailable. Enabling has its own cost.',
      investigation_steps: 'SELECT * FROM pg_slow_config();',
      diagnostic_functions: ['pg_slow_config'],
      known_limitations: 'Some metrics differ across PostgreSQL versions.',
      impact_metric_name: 'track_io_timing',
      impact_metric_value: 0,
      impact_metric_unit: 'bool',
    });
  }

  if (flags.healthy || out.length === 0) {
    add({
      finding_id: 'NO_SIGNIFICANT_SIGNAL_OBSERVED',
      finding_category: 'SUMMARY',
      investigation_priority: 'INFO',
      title: 'No significant signal observed',
      observation_status: 'DIRECTLY_OBSERVED',
      entity_type: 'database',
      entity_id: 'shop',
      supporting_evidence: 'incident mode: no CRITICAL/HIGH contention or horizon findings in this simulated window',
      possible_explanation: 'Absence of findings is not a health certification.',
      investigation_steps: 'SELECT * FROM pg_slow_investigate(mode => \'workload\'); optionally capture snapshots.',
      diagnostic_functions: ['pg_slow_investigate'],
      known_limitations: 'Point-in-time / stats-window read. Not continuous monitoring.',
      impact_metric_name: 'finding_count',
      impact_metric_value: 0,
      impact_metric_unit: 'findings',
    });
  }

  return out;
}

export { interval };
