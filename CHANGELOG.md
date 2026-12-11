# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.0.3] — 2026-12-10

### Security

- **P0-001:** Redact query text at snapshot capture to the effective caller (no DEFINER plaintext persistence)
- **FIX-001:** Persist only statement rows the effective caller can identify (exclude unauthorized `queryid`s)
- **FIX-002:** Revoke consumer `SELECT` on `pg_slow_snapshot_stmt`; API reads redact under current authorization
- **FIX-004 / blocker:** Management uses `ownership_system_identifier`; historical `cluster_system_identifier` stays comparison-only
- **Upgrade safety:** do not auto-bind ownership on `1.0.2→1.0.3` (restore OID collision); admin `pg_slow_bind_local_snapshot_ownership()` for confirmed same-cluster recovery
- **FIX-007:** `REVOKE EXECUTE ON FUNCTION pg_slow_snapshot FROM PUBLIC` (explicit writer grants)
- Harden `search_path` on DEFINER-reachable authorization helpers
- **P0-002 / P0-004:** Revoke residual non-owner table DML/TRUNCATE; owner-write trigger blocks legacy grants
- **P0-003:** DEFINER `search_path` fixed to `pg_catalog, <extschema>, pg_temp`
- **P1-001:** Remove persistent write-gate table

### Fixed

- **FIX-003:** Resolve `pg_stat_statements` via extension catalog (cross-schema safe)
- **FIX-005:** Self-compare / zero / overlapping intervals mark `UNCERTAIN` (no confident rates)
- **FIX-006:** Missing cluster identifiers do not establish verified comparison compatibility
- **P1-002:** Delta interval uses capture-start → capture-start
- **P1-003:** Shared `stats_since` can remain VALID despite unrelated dealloc growth
- **P1-004:** Unknown `capture_consistent` treated as uncertain
- **P1-005:** `cluster_system_identifier` provenance on snapshots

### Upgrade

- `sql/pg_slow--1.0.2--1.0.3.sql`

## [1.0.2] — 2026-12-10

### Security

- **P0-001:** Fix `pg_slow_snapshot_stmt` RLS correlation (`pg_slow_snapshot_stmt.snapshot_id`)
- **P0-002:** Write-gate + scoped SECURITY DEFINER snapshot lifecycle; direct table mutation denied
- **P0-003:** Legacy snapshots marked `LEGACY_UNVERIFIED`; admin `pg_slow_reassign_snapshot_owner()`
- **P0-004:** Query-text visibility follows effective role; ownership does not override native ACL
- **P1-004:** `relocatable = false`

### Fixed

- **P1-001:** Per-entry `stats_since` continuity when available
- **P1-002:** Capture consistency metadata when stats change mid-capture
- **P1-003:** Non-`VALID` deltas no longer return interval counter differences

### Upgrade

- `sql/pg_slow--1.0.1--1.0.2.sql` (1.0.1 artifacts preserved)

## [1.0.1] — 2026-12-10

### Security

- **FIX-001:** Row-level security (FORCE) on snapshot tables; direct DML cannot access or modify other users' snapshots or query text
- **FIX-002:** `created_by_oid` ownership; role drop/recreate with the same name no longer inherits snapshots; `created_by` remains display-only
- Ownership guard trigger prevents forging `created_by` / `created_by_oid`
- Recommended grants no longer include `UPDATE` on `pg_slow_snapshot_stmt`

### Fixed

- **FIX-003:** When `dealloc` increases between snapshots, identities present in both ends are `UNCERTAIN` (not falsely `VALID`)
- **FIX-004:** `interval_mean_plan_time_ms` uses `delta_plan / delta_plans` (not execution calls)

### Tests

- `sql/pg_slow_fix.sql` — adversarial two-role isolation + synthetic continuity/planning fixtures

### Upgrade

- `sql/pg_slow--1.0.0--1.0.1.sql` preserves snapshot rows; backfills `created_by_oid` where role names still resolve

## [1.0.0] — 2026-12-10

### Stable

- First stable release. Public SQL API and JSON report `schema_version` **1.0** are frozen for 1.x compatibility.
- No new major diagnostic capabilities vs 0.9.0 RC.
- Upgrade path `0.9.0 → 1.0.0` is a no-op migration preserving snapshots and APIs.
- Certification: independent correctness fixtures, JSON schema checks, expanded permission tests, CI contract checks on PostgreSQL 17.
- Verified `make installcheck` on PostgreSQL 17 and 18 locally; PostgreSQL 14–18 CI matrix green for the 0.9.0 predecessor revision with successor packaging verified locally.

