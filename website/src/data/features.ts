export type Feature = {
  id: string;
  title: string;
  description: string;
  api: string[];
  example?: string;
  exampleCaption?: string;
  accent: 'emerald' | 'cyan' | 'amber' | 'slate';
};

export const features: Feature[] = [
  {
    id: 'investigate',
    title: 'Unified investigation',
    description:
      'Prioritized findings with supporting evidence and follow-up steps. Modes: incident (default, low cost), workload, maintenance, configuration, and full (explicit, highest cost).',
    api: ['pg_slow_investigate()', 'pg_slow_investigation_summary()', 'pg_slow_report()'],
    example: `SELECT finding_id, investigation_priority, title, observation_status
FROM pg_slow_investigate();`,
    exampleCaption: 'Incident mode (default)',
    accent: 'emerald',
  },
  {
    id: 'ranking',
    title: 'Query performance ranking',
    description:
      'Total-time ranking and per-query signals over pg_stat_statements. Classic pg_slow() ranks by total execution time; diagnose and summary helpers surface impact.',
    api: ['pg_slow()', 'pg_slow_diagnose()', 'pg_slow_summary()'],
    example: `SELECT * FROM pg_slow(10, 5);`,
    exampleCaption: 'Top 10 by total time, min 5 calls',
    accent: 'cyan',
  },
  {
    id: 'snapshots',
    title: 'Historical regressions',
    description:
      'Manual snapshot intervals separate latency regressions from volume increases. Incomparable windows are reported as UNCERTAIN / INCOMPARABLE—not invented.',
    api: [
      'pg_slow_snapshot()',
      'pg_slow_delta()',
      'pg_slow_regressions()',
      'pg_slow_prune_snapshots()',
    ],
    example: `SELECT pg_slow_snapshot('b0');
-- baseline workload
SELECT pg_slow_snapshot('b1');
SELECT * FROM pg_slow_investigate(
  mode => 'workload',
  baseline_start => 'b0', baseline_end => 'b1',
  current_start => 'c0', current_end => 'c1'
);`,
    exampleCaption: 'Explicit capture; EXECUTE grant required',
    accent: 'amber',
  },
  {
    id: 'contention',
    title: 'Lock contention',
    description:
      'Live blockers, wait graphs, long transactions, and root-blocker analysis. Points to investigation APIs—does not terminate sessions.',
    api: [
      'pg_slow_root_blockers()',
      'pg_slow_blocking_tree()',
      'pg_slow_blocking()',
      'pg_slow_transactions()',
    ],
    example: `SELECT * FROM pg_slow_root_blockers();
SELECT * FROM pg_slow_blocking_tree();`,
    exampleCaption: 'Verified contention path in regression tests',
    accent: 'emerald',
  },
  {
    id: 'structural',
    title: 'Structural health',
    description:
      'Index, table, and vacuum catalog observations. No DROP INDEX, VACUUM, ANALYZE, or REINDEX wrappers—observations only.',
    api: [
      'pg_slow_structural()',
      'pg_slow_vacuum()',
      'pg_slow_indexes()',
      'pg_slow_unused_indexes()',
    ],
    accent: 'cyan',
  },
  {
    id: 'config',
    title: 'Configuration signals',
    description:
      'Allowlisted settings correlated with evidence. Sensitive parameters excluded. No ALTER SYSTEM, reload, or restart helpers.',
    api: ['pg_slow_config_report()', 'pg_slow_config()', 'pg_slow_config_summary()'],
    accent: 'slate',
  },
  {
    id: 'json',
    title: 'Machine-readable reports',
    description:
      'JSON investigation contract with schema_version 1.0. Required fields include summary, findings, completeness, and limitations.',
    api: ['pg_slow_report()'],
    example: `SELECT jsonb_pretty(pg_slow_report(mode => 'incident'));`,
    exampleCaption: 'Frozen for 1.x consumers',
    accent: 'amber',
  },
];

export const architecturePoints = [
  {
    title: 'Pure SQL / PL/pgSQL',
    body: 'No C extension, no background worker, no external collector. Installs via PGXS like other contrib-style extensions.',
  },
  {
    title: 'Reads PostgreSQL observations',
    body: 'Correlates live contention and sessions, statement ranking (pg_stat_statements), structural and vacuum catalogs, allowlisted configuration, and optional historical snapshots.',
  },
  {
    title: 'Evidence correlation',
    body: 'Produces prioritized SQL findings and a JSON report. Absence of findings yields NO_SIGNIFICANT_SIGNAL_OBSERVED—not a health certification.',
  },
  {
    title: 'Security model',
    body: 'Diagnostics are SECURITY INVOKER. Snapshot lifecycle uses narrowly scoped SECURITY DEFINER with fixed search_path. Snapshot capture is not granted to PUBLIC.',
  },
] as const;
