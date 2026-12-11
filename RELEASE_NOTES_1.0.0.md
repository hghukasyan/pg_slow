# pg_slow 1.0.0 — First stable release

SQL-only PostgreSQL performance investigation toolkit on `pg_stat_statements` and catalog/runtime views.

## Purpose

Help operators answer: what deserves investigation first, what evidence supports it, what is incomplete or incomparable, and which follow-up `pg_slow` function to run next — without automatic remediation.

## Capabilities (verified)

- Query ranking and diagnose (`pg_slow`, `pg_slow_diagnose`, `pg_slow_summary`)
- Manual snapshots, deltas, regressions
- Live contention (blocking trees, waits, transactions, incident)
- Structural catalog diagnostics (indexes, vacuum estimates, FK coverage)
- Allowlisted configuration observations
- Unified investigation + JSONB report (`schema_version` 1.0)

## Compatibility

| PostgreSQL | Evidence |
|---|---|
| 14–18 | Target support contract |
| 14–18 | GitHub Actions `installcheck` success for 0.9.0 RC (`86b2145`) |
| 17–18 | Local `make installcheck` **11/11** on 1.0.0 candidate |

Requires `pg_stat_statements` via `shared_preload_libraries`. No C code. No extra runtime dependencies.

## Performance (measured, not marketing)

| Environment | API | Median | p95 | n |
|---|---|---|---|---|
| PG 17.11 local (quiet) | `pg_slow_report(20)` | ~3.9–4.3 ms | ~5–9 ms | 40 |
| PG 17.11 local | `pg_slow_investigate(20)` | ~3.8–4.3 ms | ~4.5–7 ms | 40 |
| PG 17.11 (0.8.0 baseline) | `pg_slow_report` | ~3.8 ms after single-pass hardening | — | see `bench/RESULTS_0.8.0.*` |

Artifacts: `bench/RESULTS_1.0.0_smoke.csv`, `bench/RESULTS_0.8.0.md`. Not zero overhead. Prefer `incident`/`workload` for frequent checks; do not poll `full` continuously.

## Security

- `SECURITY INVOKER` only
- Snapshot tables: no PUBLIC grants
- Delete/prune: creator, table owner, or superuser
- Historical query text redacted without native visibility
- Config allowlist

See `docs/SECURITY_MODEL.md`.

## Upgrade

```sql
ALTER EXTENSION pg_slow UPDATE TO '1.0.0';
```

From 0.9.0: no schema rewrite. Snapshots preserved.

## Known limitations

- Not continuous monitoring
- No findings ≠ healthy database
- Cross-major `queryid` comparisons after `pg_upgrade`: treat as incomparable
- `created_by` stores role **names**
- Direct table `SELECT` (after GRANT) exposes stored query text
- Reports are not anonymous
- Large-scale soak (50k statements / 50k tables) not claimed as verified in this release

## Not included

Background workers, agents, auto-tuning, auto-remediation, dashboards, LLM diagnosis.
