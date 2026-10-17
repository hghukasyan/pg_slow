# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.3.0] — 2026-12-10

### Added

- Manual workload snapshots: `pg_slow_snapshot`, `pg_slow_snapshots`, `pg_slow_delete_snapshot`.
- Persistent extension-owned tables `pg_slow_snapshot` and `pg_slow_snapshot_stmt` (no PUBLIC table grants).
- Interval analysis: `pg_slow_delta` with continuity statuses (`VALID`, `NEW_ENTRY`, `MISSING_ENTRY`, `COUNTER_RESET`, `UNCERTAIN`, `INCOMPARABLE`).
- Four-point regression comparison: `pg_slow_regressions` and `pg_slow_compare_summary`.
- Storage helpers: `pg_slow_storage`, `pg_slow_prune_snapshots` (manual retention, dry-run supported).
- Upgrade script `sql/pg_slow--0.2.0--0.3.0.sql`.
- Deterministic snapshot/regression fixtures in `sql/pg_slow_snapshots.sql`.

### Security

- Snapshot tables revoke PUBLIC access; historical query text is not exposed through PUBLIC grants.
- Snapshot APIs remain `SECURITY INVOKER` and require explicit table privileges for non-owners.

### Changed

- Extension metadata/description updated for snapshot and regression workflows.
- Documentation covers interval math, volume vs latency separation, and capture consistency limits.

## [0.2.0] — 2026-10-02

### Added

- Extended ranking API: `pg_slow(result_limit, min_calls, rank_by, scope)` with modes `total`, `mean`, `max`, `calls`, `io`, `temp`, `wal`, `variance`, `planning`.
- Database scopes `current_database` (default for new APIs) and `all_databases`.
- Extended metrics: identity columns, exec/plan timing, buffer/temp/WAL counters, hit ratio, per-call rates, `stats_reset`.
- `pg_slow_diagnose(...)` with deterministic multi-signal diagnostics and conservative investigation text.
- `pg_slow_summary(scope)` with weighted mean latency and top-1/5/10 execution-time contribution.
- Upgrade script `sql/pg_slow--0.1.0--0.2.0.sql`.
- Regression coverage for upgrade path, non-default schema, invalid parameters, ranking modes, and scoping.
- CI matrix for PostgreSQL 14–18.
- Reproducible benchmark harness under `bench/`.

### Fixed

- Deterministic ordering tie-breakers now include `(dbid, userid, queryid, toplevel)` so equal totals do not sort ambiguously across users/databases.
- Documented that `queryid` is not globally unique; extended APIs expose full identity.

### Changed

- Extension description updated to reflect diagnostic toolkit scope.
- Classic `pg_slow(limit, min_calls)` behavior preserved (all databases, rank by total time).

## [0.1.0] — 2026-09-22

### Added

- Initial release of `pg_slow` for PostgreSQL 14+.
- SQL function `pg_slow(result_limit integer DEFAULT 10, min_calls integer DEFAULT 5)`.
- Ranking by `total_exec_time` from `pg_stat_statements`.
- `time_share_percent` and `impact_score` (`CRITICAL` / `HIGH` / `MEDIUM` / `LOW`).
- PGXS build, regression tests, and Apache-2.0 license.