### Documentation

- `RELEASE_NOTES_1.0.0.md`, `docs/DEPLOYMENT.md`, `docs/MAINTAINER.md`, `docs/FUTURE.md`, `docs/RELEASE_GATE_1.0.0.md`
- Launch drafts under `docs/launch/`

## [0.9.0] — 2026-12-10

### Security

- Historical query text from snapshot APIs is redacted unless the caller has native `pg_stat_statements` visibility (`pg_slow_visible_query`)
- `pg_slow_delete_snapshot` / `pg_slow_prune_snapshots` require creator, table owner, or superuser (`pg_slow_can_manage_snapshot`)
- Privilege / ownership regression test: `sql/pg_slow_security.sql`
- Documented model: `docs/SECURITY_MODEL.md`

### Added

- API compatibility manifest: `tests/contracts/public-api.json` + `tests/contracts/check_public_api.py`
- JSON Schema for reports: `schemas/pg_slow_report.schema.json`
- Docs: `docs/API.md`, `docs/VERSIONING.md`, `docs/IDENTIFIERS.md`, `docs/REPORT_SCHEMA.md`
- Release notes: `RELEASE_NOTES_0.9.0.md`

### Changed

- Extension default version is `0.9.0`
- Upgrade script `sql/pg_slow--0.8.0--0.9.0.sql`
- No new major diagnostic capabilities (release candidate for 1.0.0)

## [0.8.0] — 2026-12-10

### Changed

- Performance hardening (no public API expansion):
  - `pg_slow_report` builds findings and summary from a **single** `pg_slow_investigate` pass
  - `pg_slow_investigate` incident path uses one `pg_slow_blocking_tree` materialization
  - `pg_slow_config_autovacuum` uses one bounded vacuum scan + one statistics scan
  - `pg_slow_config_planner` uses a bounded statistics scan
  - `pg_slow_config_report` propagates `result_limit` into child diagnostic budgets
- Extension default version is `0.8.0`
- Upgrade script `sql/pg_slow--0.7.0--0.8.0.sql`
- Benchmarks: `bench/RESULTS_0.8.0.md`, baseline `bench/BASELINE_0.7.0_results.json`
- Regression smoke: `sql/pg_slow_perf.sql`

### Measured

- `pg_slow_report()` median latency improved ~49% vs 0.7.0 baseline on PostgreSQL 17.11 (7.4 ms → 3.8 ms)
- Incident/maintenance modes modestly improved; configuration/full remain config-dominated

### Security

- Signatures, INVOKER model, redaction, and snapshot ownership unchanged

## [0.7.0] — 2026-12-10

### Added

- Unified investigation engine (read-only, no new tables):
  - `pg_slow_investigate` — mode-scoped findings with evidence, guidance, and deterministic priority
  - `pg_slow_investigation_summary` — compact summary (`NO_SIGNIFICANT_SIGNAL_OBSERVED`, never health claims)
  - `pg_slow_report` — JSONB report (`schema_version` 1.0)
- Investigation modes: `incident` (default), `workload`, `maintenance`, `configuration`, `full`
- Historical workload investigation via existing snapshot intervals
- Regression suite `sql/pg_slow_investigate.sql` (validation, temporal safety, false-positive checks)
- Benchmarks: `bench/run_investigate_bench.py`, `bench/RESULTS_0.7.0.md`
- Upgrade script `sql/pg_slow--0.6.0--0.7.0.sql`

### Security

- Investigation APIs remain `SECURITY INVOKER` with `SET search_path FROM CURRENT`
- Query text excluded from findings/reports unless `include_query_text` and native privileges allow
- No terminate/cancel, ALTER SYSTEM, DROP/VACUUM/ANALYZE wrappers

### Changed

- Extension default version is `0.7.0`
- README restructured around investigation workflows
- Existing public APIs and snapshot storage preserved

## [0.6.0] — 2026-12-10

### Added

