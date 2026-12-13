export const PLAYGROUND_EXAMPLES: Array<{ id: string; label: string; sql: string; note?: string }> = [
  {
    id: 'investigate',
    label: 'pg_slow_investigate()',
    sql: `SELECT finding_id, investigation_priority, title, observation_status
FROM pg_slow_investigate();`,
  },
  {
    id: 'ranking',
    label: 'pg_slow(20, 5)',
    sql: 'SELECT * FROM pg_slow(20, 5);',
  },
  {
    id: 'blockers',
    label: 'pg_slow_root_blockers()',
    sql: 'SELECT * FROM pg_slow_root_blockers();',
  },
  {
    id: 'tree',
    label: 'pg_slow_blocking_tree()',
    sql: 'SELECT * FROM pg_slow_blocking_tree();',
  },
  {
    id: 'tx',
    label: 'pg_slow_transactions()',
    sql: 'SELECT * FROM pg_slow_transactions();',
  },
  {
    id: 'regressions',
    label: 'pg_slow_regressions()',
    sql: 'SELECT * FROM pg_slow_regressions();',
  },
  {
    id: 'tables',
    label: 'pg_slow_tables()',
    sql: 'SELECT * FROM pg_slow_tables();',
  },
  {
    id: 'vacuum',
    label: 'pg_slow_vacuum()',
    sql: 'SELECT * FROM pg_slow_vacuum();',
  },
  {
    id: 'config',
    label: 'pg_slow_config_report()',
    sql: 'SELECT * FROM pg_slow_config_report();',
  },
  {
    id: 'activity',
    label: 'pg_stat_activity',
    sql: "SELECT * FROM pg_stat_activity WHERE state = 'idle in transaction';",
    note: 'Simulated native view',
  },
  {
    id: 'report',
    label: 'report (playground aggregator)',
    sql: 'report',
    note: 'Not a PostgreSQL or pg_slow command',
  },
];

export const DEFAULT_EXAMPLE_ID = 'investigate';
