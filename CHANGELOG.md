# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.0.3] — 2026-12-10

### Security

- Redact query text at snapshot capture to the effective caller (no DEFINER plaintext persistence)
- Persist only statement rows the effective caller can identify (exclude unauthorized `queryid`s)
- Revoke consumer `SELECT` on `pg_slow_snapshot_stmt`; API reads redact under current authorization
- Management uses `ownership_system_identifier`; historical `cluster_system_identifier` stays comparison-only
- Do not auto-bind ownership on `1.0.2→1.0.3` (restore OID collision); admin `pg_slow_bind_local_snapshot_ownership()` for confirmed same-cluster recovery
- `REVOKE EXECUTE ON FUNCTION pg_slow_snapshot FROM PUBLIC` (explicit writer grants)
- Harden `search_path` on DEFINER-reachable authorization helpers
- Revoke residual non-owner table DML/TRUNCATE; owner-write trigger blocks legacy grants
- DEFINER `search_path` fixed to `pg_catalog, <extschema>, pg_temp`
- Remove persistent write-gate table

### Fixed

- Resolve `pg_stat_statements` via extension catalog (cross-schema safe)
- Self-compare / zero / overlapping intervals mark `UNCERTAIN` (no confident rates)
- Missing cluster identifiers do not establish verified comparison compatibility
- Delta interval uses capture-start → capture-start
- Shared `stats_since` can remain VALID despite unrelated dealloc growth
- Unknown `capture_consistent` treated as uncertain
- `cluster_system_identifier` provenance on snapshots

### Upgrade notes

- Path: `sql/pg_slow--1.0.2--1.0.3.sql`
- After confirmed same-cluster upgrade: `SELECT pg_slow_bind_local_snapshot_ownership();`
- Grant writers: `GRANT EXECUTE ON FUNCTION pg_slow_snapshot(text, text) TO ...`

## [1.0.2] — 2026-12-10

### Security

- Fix `pg_slow_snapshot_stmt` RLS correlation (`pg_slow_snapshot_stmt.snapshot_id`)
- Write-gate + scoped SECURITY DEFINER snapshot lifecycle; direct table mutation denied
- Legacy snapshots marked `LEGACY_UNVERIFIED`; admin `pg_slow_reassign_snapshot_owner()`
- Query-text visibility follows effective role; ownership does not override native ACL
- `relocatable = false`

### Fixed

- Per-entry `stats_since` continuity when available
- Capture consistency metadata when stats change mid-capture
- Non-`VALID` deltas no longer return interval counter differences

### Upgrade notes

- Path: `sql/pg_slow--1.0.1--1.0.2.sql`

## [1.0.1] — 2026-12-10

### Security

- Row-level security (FORCE) on snapshot tables
- `created_by_oid` ownership; role drop/recreate with the same name no longer inherits snapshots
- Ownership guard trigger prevents forging `created_by` / `created_by_oid`
- Recommended grants no longer include `UPDATE` on `pg_slow_snapshot_stmt`

### Fixed

- When `dealloc` increases between snapshots, identities present in both ends are `UNCERTAIN`
- `interval_mean_plan_time_ms` uses `delta_plan / delta_plans`

### Upgrade notes

- Path: `sql/pg_slow--1.0.0--1.0.1.sql` preserves snapshot rows; backfills `created_by_oid` where role names still resolve

## [1.0.0] — 2026-12-10

### Added

- First stable release. Public SQL API and JSON report `schema_version` **1.0** are frozen for 1.x compatibility.
- Upgrade path `0.9.0 → 1.0.0` is a no-op migration preserving snapshots and APIs.

### Changed

- No new major diagnostic capabilities vs 0.9.0 RC.

## [0.9.0] — 2026-12-10

### Security

- Historical query text from snapshot APIs redacted unless the caller has native `pg_stat_statements` visibility
- `pg_slow_delete_snapshot` / `pg_slow_prune_snapshots` require creator, table owner, or superuser
- Privilege / ownership regression test: `sql/pg_slow_security.sql`

### Added

- API compatibility manifest and JSON Schema for reports
- Documentation for API, versioning, identifiers, and report schema

### Changed

- Extension default version `0.9.0`; upgrade `sql/pg_slow--0.8.0--0.9.0.sql`
- No new major diagnostic capabilities (release candidate for 1.0.0)

## [0.8.0] — 2026-12-10

### Performance