- Evidence-based configuration diagnostics (read-only, allowlisted `pg_settings`):
  - `pg_slow_config` — configuration inventory
  - `pg_slow_config_memory`, `pg_slow_config_wal`, `pg_slow_config_checkpoints`
  - `pg_slow_config_connections`, `pg_slow_config_planner`, `pg_slow_config_parallel`
  - `pg_slow_config_autovacuum`, `pg_slow_config_io`, `pg_slow_config_observability`
  - `pg_slow_config_consistency`, `pg_slow_config_report`, `pg_slow_config_summary`
- Optional caller-supplied hardware context for memory diagnostics (never auto-detected)
- Upgrade script `sql/pg_slow--0.5.0--0.6.0.sql`
- Regression/false-positive suite `sql/pg_slow_config.sql`

### Security

- Sensitive parameters excluded via allowlist
- No `ALTER SYSTEM`, reload, or restart helpers
- APIs remain `SECURITY INVOKER` with `SET search_path FROM CURRENT`

### Fixed

- I/O fallback avoids non-existent `pg_stat_database.blks_written` on PostgreSQL 14/15
- `pg_stat_statements` referenced without incorrect `pg_catalog` qualification

### Changed

- Extension default version is `0.6.0`
- Documentation adds configuration troubleshooting workflow

## [0.5.0] — 2026-12-10

### Added

- Structural index/table diagnostics (no new tables):
  - `pg_slow_indexes`, `pg_slow_unused_indexes`, `pg_slow_duplicate_indexes`
  - `pg_slow_foreign_keys`, `pg_slow_tables`, `pg_slow_scan_candidates`
  - `pg_slow_hot_updates`, `pg_slow_vacuum`, `pg_slow_statistics`
  - `pg_slow_storage_health`, `pg_slow_index_health`
  - `pg_slow_structural`, `pg_slow_structural_summary`
- Helpers for namespace filtering, reloption parsing, safe ratios, index key attnums
- Upgrade script `sql/pg_slow--0.4.0--0.5.0.sql`
- Regression/false-positive suite `sql/pg_slow_structural.sql`
- Schema scale benchmark `bench/run_structural_bench.py`

### Security

- New APIs remain `SECURITY INVOKER` with `SET search_path FROM CURRENT`
- No DROP/CREATE INDEX, VACUUM, ANALYZE, or REINDEX wrappers
- Avoids exposing sensitive `pg_stats` MCV/histogram values

### Fixed

- Duplicate-index comparisons no longer flag unrelated uniqueness differences as overlaps
- Replica-identity indexes classified before generic unique/constraint protection
- PL/pgSQL `#variable_conflict use_column` for overlapping OUT/column names
- Correct `pg_index.indcheckxmin` field name

### Changed

- Extension default version is `0.5.0`
- Documentation adds structural troubleshooting workflow

## [0.4.0] — 2026-12-10

### Added

- Live contention diagnostics (no new tables):
  - `pg_slow_blocking` — blocked/blocking pairs via `pg_blocking_pids()`
  - `pg_slow_blocking_tree` — bounded blocking chains with traversal status
  - `pg_slow_root_blockers` — incident-oriented root blocker ranking
  - `pg_slow_transactions` — long-running / idle-in-transaction diagnostics
  - `pg_slow_vacuum_horizon` — xmin/XID retention candidates (backends, prepared xacts, slots)
  - `pg_slow_waits` — wait-event aggregation
  - `pg_slow_connections` — client connection utilization vs `max_connections`
  - `pg_slow_incident` — compact point-in-time incident summary
- Helpers `pg_slow_activity_scope_ok`, `pg_slow_relation_label`
- Upgrade script `sql/pg_slow--0.3.0--0.4.0.sql`
- Regression suite `sql/pg_slow_contention.sql` and multi-session smoke/bench `bench/run_contention_smoke.py`

### Security

- All new APIs remain `SECURITY INVOKER` with `SET search_path FROM CURRENT`
- No `pg_terminate_backend` / `pg_cancel_backend` wrappers
- Query/session visibility follows native catalog permission rules
- Snapshot tables remain without PUBLIC grants

### Fixed

- `pg_slow_incident` output column renamed to `analysis_scope` to avoid PL/pgSQL parameter/column name collision with argument `scope`
- `pg_slow_waits` interpretation CASE no longer references non-grouped `state`

### Changed

- Extension default version is `0.4.0`
- Documentation adds production incident workflow and contention semantics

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
