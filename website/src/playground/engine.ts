import {
  asciiPct,
  bar,
  colorSql,
  esc,
  fmtBytes,
  fmtNum,
  kv,
  priorityTone,
  section,
  sep,
  span,
  table,
} from './format';
import type { ScenarioId, World } from './types';
import { SCENARIOS, generateWorld, interval } from './world';

export type ExecResult = {
  html: string;
  text: string;
  kind: 'ok' | 'error' | 'meta';
};

function strip(sql: string): string {
  return sql
    .replace(/--[^\n]*/g, '')
    .replace(/\/\*[\s\S]*?\*\//g, '')
    .replace(/\s+/g, ' ')
    .trim()
    .replace(/;+$/, '');
}

function parseLimit(sql: string, fallback = 100): number {
  const m = sql.match(/\blimit\s+(\d+)/i);
  return m ? Number(m[1]) : fallback;
}

function htmlToText(html: string): string {
  return html
    .replace(/<br\s*\/?>/gi, '\n')
    .replace(/<\/div>/gi, '\n')
    .replace(/<[^>]+>/g, '')
    .replace(/&amp;/g, '&')
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"');
}

function wrap(html: string, kind: ExecResult['kind'] = 'ok'): ExecResult {
  return { html, text: htmlToText(html), kind };
}

function err(msg: string): ExecResult {
  return wrap(span('err', `ERROR:  ${msg}`), 'error');
}

function fnName(sql: string): string | null {
  const m = sql.match(/\b(pg_slow(?:_\w+)?)\s*\(/i);
  return m ? m[1].toLowerCase() : null;
}

export type EngineState = {
  world: World;
  expanded: boolean;
  timing: boolean;
  lastSql: string;
};

export function createEngine(scenario: ScenarioId): EngineState {
  return { world: generateWorld(scenario), expanded: false, timing: false, lastSql: '' };
}

export function execute(state: EngineState, raw: string): ExecResult {
  const sql = strip(raw);
  if (!sql) return wrap(span('dim', ''), 'meta');
  state.lastSql = sql;
  const low = sql.toLowerCase();

  if (low === 'help' || low === '\\?') return wrap(helpText());
  if (low === 'clear' || low === '\\! clear') return wrap('__CLEAR__', 'meta');
  if (low === '\\x') {
    state.expanded = !state.expanded;
    return wrap(span('dim', `Expanded display is ${state.expanded ? 'on' : 'off'}.`));
  }
  if (low === '\\timing') {
    state.timing = !state.timing;
    return wrap(span('dim', `Timing is ${state.timing ? 'on' : 'off'}. Playground wall-clock only — not PostgreSQL execution.`));
  }
  if (low === '\\dx') return wrap(dx(state.world));
  if (low === '\\df' || low.startsWith('\\df ')) return wrap(df());
  if (low === '\\dt') return wrap(dt(state.world));
  if (low === '\\di') return wrap(di(state.world));
  if (low.startsWith('\\d ')) return err('playground describes only \\dt / \\di / \\dx / \\df');
  if (low === 'report' || low === '\\report') return wrap(fullReport(state.world));

  if (low === 'select version()' || low === 'select version ()') {
    return wrap(table(['version'], [[state.world.postgres_version]]));
  }

  const fn = fnName(sql);
  if (fn) return runPgSlow(state, fn, sql);

  if (/\bfrom\s+pg_stat_activity\b/i.test(sql)) return wrap(statActivity(state, sql));
  if (/\bfrom\s+pg_stat_statements\b/i.test(sql)) return wrap(statStatements(state, sql));
  if (/\bfrom\s+pg_stat_user_tables\b/i.test(sql)) return wrap(statTables(state, sql));
  if (/\bfrom\s+pg_stat_user_indexes\b/i.test(sql)) return wrap(statIndexes(state, sql));
  if (/\bfrom\s+pg_locks\b/i.test(sql)) return wrap(locks(state, sql));
  if (/\bfrom\s+pg_settings\b/i.test(sql)) return wrap(settings(state, sql));
  if (/\bpg_blocking_pids\s*\(/i.test(sql)) return wrap(blockingPids(state, sql));

  if (low.startsWith('scenario ') || low.startsWith('\\scenario ')) {
    return err('Use the scenario control above the terminal (not SQL).');
  }

  return err(
    `unsupported playground statement. This is not a PostgreSQL engine.\nHINT:  try report, SELECT * FROM pg_slow_investigate();, \\df, or help`,
  );
}

function helpText(): string {
  return [
    span('head', 'pg_slow playground — simulated cluster'),
    span('dim', 'Not a live database. Function results follow extension 1.0.3 shapes.'),
    '',
    span('kw', 'report') + span('dim', '     playground aggregator (not a PostgreSQL command)'),
    span('txt', 'SELECT * FROM pg_slow_investigate();'),
    span('txt', 'SELECT * FROM pg_slow();'),
    span('txt', 'SELECT * FROM pg_slow_root_blockers();'),
    span('txt', 'SELECT * FROM pg_slow_blocking_tree();'),
    span('txt', 'SELECT * FROM pg_slow_regressions();'),
    span('txt', 'SELECT pg_slow_report();'),
    span('txt', 'SELECT * FROM pg_stat_activity;'),
    span('dim', '\\dx  \\df  \\dt  \\di  \\x  \\timing  help  clear'),
    span('dim', 'Tab completes. Up/down history. Ctrl+L clear. Ctrl+C cancel.'),
  ].join('\n');
}

function dx(w: World): string {
  return table(
    ['Name', 'Version', 'Schema', 'Description'],
    [
      ['plpgsql', '1.0', 'pg_catalog', 'PL/pgSQL procedural language'],
      ['pg_stat_statements', '1.11', 'public', 'track planning and execution statistics of all SQL statements executed'],
      ['pg_slow', w.extension_version, 'public', 'PostgreSQL performance investigation and diagnostics toolkit'],
    ],
  );
}

function df(): string {
  const names = [
    'pg_slow', 'pg_slow_diagnose', 'pg_slow_summary',
    'pg_slow_snapshot', 'pg_slow_snapshots', 'pg_slow_delta', 'pg_slow_regressions',
    'pg_slow_blocking', 'pg_slow_blocking_tree', 'pg_slow_root_blockers', 'pg_slow_waits',
    'pg_slow_connections', 'pg_slow_transactions', 'pg_slow_incident',
    'pg_slow_tables', 'pg_slow_indexes', 'pg_slow_unused_indexes', 'pg_slow_vacuum',
    'pg_slow_structural', 'pg_slow_structural_summary',
    'pg_slow_config', 'pg_slow_config_summary', 'pg_slow_config_report',
    'pg_slow_config_autovacuum', 'pg_slow_config_planner',
    'pg_slow_investigate', 'pg_slow_investigation_summary', 'pg_slow_report',
  ];
  return table(
    ['Schema', 'Name', 'Result data type'],
    names.map((n) => ['public', n, 'SETOF record']),
  );
}

function dt(w: World): string {
  return table(
    ['Schema', 'Name', 'Type', 'Owner'],
    w.relations.map((r) => [r.nspname, r.relname, 'table', 'shop']),
  );
}

function di(w: World): string {
  const rows = w.indexes.slice(0, 40).map((i) => [i.nspname, i.indexrelname, 'index', 'shop']);
  return table(['Schema', 'Name', 'Type', 'Owner'], rows) + `\n${span('dim', `(${w.indexes.length} indexes, showing 40)`)}`;
}

function runPgSlow(state: EngineState, fn: string, sql: string): ExecResult {
  const w = state.world;
  const limit = parseLimit(sql, 50);
  const mode = (sql.match(/mode\s*=>\s*'(\w+)'/i) || sql.match(/mode\s*=\s*'(\w+)'/i))?.[1] ?? 'incident';

  if (fn === 'pg_slow_investigate') return wrap(investigate(w, mode, limit, /include_query_text\s*=>\s*true/i.test(sql)));
  if (fn === 'pg_slow_investigation_summary') return wrap(summary(w, mode));
  if (fn === 'pg_slow_report') return wrap(jsonReport(w, mode));
  if (fn === 'pg_slow') return wrap(pgSlowRank(w, sql, limit));
  if (fn === 'pg_slow_diagnose') return wrap(diagnose(w, sql));
  if (fn === 'pg_slow_summary') return wrap(stmtSummary(w));
  if (fn === 'pg_slow_root_blockers') return wrap(rootBlockers(w));
  if (fn === 'pg_slow_blocking_tree') return wrap(blockingTree(w));
  if (fn === 'pg_slow_blocking') return wrap(blocking(w));
  if (fn === 'pg_slow_transactions') return wrap(transactions(w));
  if (fn === 'pg_slow_connections') return wrap(connections(w));
  if (fn === 'pg_slow_waits') return wrap(waits(w));
  if (fn === 'pg_slow_incident') return wrap(investigate(w, 'incident', 20, false));
  if (fn === 'pg_slow_tables') return wrap(tables(w, limit));
  if (fn === 'pg_slow_indexes') return wrap(indexesOut(w, limit));
  if (fn === 'pg_slow_unused_indexes') return wrap(unusedIndexes(w));
  if (fn === 'pg_slow_vacuum') return wrap(vacuum(w));
  if (fn === 'pg_slow_structural') return wrap(structural(w, limit));
  if (fn === 'pg_slow_structural_summary') return wrap(structuralSummary(w));
  if (fn === 'pg_slow_snapshots') return wrap(snapshots(w));
  if (fn === 'pg_slow_snapshot') return wrap(span('ok', `NOTICE:  simulated capture skipped (playground is read-only)\n`) + snapshots(w));
  if (fn === 'pg_slow_delta' || fn === 'pg_slow_regressions') return wrap(regressions(w));
  if (
    fn === 'pg_slow_config' ||
    fn === 'pg_slow_config_report' ||
    fn === 'pg_slow_config_summary' ||
    fn === 'pg_slow_config_autovacuum' ||
    fn === 'pg_slow_config_planner'
  ) {
    return wrap(configOut(w));
  }
  if (fn === 'pg_slow_storage' || fn === 'pg_slow_prune_snapshots' || fn === 'pg_slow_delete_snapshot') {
    return wrap(span('dim', 'Snapshot lifecycle is not mutated in the playground (read-only simulation).'));
  }
  return err(`function ${fn}() is public in 1.0.3 but not simulated here. See \\df.`);
}

function investigate(w: World, mode: string, limit: number, includeQuery: boolean): string {
  let rows = w.findings;
  if (mode === 'incident') {
    rows = rows.filter((f) => ['CONTENTION', 'CONNECTIONS', 'VACUUM_HORIZON', 'SUMMARY'].includes(f.finding_category) || f.investigation_priority === 'HIGH' || f.finding_id.startsWith('MULTI_') || f.finding_id.startsWith('ROOT_') || f.finding_id === 'NO_SIGNIFICANT_SIGNAL_OBSERVED' || f.finding_category === 'CONNECTIONS');
  } else if (mode === 'workload') {
    rows = rows.filter((f) => ['STATEMENT', 'WORKLOAD', 'SUMMARY'].includes(f.finding_category));
  } else if (mode === 'maintenance') {
    rows = rows.filter((f) => ['MAINTENANCE', 'AUTOVACUUM', 'SUMMARY'].includes(f.finding_category));
  } else if (mode === 'configuration') {
    rows = rows.filter((f) => ['CONFIGURATION', 'RESOURCE', 'AUTOVACUUM', 'SUMMARY'].includes(f.finding_category));
  }
  if (rows.length === 0) rows = w.findings.filter((f) => f.finding_id === 'NO_SIGNIFICANT_SIGNAL_OBSERVED');
  rows = rows.slice(0, limit);

  const body = table(
    ['finding_id', 'priority', 'status', 'entity', 'title'],
    rows.map((f) => [f.finding_id.slice(0, 42), f.investigation_priority, f.observation_status, f.entity_id, f.title]),
    {
      tones: [
        () => 'id',
        (c) => priorityTone(c),
        () => 'dim',
        () => 'id',
        () => 'txt',
      ],
    },
  );

  const extra = rows
    .map((f) => {
      const q = includeQuery ? `\n  query: (redacted unless native visibility; playground shows fingerprints only)` : '';
      return [
        span('sep', '·'.repeat(72)),
        span('id', f.finding_id) + '  ' + span(priorityTone(f.investigation_priority), f.investigation_priority),
        span('dim', 'evidence  ') + f.supporting_evidence,
        span('dim', 'next      ') + f.investigation_steps,
        span('dim', 'limit     ') + f.known_limitations + q,
      ].join('\n');
    })
    .join('\n');

  return [
    span('dim', `pg_slow_investigate(mode => '${mode}')  — native-shaped rows  [${w.findings.filter((f) => f.source === 'pg_slow').length} findings in world]`),
    body,
    extra,
    span('dim', `(${rows.length} rows)`),
  ].join('\n');
}

function summary(w: World, mode: string): string {
  const c = (p: string) => w.findings.filter((f) => f.investigation_priority === p).length;
  return table(
    ['mode', 'critical', 'high', 'medium', 'info', 'scope'],
    [[mode, c('CRITICAL'), c('HIGH'), c('MEDIUM'), c('INFO'), 'current_database']],
  );
}

function jsonReport(w: World, mode: string): string {
  const payload = {
    schema_version: '1.0',
    extension_version: w.extension_version,
    postgres_version: w.postgres_version,
    generated_at: w.generated_at,
    investigation_mode: mode,
    scope: 'current_database',
    observation_window: { kind: 'point_in_time', at: w.generated_at },
    completeness: 'COMPLETE_FOR_SELECTED_MODE',
    summary: {
      finding_count: w.findings.length,
      highest_priority: w.findings.some((f) => f.investigation_priority === 'HIGH') ? 'HIGH' : 'INFO',
    },
    findings: w.findings.slice(0, 12).map((f) => ({
      finding_id: f.finding_id,
      investigation_priority: f.investigation_priority,
      title: f.title,
      observation_status: f.observation_status,
      entity_type: f.entity_type,
      entity_id: f.entity_id,
    })),
    limitations: [
      'Simulated playground payload matching schema_version 1.0 field names.',
      'Absence of findings is not health certification.',
    ],
  };
  return span('dim', 'pg_slow_report()  schema_version=1.0\n') + span('txt', JSON.stringify(payload, null, 2));
}

function pgSlowRank(w: World, sql: string, limit: number): string {
  const minCalls = Number(sql.match(/min_calls\s*=>\s*(\d+)/i)?.[1] ?? sql.match(/pg_slow\s*\(\s*\d+\s*,\s*(\d+)/)?.[1] ?? 5);
  const n = Number(sql.match(/pg_slow\s*\(\s*(\d+)/)?.[1] ?? limit);
  const rankTemp = /temp/i.test(sql);
  const rows = [...w.statements]
    .filter((s) => s.calls >= minCalls)
    .sort((a, b) => (rankTemp ? b.temp_blks_written - a.temp_blks_written : b.total_exec_time_ms - a.total_exec_time_ms))
    .slice(0, n);
  const tot = rows.reduce((a, s) => a + s.total_exec_time_ms, 0) || 1;
  return (
    span('dim', 'pg_slow() — classic total-time ranking (all databases in 1.x classic call)\n') +
    table(
      ['queryid', 'calls', 'total_ms', 'mean_ms', 'rows', 'share%', 'query'],
      rows.map((s) => [
        s.queryid,
        s.calls,
        s.total_exec_time_ms.toFixed(0),
        s.mean_exec_time_ms.toFixed(1),
        s.rows,
        ((s.total_exec_time_ms / tot) * 100).toFixed(1),
        s.query.slice(0, 64),
      ]),
      { align: ['r', 'r', 'r', 'r', 'r', 'r', 'l'] },
    )
  );
}

function diagnose(w: World, sql: string): string {
  const id = Number(sql.match(/(\d{6,})/)?.[1] ?? w.statements[0]?.queryid);
  const s = w.statements.find((x) => x.queryid === id) ?? w.statements[0]!;
  return kv([
    ['queryid', span('id', String(s.queryid))],
    ['calls', span('num', String(s.calls))],
    ['mean_exec_time_ms', span('num', s.mean_exec_time_ms.toFixed(2))],
    ['shared_blks_hit', span('num', String(s.shared_blks_hit))],
    ['shared_blks_read', span('num', String(s.shared_blks_read))],
    ['temp_blks_written', span('num', String(s.temp_blks_written))],
    ['query', ''],
  ]) + '\n' + colorSql(s.query);
}

function stmtSummary(w: World): string {
  const s = w.statements;
  const tot = s.reduce((a, x) => a + x.total_exec_time_ms, 0);
  return table(
    ['statements', 'calls', 'total_exec_time_ms', 'temp_blks_written'],
    [[s.length, s.reduce((a, x) => a + x.calls, 0), tot.toFixed(0), s.reduce((a, x) => a + x.temp_blks_written, 0)]],
  );
}

function rootBlockers(w: World): string {
  const roots = w.sessions.filter((s) => s.pid === 4821 && w.sessions.some((x) => x.blocked_by.includes(s.pid)));
  if (!roots.length) return span('dim', '(0 rows)');
  return table(
    ['blocking_pid', 'app', 'state', 'xact_age', 'direct', 'transitive', 'query'],
    roots.map((s) => {
      const direct = w.sessions.filter((x) => x.blocked_by.includes(s.pid)).length;
      const trans = w.sessions.filter((x) => x.blocked_by.length).length;
      return [s.pid, s.application_name, s.state, interval(s.xact_age_s), direct, trans, s.query.slice(0, 48)];
    }),
  );
}

function blockingTree(w: World): string {
  const wait = w.sessions.filter((s) => s.blocked_by.length);
  if (!wait.length) return span('dim', '(0 rows)  no blocking observed');
  return table(
    ['root_blocking_pid', 'blocking_pid', 'blocked_pid', 'chain_depth', 'blocking_path', 'classification', 'status'],
    wait.map((s) => {
      const depth = s.blocked_by[0] === 4824 ? 2 : 1;
      const path = depth === 2 ? '4821 > 4824 > ' + s.pid : '4821 > ' + s.pid;
      return [4821, s.blocked_by[0], s.pid, depth, path, depth >= 2 ? 'MULTI_LEVEL' : 'DIRECT', 'DIRECTLY_OBSERVED'];
    }),
  );
}

function blocking(w: World): string {
  const wait = w.sessions.filter((s) => s.blocked_by.length);
  if (!wait.length) return span('dim', '(0 rows)');
  return table(
    ['blocked_pid', 'blocked_app', 'blocking_pid', 'wait_event', 'query_age'],
    wait.map((s) => [s.pid, s.application_name, s.blocked_by.join(','), s.wait_event, interval(s.query_age_s)]),
  );
}

function transactions(w: World): string {
  const rows = [...w.sessions]
    .filter((s) => s.state !== 'idle')
    .sort((a, b) => b.xact_age_s - a.xact_age_s)
    .slice(0, 25);
  return table(
    ['pid', 'app', 'state', 'xact_age', 'query_age', 'wait_event', 'query'],
    rows.map((s) => [s.pid, s.application_name, s.state, interval(s.xact_age_s), interval(s.query_age_s), s.wait_event ?? '', s.query.slice(0, 42)]),
  );
}

function connections(w: World): string {
  const byState: Record<string, number> = {};
  const byApp: Record<string, number> = {};
  w.sessions.forEach((s) => {
    byState[s.state] = (byState[s.state] ?? 0) + 1;
    byApp[s.application_name] = (byApp[s.application_name] ?? 0) + 1;
  });
  const util = (w.sessions.length / w.max_connections) * 100;
  return [
    kv([
      ['sessions', span('num', String(w.sessions.length))],
      ['max_connections', span('num', String(w.max_connections))],
      ['utilization', `${util.toFixed(1)}%  ${bar(util)}`],
    ]),
    '',
    table(['state', 'count'], Object.entries(byState).map(([k, v]) => [k, v])),
    '',
    table(['application_name', 'count'], Object.entries(byApp).sort((a, b) => b[1] - a[1]).map(([k, v]) => [k, v])),
  ].join('\n');
}

function waits(w: World): string {
  const m = new Map<string, number>();
  w.sessions.forEach((s) => {
    const k = `${s.wait_event_type ?? '-'}/${s.wait_event ?? '-'}`;
    m.set(k, (m.get(k) ?? 0) + 1);
  });
  return table(['wait_event', 'sessions'], [...m.entries()].sort((a, b) => b[1] - a[1]).map(([k, v]) => [k, v]));
}

function tables(w: World, limit: number): string {
  const rows = [...w.relations]
    .sort((a, b) => b.n_dead_tup - a.n_dead_tup)
    .slice(0, limit);
  return table(
    ['schema', 'rel', 'live', 'dead', 'dead%', 'seq_scan', 'idx_scan', 'size'],
    rows.map((r) => [
      r.nspname,
      r.relname,
      r.n_live_tup,
      r.n_dead_tup,
      ((r.n_dead_tup / (r.n_live_tup + r.n_dead_tup)) * 100).toFixed(1),
      r.seq_scan,
      r.idx_scan,
      fmtBytes(r.size_bytes),
    ]),
    { align: ['l', 'l', 'r', 'r', 'r', 'r', 'r', 'r'] },
  );
}

function indexesOut(w: World, limit: number): string {
  return table(
    ['schema', 'index', 'table', 'scans', 'size', 'unique'],
    w.indexes.slice(0, limit).map((i) => [
      i.nspname,
      i.indexrelname,
      i.relname,
      i.idx_scan,
      fmtBytes(i.size_bytes),
      i.indisunique ? 't' : 'f',
    ]),
    { align: ['l', 'l', 'l', 'r', 'r', 'l'] },
  );
}

function unusedIndexes(w: World): string {
  const low = w.indexes.filter((i) => !i.indisprimary && i.idx_scan < 20);
  return (
    span('dim', 'Low idx_scan is not proof an index is unnecessary. Do not DROP INDEX from pg_slow.\n') +
    table(
      ['index', 'table', 'idx_scan', 'size', 'observation_status'],
      low.slice(0, 20).map((i) => [i.indexrelname, i.relname, i.idx_scan, fmtBytes(i.size_bytes), 'INSUFFICIENT_EVIDENCE']),
    )
  );
}

function vacuum(w: World): string {
  const rows = w.relations
    .map((r) => ({ r, pct: r.n_dead_tup / (r.n_live_tup + r.n_dead_tup) }))
    .sort((a, b) => b.pct - a.pct)
    .slice(0, 15);
  return table(
    ['rel', 'dead%', 'n_dead_tup', 'last_autovacuum', 'autovacuum', 'signal'],
    rows.map(({ r, pct }) => [
      r.relname,
      (pct * 100).toFixed(1),
      r.n_dead_tup,
      r.last_autovacuum ?? 'NULL',
      r.autovacuum_enabled ? 'on' : 'off',
      pct > 0.2 ? 'ESTIMATED_VACUUM_THRESHOLD_EXCEEDED' : '',
    ]),
  );
}

function structural(w: World, limit: number): string {
  const rels = [...w.relations].sort((a, b) => b.seq_scan - a.seq_scan).slice(0, limit);
  return table(
    ['object_type', 'object_name', 'signal', 'priority', 'evidence', 'status'],
    rels.map((r) => [
      'table',
      r.relname,
      r.seq_scan > 50_000 ? 'HIGH_SEQ_SCAN' : r.n_dead_tup / r.n_live_tup > 0.2 ? 'DEAD_TUPLES' : 'OK',
      r.seq_scan > 50_000 ? 'MEDIUM' : 'INFO',
      `seq_scan=${r.seq_scan} idx_scan=${r.idx_scan}`,
      'DIRECTLY_OBSERVED',
    ]),
  );
}

function structuralSummary(w: World): string {
  return table(
    ['user_tables', 'physical_indexes', 'total_live_tup', 'total_dead_tup', 'vacuum_candidates'],
    [[
      w.relations.length,
      w.indexes.length,
      w.relations.reduce((a, r) => a + r.n_live_tup, 0),
      w.relations.reduce((a, r) => a + r.n_dead_tup, 0),
      w.relations.filter((r) => r.n_dead_tup / (r.n_live_tup + r.n_dead_tup) > 0.15).length,
    ]],
  );
}

function snapshots(w: World): string {
  return table(
    ['snapshot_name', 'captured_at', 'scope'],
    w.snapshots.map((s) => [s.name, s.captured_at, s.scope]),
  );
}

function regressions(w: World): string {
  return table(
    ['queryid', 'class', 'base_calls', 'curr_calls', 'base_mean', 'curr_mean', 'Δ mean', 'status'],
    w.deltas.slice(0, 16).map((d) => [
      d.queryid,
      d.classification,
      d.baseline_calls,
      d.current_calls,
      d.baseline_mean_ms.toFixed(1),
      d.current_mean_ms.toFixed(1),
      `${(((d.current_mean_ms / d.baseline_mean_ms) - 1) * 100).toFixed(0)}%`,
      d.delta_status,
    ]),
    { align: ['r', 'l', 'r', 'r', 'r', 'r', 'r', 'l'] },
  );
}

function configOut(w: World): string {
  return (
    span('dim', 'pg_slow_config* — allowlisted settings. No ALTER SYSTEM.\n') +
    table(
      ['name', 'setting', 'unit', 'source'],
      w.settings.map((s) => [s.name, s.setting, s.unit ?? '', s.source]),
    )
  );
}

function statActivity(state: EngineState, sql: string): string {
  const limit = parseLimit(sql, 40);
  let rows = [...state.world.sessions];
  const st = sql.match(/state\s*=\s*'([^']+)'/i);
  if (st) rows = rows.filter((s) => s.state === st[1]);
  rows = rows.slice(0, limit);
  return (
    span('dim', 'pg_stat_activity — simulated native view\n') +
    table(
      ['pid', 'usename', 'app', 'state', 'wait_event', 'query'],
      rows.map((s) => [s.pid, s.usename, s.application_name, s.state, s.wait_event ?? '', s.query.slice(0, 50)]),
    ) + `\n${span('dim', `(${rows.length} rows, ${state.world.sessions.length} sessions)`)}`
  );
}

function statStatements(state: EngineState, sql: string): string {
  const limit = parseLimit(sql, 20);
  const rows = [...state.world.statements].sort((a, b) => b.total_exec_time_ms - a.total_exec_time_ms).slice(0, limit);
  return (
    span('dim', 'pg_stat_statements — simulated native view\n') +
    table(
      ['queryid', 'calls', 'total_exec_time', 'mean', 'shared_blks_read', 'temp_blks_written'],
      rows.map((s) => [s.queryid, s.calls, s.total_exec_time_ms.toFixed(0), s.mean_exec_time_ms.toFixed(1), s.shared_blks_read, s.temp_blks_written]),
      { align: ['r', 'r', 'r', 'r', 'r', 'r'] },
    )
  );
}

function statTables(state: EngineState, sql: string): string {
  return span('dim', 'pg_stat_user_tables — simulated native view\n') + tables(state.world, parseLimit(sql, 30));
}

function statIndexes(state: EngineState, sql: string): string {
  return span('dim', 'pg_stat_user_indexes — simulated native view\n') + indexesOut(state.world, parseLimit(sql, 30));
}

function locks(state: EngineState, _sql: string): string {
  const wait = state.world.sessions.filter((s) => s.blocked_by.length);
  const rows: Array<Array<string | number>> = [];
  if (wait.length) {
    rows.push([4821, 'shop', 'transactionid', 'ExclusiveLock', 't', 'idle in transaction']);
    wait.forEach((s) => rows.push([s.pid, 'shop', 'transactionid', 'ShareLock', 'f', s.application_name]));
  }
  if (!rows.length) return span('dim', '(0 rows)');
  return table(['pid', 'datname', 'locktype', 'mode', 'granted', 'note'], rows);
}

function settings(state: EngineState, sql: string): string {
  let rows = state.world.settings;
  const name = sql.match(/name\s*=\s*'([^']+)'/i);
  if (name) rows = rows.filter((s) => s.name === name[1]);
  return table(['name', 'setting', 'unit', 'short_desc'], rows.map((s) => [s.name, s.setting, s.unit ?? '', s.short_desc.slice(0, 48)]));
}

function blockingPids(state: EngineState, sql: string): string {
  const pid = Number(sql.match(/(\d{3,})/)?.[1] ?? 0);
  const s = state.world.sessions.find((x) => x.pid === pid);
  const arr = s?.blocked_by?.length ? `{${s.blocked_by.join(',')}}` : '{}';
  return table(['pg_blocking_pids'], [[arr]]) + '\n' + span('dim', 'native helper — simulated');
}

function runBtn(sql: string): string {
  return `<button type="button" class="term-run" data-run="${esc(sql)}">${span('kw', sql)}</button>`;
}

function wrapSec(id: string, title: string, body: string): string {
  return [
    `<div class="term-sec" data-sec="${id}">`,
    `<div class="term-sec-bar">${section(id, title)}  <button type="button" class="term-fold" data-fold>fold</button>  <button type="button" class="term-copy-sec" data-copy-sec>copy</button></div>`,
    `<div class="term-sec-body">${body}</div>`,
    `</div>`,
  ].join('\n');
}

export function fullReport(w: World): string {
  const parts: string[] = [];
  const push = (s: string) => parts.push(s);
  const sec = (id: string, title: string, lines: string[]) => parts.push(wrapSec(id, title, lines.join('\n')));

  push(span('dim', '╔══════════════════════════════════════════════════════════════════════════════╗'));
  push(span('head', '║  PLAYGROUND REPORT — not a native PostgreSQL / pg_slow command              ║'));
  push(span('dim', '╚══════════════════════════════════════════════════════════════════════════════╝'));
  push(span('dim', 'Aggregates simulated pg_slow_* results and native views. Simulated cluster.'));
  push(span('dim', `Scenario: ${w.label}   generated_at: ${w.generated_at}`));

  sec('00', 'ENVIRONMENT', [
    kv([
    ['postgres', w.postgres_version.slice(0, 64)],
    ['pg_slow', w.extension_version],
    ['database', w.datname],
    ['workload', 'e-commerce (orders, payments, inventory, search)'],
    ['observation', 'point-in-time simulated stats window'],
    ['sessions', String(w.sessions.length)],
    ['fingerprints', String(w.statements.length)],
    ['relations', String(w.relations.length)],
    ['indexes', String(w.indexes.length)],
    ['snapshots', String(w.snapshots.length)],
  ]),
  ]);

  const pri = (p: string) => w.findings.filter((f) => f.investigation_priority === p).length;
  sec('01', 'INVESTIGATION SUMMARY', [
    kv([
    ['findings', String(w.findings.filter((f) => f.finding_id !== 'NO_SIGNIFICANT_SIGNAL_OBSERVED').length)],
    ['HIGH', span('hi', String(pri('HIGH')))],
    ['MEDIUM', span('med', String(pri('MEDIUM')))],
    ['INFO', span('lo', String(pri('INFO')))],
    ['blocked sessions', String(w.sessions.filter((s) => s.blocked_by.length).length)],
    ['idle in transaction', String(w.sessions.filter((s) => s.state === 'idle in transaction').length)],
    ['connection util', `${((w.sessions.length / w.max_connections) * 100).toFixed(0)}%  ${bar((w.sessions.length / w.max_connections) * 100)}`],
  ]),
  ]);

  sec('02', 'FINDINGS OVERVIEW   [source: pg_slow_investigate]', [
    table(
    ['code', 'sev', 'category', 'object', 'status', 'metric'],
    w.findings.map((f) => [
      f.finding_id.slice(0, 40),
      f.investigation_priority,
      f.finding_category,
      f.entity_id.slice(0, 28),
      f.observation_status,
      `${f.impact_metric_name}=${fmtNum(f.impact_metric_value)}`,
    ]),
    { tones: [() => 'id', (c) => priorityTone(c), () => 'dim', () => 'id', () => 'dim', () => 'num'] },
  ),
  ]);

  const ranked = [...w.statements].sort((a, b) => b.total_exec_time_ms - a.total_exec_time_ms);
  const tot = ranked.reduce((a, s) => a + s.total_exec_time_ms, 0) || 1;
  sec('03', 'QUERY PERFORMANCE   [source: pg_slow / pg_stat_statements]', [
    table(
    ['#', 'queryid', 'calls', 'total_ms', 'mean', 'min', 'max', 'σ', 'rows', 'hit', 'read', 'tempW', 'share'],
    ranked.slice(0, 20).map((s, i) => [
      i + 1,
      s.queryid,
      s.calls,
      s.total_exec_time_ms.toFixed(0),
      s.mean_exec_time_ms.toFixed(1),
      s.min_exec_time_ms.toFixed(1),
      s.max_exec_time_ms.toFixed(0),
      s.stddev_exec_time_ms.toFixed(1),
      s.rows,
      s.shared_blks_hit,
      s.shared_blks_read,
      s.temp_blks_written,
      `${((s.total_exec_time_ms / tot) * 100).toFixed(1)}%`,
    ]),
    { align: ['r', 'r', 'r', 'r', 'r', 'r', 'r', 'r', 'r', 'r', 'r', 'r', 'r'] },
  ),
    '',
    span('dim', 'Selected fingerprints — expand for full SQL:'),
    ...ranked.slice(0, 8).map((s, i) =>
      `<details class="term-sql"><summary>${span('sep', `q${i + 1}`)}  ${span('id', String(s.queryid))}  mean=${s.mean_exec_time_ms.toFixed(1)}ms  calls=${s.calls}</summary>${colorSql(s.query)}</details>`,
    ),
  ]);

  sec('04', 'BLOCKING TRANSACTIONS   [source: pg_slow_root_blockers / pg_slow_blocking_tree]', [
    blockingTreeAscii(w),
    '',
    blocking(w),
    '',
    rootBlockers(w),
  ]);

  sec('05', 'ACTIVE TRANSACTIONS   [source: pg_slow_transactions / pg_stat_activity]', [transactions(w)]);

  sec('06', 'RELATION STATISTICS   [source: pg_slow_tables / pg_stat_user_tables]', [tables(w, 24)]);

  const low = w.indexes.filter((i) => !i.indisprimary && i.idx_scan < 20);
  sec('07', 'INDEX OBSERVATIONS   [source: pg_slow_indexes]', [
    span('dim', 'Low idx_scan ≠ unused. Do not DROP INDEX from pg_slow.'),
    indexesOut(w, 24),
    low.length ? span('med', `NOTE  ${low.length} secondary indexes have idx_scan < 20 — status INSUFFICIENT_EVIDENCE`) : '',
  ]);

  sec('08', 'HISTORICAL REGRESSION   [source: pg_slow_regressions]  windows b0–b1 vs c0–c1', [
    span('dim', `snapshots: ${w.snapshots.map((s) => s.name).join(', ')}`),
    ...w.deltas.slice(0, 12).map((d) => {
      const pct = ((d.current_mean_ms / d.baseline_mean_ms) - 1) * 100;
      return `${span('id', String(d.queryid))}  ${d.classification.padEnd(20)}  mean ${d.baseline_mean_ms.toFixed(1)} → ${d.current_mean_ms.toFixed(1)}  ${asciiPct(pct)}  calls ${d.baseline_calls} → ${d.current_calls}  ${span('dim', d.delta_status)}`;
    }),
  ]);

  sec('09', 'CONNECTION ANALYSIS   [source: pg_slow_connections]', [connections(w)]);

  sec('10', 'CONFIGURATION OBSERVATIONS   [source: pg_slow_config_report]', [
    span('dim', 'Allowlisted settings correlated with this workload. Not universal tuning advice.'),
    configOut(w),
  ]);

  sec('11', 'EVIDENCE LEDGER', w.findings.flatMap((f) => [
    span('sep', '·'.repeat(78)),
    `${span('id', f.finding_id)}  ${span(priorityTone(f.investigation_priority), f.investigation_priority)}  ${span('dim', f.observation_status)}`,
    span('dim', 'source     ') + 'pg_slow (simulated result shape)',
    span('dim', 'evidence   ') + f.supporting_evidence,
    span('dim', 'explain    ') + f.possible_explanation,
    span('dim', 'functions  ') + f.diagnostic_functions.join(', '),
    span('dim', 'limits     ') + f.known_limitations,
  ]));

  const next: Array<[string, string]> = [
    ['SELECT * FROM pg_slow_root_blockers();', 'Root holder identity and waiters'],
    ['SELECT * FROM pg_slow_blocking_tree();', 'Chain depth / MULTI_LEVEL classification'],
    ['SELECT * FROM pg_slow(20, 5);', 'Total-time ranking'],
    ['SELECT * FROM pg_slow_regressions();', 'Latency vs volume on snapshot intervals'],
    ['SELECT * FROM pg_slow_vacuum();', 'Dead tuples / autovacuum signals'],
    ['SELECT * FROM pg_slow_config_report();', 'Allowlisted settings with evidence'],
    ['SELECT * FROM pg_stat_activity WHERE state = \'idle in transaction\';', 'Native session list'],
    ['SELECT * FROM pg_slow_investigate(mode => \'full\');', 'Highest-cost combined mode'],
  ];
  sec('12', 'RECOMMENDED NEXT INVESTIGATIONS   (click a command to execute)', [
    span('dim', 'Playground convenience — these are read-only simulated statements.'),
    ...next.flatMap((n, i) => [
      `${span('num', String(i + 1).padStart(2, '0'))}  ${runBtn(n[0])}`,
      `    ${span('dim', n[1])}`,
    ]),
  ]);

  sec('13', 'INVESTIGATION COMPLETION', [
    span('dim', 'End of playground report. No PostgreSQL execution occurred.'),
    span('dim', `World: ${w.sessions.length} sessions, ${w.statements.length} fingerprints, ${w.relations.length} relations, ${w.findings.length} findings.`),
    span('dim', 'Run individual pg_slow_* commands for native-shaped result sets.'),
    sep(),
  ]);

  return parts.join('\n');
}

function blockingTreeAscii(w: World): string {
  const wait = w.sessions.filter((s) => s.blocked_by.length);
  if (!wait.length) return span('dim', '(no blocking tree)');
  const root = w.sessions.find((s) => s.pid === 4821);
  const lines = [
    span('hi', `PID 4821 [ROOT BLOCKER]`) + span('dim', `  ${root?.state ?? ''}  ${root?.application_name ?? ''}  xact_age=${interval(root?.xact_age_s ?? 0)}`),
    span('dim', `query  `) + colorSql(root?.query ?? ''),
  ];
  const d1 = wait.filter((s) => s.blocked_by[0] === 4821);
  const d2 = wait.filter((s) => s.blocked_by[0] !== 4821);
  d1.forEach((s, i) => {
    const last = i === d1.length - 1 && d2.length === 0;
    const branch = last ? '└──' : '├──';
    lines.push(`${span('sep', branch)} ${span('id', 'PID ' + s.pid)} ${span('txt', '[' + s.application_name + ']')} ${span('med', s.wait_event ?? '')}`);
    if (s.pid === 4824) {
      d2.forEach((c, j) => {
        const end = j === d2.length - 1;
        lines.push(`${span('sep', last ? '    ' : '│   ')}${span('sep', end ? '└──' : '├──')} ${span('id', 'PID ' + c.pid)} ${span('txt', '[' + c.application_name + ']')}`);
      });
    }
  });
  return lines.join('\n');
}

export const COMMANDS = [
  'report',
  'help',
  'SELECT * FROM pg_slow_investigate();',
  'SELECT * FROM pg_slow_investigate(mode => \'workload\');',
  'SELECT * FROM pg_slow_investigate(mode => \'full\');',
  'SELECT * FROM pg_slow();',
  'SELECT * FROM pg_slow(20, 5);',
  'SELECT * FROM pg_slow_root_blockers();',
  'SELECT * FROM pg_slow_blocking_tree();',
  'SELECT * FROM pg_slow_blocking();',
  'SELECT * FROM pg_slow_transactions();',
  'SELECT * FROM pg_slow_connections();',
  'SELECT * FROM pg_slow_waits();',
  'SELECT * FROM pg_slow_tables();',
  'SELECT * FROM pg_slow_indexes();',
  'SELECT * FROM pg_slow_unused_indexes();',
  'SELECT * FROM pg_slow_vacuum();',
  'SELECT * FROM pg_slow_structural();',
  'SELECT * FROM pg_slow_structural_summary();',
  'SELECT * FROM pg_slow_regressions();',
  'SELECT * FROM pg_slow_snapshots();',
  'SELECT * FROM pg_slow_config_report();',
  'SELECT * FROM pg_slow_config_autovacuum();',
  'SELECT * FROM pg_slow_config_planner();',
  'SELECT pg_slow_report();',
  'SELECT * FROM pg_slow_investigation_summary();',
  'SELECT version();',
  'SELECT * FROM pg_stat_activity;',
  'SELECT * FROM pg_stat_activity WHERE state = \'idle in transaction\';',
  'SELECT * FROM pg_stat_statements;',
  'SELECT * FROM pg_stat_user_tables;',
  'SELECT * FROM pg_stat_user_indexes;',
  'SELECT * FROM pg_locks;',
  'SELECT * FROM pg_settings;',
  'SELECT pg_blocking_pids(4822);',
  '\\dx',
  '\\df',
  '\\dt',
  '\\di',
  '\\x',
  '\\timing',
  'clear',
];

export { SCENARIOS };