- `pg_slow_report` builds findings and summary from a single `pg_slow_investigate` pass
- `pg_slow_investigate` incident path uses one `pg_slow_blocking_tree` materialization
- Bounded vacuum/statistics scans in configuration helpers
- Measured: `pg_slow_report()` median latency improved ~49% vs 0.7.0 on PostgreSQL 17.11 (7.4 ms → 3.8 ms)

### Changed

- Extension default version `0.8.0`; upgrade `sql/pg_slow--0.7.0--0.8.0.sql`

## [0.7.0] — 2026-12-10

### Added

- Unified investigation engine: `pg_slow_investigate`, `pg_slow_investigation_summary`, `pg_slow_report`
- Modes: `incident` (default), `workload`, `maintenance`, `configuration`, `full`
- Historical workload investigation via existing snapshot intervals
- Regression suite `sql/pg_slow_investigate.sql`

### Security

- Investigation APIs remain `SECURITY INVOKER` with `SET search_path FROM CURRENT`
- Query text excluded from findings/reports unless `include_query_text` and native privileges allow
- No terminate/cancel, ALTER SYSTEM, DROP/VACUUM/ANALYZE wrappers

### Changed

- Extension default version `0.7.0`; upgrade `sql/pg_slow--0.6.0--0.7.0.sql`

## [0.6.0] — 2026-12-10

### Added

- Evidence-based configuration diagnostics (`pg_slow_config*` family)
- Optional caller-supplied hardware context for memory diagnostics
- Regression suite `sql/pg_slow_config.sql`

### Security

- Sensitive parameters excluded via allowlist
- No `ALTER SYSTEM`, reload, or restart helpers

### Fixed

- I/O fallback avoids non-existent `pg_stat_database.blks_written` on PostgreSQL 14/15
- `pg_stat_statements` referenced without incorrect `pg_catalog` qualification

### Changed

- Extension default version `0.6.0`; upgrade `sql/pg_slow--0.5.0--0.6.0.sql`

## [0.5.0] — 2026-12-10

### Added

- Structural index/table diagnostics (`pg_slow_indexes`, `pg_slow_vacuum`, `pg_slow_structural`, …)
- Regression suite `sql/pg_slow_structural.sql`

### Security

- No DROP/CREATE INDEX, VACUUM, ANALYZE, or REINDEX wrappers
- Avoids exposing sensitive `pg_stats` MCV/histogram values

### Changed

- Extension default version `0.5.0`; upgrade `sql/pg_slow--0.4.0--0.5.0.sql`

## [0.4.0] — 2026-12-10

### Added

- Live contention diagnostics: `pg_slow_blocking`, `pg_slow_blocking_tree`, `pg_slow_root_blockers`, `pg_slow_transactions`, `pg_slow_vacuum_horizon`, `pg_slow_waits`, `pg_slow_connections`, `pg_slow_incident`
- Regression suite `sql/pg_slow_contention.sql`

### Security

- No `pg_terminate_backend` / `pg_cancel_backend` wrappers
- Query/session visibility follows native catalog permission rules

### Changed

- Extension default version `0.4.0`; upgrade `sql/pg_slow--0.3.0--0.4.0.sql`

## [0.3.0] — 2026-12-10

### Added

- Manual workload snapshots: `pg_slow_snapshot`, `pg_slow_snapshots`, `pg_slow_delete_snapshot`
- Interval analysis: `pg_slow_delta`, `pg_slow_regressions`, `pg_slow_compare_summary`
- Storage helpers: `pg_slow_storage`, `pg_slow_prune_snapshots`
- Regression fixtures in `sql/pg_slow_snapshots.sql`

### Security

- Snapshot tables revoke PUBLIC access

### Changed

- Extension default version `0.3.0`; upgrade `sql/pg_slow--0.2.0--0.3.0.sql`

## [0.2.0] — 2026-10-02

### Added

- Extended ranking API with modes `total`, `mean`, `max`, `calls`, `io`, `temp`, `wal`, `variance`, `planning`
- Database scopes `current_database` and `all_databases`
- `pg_slow_diagnose(...)` and `pg_slow_summary(scope)`
- CI matrix for PostgreSQL 14–18; benchmark harness under `bench/`

### Fixed

- Deterministic ordering tie-breakers include `(dbid, userid, queryid, toplevel)`
- Documented that `queryid` is not globally unique

### Changed

- Classic `pg_slow(limit, min_calls)` behavior preserved (all databases, rank by total time)

## [0.1.0] — 2026-09-22

### Added

- Initial release for PostgreSQL 14+
- `pg_slow(result_limit, min_calls)` ranking by `total_exec_time`
- `time_share_percent` and `impact_score`
- PGXS build, regression tests, Apache-2.0 license
