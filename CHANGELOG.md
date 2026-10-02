# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.2.0] — 2026-12-10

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
