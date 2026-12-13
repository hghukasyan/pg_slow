export type ScenarioId =
  | 'production'
  | 'contention'
  | 'expensive'
  | 'regression'
  | 'connections'
  | 'maintenance'
  | 'configuration'
  | 'healthy';

export type Session = {
  pid: number;
  datname: string;
  usename: string;
  application_name: string;
  client_addr: string;
  backend_start: string;
  xact_start: string | null;
  query_start: string | null;
  state: string;
  wait_event_type: string | null;
  wait_event: string | null;
  backend_type: string;
  query: string;
  queryid: number | null;
  blocked_by: number[];
  xact_age_s: number;
  query_age_s: number;
};

export type Statement = {
  queryid: number;
  userid: number;
  datname: string;
  query: string;
  calls: number;
  total_exec_time_ms: number;
  mean_exec_time_ms: number;
  min_exec_time_ms: number;
  max_exec_time_ms: number;
  stddev_exec_time_ms: number;
  rows: number;
  shared_blks_hit: number;
  shared_blks_read: number;
  temp_blks_read: number;
  temp_blks_written: number;
  wal_bytes: number;
};

export type Relation = {
  nspname: string;
  relname: string;
  oid: number;
  n_live_tup: number;
  n_dead_tup: number;
  seq_scan: number;
  idx_scan: number;
  n_tup_ins: number;
  n_tup_upd: number;
  n_tup_del: number;
  heap_blks_read: number;
  heap_blks_hit: number;
  size_bytes: number;
  last_vacuum: string | null;
  last_analyze: string | null;
  last_autovacuum: string | null;
  autovacuum_enabled: boolean;
};

export type Index = {
  nspname: string;
  indexrelname: string;
  relname: string;
  oid: number;
  idx_scan: number;
  idx_tup_read: number;
  idx_tup_fetch: number;
  size_bytes: number;
  indisunique: boolean;
  indisprimary: boolean;
};

export type Setting = {
  name: string;
  setting: string;
  unit: string | null;
  category: string;
  short_desc: string;
  source: string;
};

export type Finding = {
  finding_id: string;
  finding_category: string;
  investigation_priority: string;
  title: string;
  observation_status: string;
  entity_type: string;
  entity_id: string;
  supporting_evidence: string;
  possible_explanation: string;
  investigation_steps: string;
  diagnostic_functions: string[];
  known_limitations: string;
  impact_metric_name: string;
  impact_metric_value: number;
  impact_metric_unit: string;
  source: 'pg_slow' | 'native' | 'aggregate';
};

export type SnapshotDelta = {
  queryid: number;
  query: string;
  baseline_calls: number;
  current_calls: number;
  baseline_mean_ms: number;
  current_mean_ms: number;
  delta_status: string;
  classification: string;
};

export type World = {
  scenario: ScenarioId;
  label: string;
  postgres_version: string;
  extension_version: string;
  datname: string;
  generated_at: string;
  max_connections: number;
  sessions: Session[];
  statements: Statement[];
  relations: Relation[];
  indexes: Index[];
  settings: Setting[];
  findings: Finding[];
  snapshots: Array<{ name: string; captured_at: string; scope: string }>;
  deltas: SnapshotDelta[];
  notes: string[];
};
