export type Release = {
  version: string;
  date: string;
  title: string;
  highlights: string[];
  type: 'stable' | 'security' | 'performance' | 'feature';
};

/** Derived from CHANGELOG.md — do not invent entries. */
export const releases: Release[] = [
  {
    version: '1.0.3',
    date: '2026-12-10',
    title: 'Critical security and correctness hardening',
    type: 'security',
    highlights: [
      'Redact query text at snapshot capture to the effective caller',
      'REVOKE EXECUTE ON FUNCTION pg_slow_snapshot FROM PUBLIC',
      'Do not auto-bind ownership on 1.0.2→1.0.3 (restore OID collision mitigation)',
      'Resolve pg_stat_statements via extension catalog (cross-schema safe)',
      'Self-compare / zero / overlapping intervals mark UNCERTAIN',
    ],
  },
  {
    version: '1.0.2',
    date: '2026-12-10',
    title: 'Snapshot RLS and write-gate hardening',
    type: 'security',
    highlights: [
      'Fix pg_slow_snapshot_stmt RLS correlation',
      'Scoped SECURITY DEFINER snapshot lifecycle; direct table mutation denied',
      'Legacy snapshots marked LEGACY_UNVERIFIED',
      'relocatable = false',
    ],
  },
  {
    version: '1.0.1',
    date: '2026-12-10',
    title: 'Row-level security on snapshot tables',
    type: 'security',
    highlights: [
      'FORCE RLS on snapshot tables with created_by_oid ownership',
      'Ownership guard trigger prevents forging created_by fields',
      'Dealloc growth between snapshots marks shared identities UNCERTAIN',
    ],
  },
  {
    version: '1.0.0',
    date: '2026-12-10',
    title: 'First stable release',
    type: 'stable',
    highlights: [
      'Public SQL API and JSON report schema_version 1.0 frozen for 1.x',
      'Upgrade path 0.9.0 → 1.0.0 preserves snapshots and APIs',
    ],
  },
  {
    version: '0.9.0',
    date: '2026-12-10',
    title: 'Release candidate for 1.0.0',
    type: 'security',
    highlights: [
      'Historical query text redacted unless native visibility allows',
      'API compatibility manifest and JSON Schema for reports',
    ],
  },
  {
    version: '0.8.0',
    date: '2026-12-10',
    title: 'Single-pass report performance',
    type: 'performance',
    highlights: [
      'pg_slow_report builds findings from a single investigate pass',
      'Measured report median latency ≈49% faster vs 0.7.0 on PostgreSQL 17.11',
    ],
  },
  {
    version: '0.7.0',
    date: '2026-12-10',
    title: 'Unified investigation engine',
    type: 'feature',
    highlights: [
      'pg_slow_investigate, investigation_summary, and report APIs',
      'Modes: incident, workload, maintenance, configuration, full',
    ],
  },
];

export const roadmapItems = [
  {
    status: 'done' as const,
    title: 'Stable 1.0 public API',
    detail: 'SQL API and JSON schema_version 1.0 frozen for 1.x compatibility.',
  },
  {
    status: 'done' as const,
    title: 'Security hardening through 1.0.3',
    detail: 'Capture redaction, RLS, non-PUBLIC snapshot EXECUTE, ownership bind controls.',
  },
  {
    status: 'done' as const,
    title: 'PostgreSQL 14–18 CI matrix',
    detail: 'Full installcheck verified across supported majors.',
  },
  {
    status: 'open' as const,
    title: 'Community feedback on investigation modes',
    detail:
      'Validate cost and finding quality on production-like workloads. File issues with PostgreSQL version, extension version, and exact SQL.',
  },
  {
    status: 'open' as const,
    title: 'Documentation and packaging polish',
    detail: 'Keep docs aligned with contracts; improve release artifact discoverability.',
  },
  {
    status: 'wont' as const,
    title: 'Background workers / external collectors',
    detail:
      'Out of scope by design. Prefer pure SQL/PL/pgSQL and PGXS. No monitoring platforms, HTTP APIs, daemons, or auto-optimizers.',
  },
  {
    status: 'wont' as const,
    title: 'Automatic remediation',
    detail: 'No terminate/cancel, ALTER SYSTEM, plan changes, or VACUUM wrappers.',
  },
];
