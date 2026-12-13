/**
 * Verified benchmark data from bench/results/ (extension 0.8.0 vs 0.7.0).
 * Source: docs/performance.md — quiet local Homebrew cluster, PostgreSQL 17.11.
 * 1.0.x inherits the 0.8.0 single-pass report path; security patches claim no new wins.
 */

export const benchmarkMeta = {
  extensionCompared: { baseline: '0.7.0', measured: '0.8.0' } as const,
  postgres: '17.11 (Homebrew)',
  environment: {
    arch: 'arm64',
    os: 'macOS-26.6.2-arm64',
    cpuCores: 8,
    trackedStatements: 223,
    iterations: 21,
    notes:
      'Quiet local cluster. Method: repeated EXPLAIN (ANALYZE, TIMING OFF, SUMMARY ON). Not zero overhead; not a production hardware guarantee.',
  },
  methodDoc: '/docs/performance/',
  reproduce: [
    'export PGHOST=... PGPORT=... PGDATABASE=...',
    './bench/run_bench.sh 1000',
    'python3 bench/run_investigate_bench.py',
  ],
  disclaimer:
    'Shared CI runners are not hardware benchmarks. Validate cost on your workload. Prefer incident / workload modes for frequent checks; do not poll full continuously.',
} as const;

export type BenchRow = {
  api: string;
  mode?: string;
  v070MedianMs: number;
  v080MedianMs: number;
  v080P95Ms: number;
  v080P99Ms: number;
  deltaLabel: string;
};

/** Headline comparison table from docs/performance.md and RESULTS_*.json */
export const headlineBenchmarks: BenchRow[] = [
  {
    api: 'pg_slow_report()',
    mode: 'incident (default)',
    v070MedianMs: 7.356,
    v080MedianMs: 3.753,
    v080P95Ms: 4.151,
    v080P99Ms: 4.658,
    deltaLabel: '≈ −49%',
  },
  {
    api: 'pg_slow_investigate()',
    mode: 'incident',
    v070MedianMs: 4.419,
    v080MedianMs: 3.803,
    v080P95Ms: 6.245,
    v080P99Ms: 6.321,
    deltaLabel: 'modest',
  },
  {
    api: 'pg_slow_investigate()',
    mode: 'configuration',
    v070MedianMs: 66.678,
    v080MedianMs: 65.57,
    v080P95Ms: 69.452,
    v080P99Ms: 70.589,
    deltaLabel: 'config-dominated',
  },
  {
    api: 'pg_slow_investigate()',
    mode: 'full',
    v070MedianMs: 69.0,
    v080MedianMs: 68.366,
    v080P95Ms: 69.44,
    v080P99Ms: 69.802,
    deltaLabel: 'config-dominated',
  },
];

/** Full 0.8.0 matrix (median) for charts — from RESULTS_0.8.0.json */
export const latencyMatrix080 = [
  { id: 'incident', label: 'investigate (incident)', medianMs: 3.803, p95Ms: 6.245 },
  { id: 'workload', label: 'investigate (workload)', medianMs: 3.949, p95Ms: 4.782 },
  { id: 'maintenance', label: 'investigate (maintenance)', medianMs: 5.953, p95Ms: 9.132 },
  { id: 'configuration', label: 'investigate (configuration)', medianMs: 65.57, p95Ms: 69.452 },
  { id: 'full', label: 'investigate (full)', medianMs: 68.366, p95Ms: 69.44 },
  { id: 'report', label: 'pg_slow_report()', medianMs: 3.753, p95Ms: 4.151 },
  { id: 'report_full', label: 'pg_slow_report (full)', medianMs: 70.144, p95Ms: 76.164 },
  { id: 'config_alone', label: 'config_report alone', medianMs: 61.674, p95Ms: 65.724 },
] as const;
